-- MIT. Host traits are the traits Bee's own host surfaces name, resolved once
-- when a surface is admitted. Every other agent.trait entry is an installed
-- application's trait: it needs its application and the person's pinned
-- consent, and it never carries a tool that needs the person.
local test = require("test")
local security = require("security")
local funcs = require("funcs")
local bounds = require("bounds")
local schema = require("schema")
local store = require("store")
local grants = require("grants")
local clock = require("clock")
local traits = require("traits")
local surface = require("surface")
local mcp = require("mcp")
local external_profile = require("external_profile")
local gateway = require("gateway")
local PACKAGE = "bee.tests.gateway:package_trait"
local PACKAGE_TOOLS = {"app_tools", "application_open", "hub_install", "publish"}
local BEE = {mcp = {}, permission_answers = "ask"}
type Object = {[string]: unknown}
local function open(): sql.DB
    local first = schema.open("bee.tests.gateway:surface_test_db", "bee.approvals.migrations")
    first:release()
    return schema.open("bee.tests.gateway:surface_test_db", "bee.gateway.migrations")
end
local function begin(db: sql.DB): sql.Transaction
    local tx, err = db:begin()
    if not tx then error(tostring(err)) end
    return tx
end
local function empty(access: {string}?, declared: {unknown}?, base: {string}?): Object
    local raw: Object = {tools = {}, traits = declared or {}, base_tools = base or {}, active_traits = {}, fixed_context = {}, dynamic_keys = {}}
    if access then raw.access = {policy = "agent-access", traits = access} end
    return raw
end
local function refused(raw: Object, ceiling: {string}): boolean
    local prepared = surface.prepare(raw, mcp.TOOLS, ceiling)
    return prepared == nil
end
local function refusal(raw: Object, ceiling: {string}): string
    local _, _, err = surface.prepare(raw, mcp.TOOLS, ceiling)
    return tostring(err)
end
local function define_tests()
    test.describe("Host traits", function()
        test.it("loads no agent.trait entry that names no application as an installed trait", function()
            local trait, err = traits.load(PACKAGE)
            test.is_nil(trait)
            test.eq(err, "trait has no application_ref: " .. PACKAGE)
        end)
        test.it("refuses a surface offering a package trait that carries tools needing the person", function()
            test.is_true(refused(empty({PACKAGE}), PACKAGE_TOOLS))
            test.is_true(refused(assert(surface.resolve(empty({PACKAGE}))), PACKAGE_TOOLS))
            test.eq(refusal(empty({PACKAGE}), {"docs"}), "access references unknown trait")
            test.eq(refusal(assert(surface.resolve(empty({PACKAGE, "bee.app:tools"}))), {"app_tools"}), "access references unknown trait")
        end)
        test.it("keeps a tool that needs the person to the host trait carrying it", function()
            local carriers = {app_tools = "bee.app:tools", application_open = "bee.app:runtime", components = "bee.hub:library",
                hub_install = "bee.hub:library", publish = "bee.app:share"}
            for _, name in ipairs({"app_tools", "application_open", "components", "hub_install", "publish"}) do
                local inline = {{id = "bee.tests.gateway:inline", title = "Inline", prompt = "Inline", tools = {name}}}
                test.eq(refusal(empty({carriers[name]}, inline), {name}), name .. " belongs only to " .. carriers[name])
                local resolved = assert(surface.resolve(empty({carriers[name]}, inline)))
                test.eq(refusal(resolved, {name}), name .. " belongs only to " .. carriers[name])
            end
        end)
        test.it("refuses a surface carrying application_open only as a base tool", function()
            test.eq(refusal(empty(nil, nil, {"application_open"}), {"application_open"}), "application_open requires bee.app:runtime access")
            test.eq(refusal(assert(surface.resolve(empty(nil, nil, {"application_open"}))), {"application_open"}),
                "application_open requires requestable access")
        end)
        test.it("resolves every host trait a surface names whichever of its trait lists are absent", function()
            local profile = {mcp = {{tool = "publish", scope = {}}}, permission_answers = "ask"}
            local plain = {tools = {}, traits = {}, base_tools = {"publish"}, active_traits = {"bee.app:share"},
                fixed_context = {}, dynamic_keys = {}, profile = profile}
            local prepared, initial, err = surface.prepare(assert(surface.resolve(plain)), mcp.TOOLS, {"publish"})
            test.is_true(prepared ~= nil, tostring(err))
            test.eq(table.concat(initial and initial.active or {}, ","), "bee.app:share")
            local offered = {tools = {}, traits = {}, base_tools = {"publish"}, active_traits = {"bee.app:share"},
                fixed_context = {}, dynamic_keys = {}, profile = profile, access = {policy = "agent-access", traits = {"bee.hub:library"}}}
            local granted, _, granted_error = surface.prepare(assert(surface.resolve(offered)), mcp.TOOLS, {"publish", "components"})
            test.is_true(granted ~= nil, tostring(granted_error))
            local carried: {string} = {}
            for _, trait in ipairs(granted and granted.catalog.traits or {}) do carried[#carried + 1] = trait.id end
            table.sort(carried)
            test.eq(table.concat(carried, ","), "bee.app:share,bee.hub:library")
        end)
        test.it("keeps asking the person for a trait whose entry no longer names its application", function()
            local db = open()
            local tx = begin(db)
            local id = "grant-unpinned-" .. tostring(clock.milliseconds())
            local record: grants.Grant = {grant_id = id, domain = "profile_choices", owner_node = "node", workspace_id = "workspace", requester_id = "person",
                granted_by = "person", subject = {principal_id = "node", audience = "profile"},
                scope = {type = "exact", parameters = {profile_id = "profile", profile_revision = 1, configuration = {bee = BEE, active_traits = {PACKAGE}},
                    trait_consents = {[PACKAGE] = {application_ref = "bee.tests.memory:app", application_revision = "1", digest = "recorded", tools = {"app_tools"}}}}},
                terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "consent"},
                metadata = {profile_id = "profile", profile_revision = 1}, state = "active", revision = 1, used = 0, reserved = 0, created_at = clock.now()}
            assert(not grants.create(tx, record))
            local declaration = {authority_grant_id = id, profile = BEE, base_tools = {}, active_traits = {PACKAGE},
                selectable_traits = {PACKAGE}, access = {policy = "agent-access", traits = {PACKAGE}}}
            local consent, err = store.saved_consent(tx, "binding", "workspace", declaration, clock.milliseconds())
            tx:rollback()
            db:release()
            if not consent then error(tostring(err and err.message)) end
            test.eq(table.concat(consent, ","), "")
        end)
        test.it("opens an app through any active approved carrier of application_open", function()
            local first = {id = "bee.tests.gateway:open_first", title = "First", prompt = "First", tools = {"application_open"}}
            local second = {id = "bee.tests.gateway:open_second", title = "Second", prompt = "Second", tools = {"application_open"}}
            for _, active in ipairs({first.id, second.id}) do
                local current = {configuration = {catalog = {tools = {}, traits = {first, second}}, access = {policy = "agent-access", traits = {first.id, second.id}},
                    ceiling = {}, base_tools = {}, allowed_traits = {}, fixed_context = {}, dynamic_keys = {}},
                    selection = {active = {active}, context = {}}, revision = 1, digest = "digest"}
                local grant, failure = gateway.application_runtime({binding_id = "binding-host-traits"} :: any, current :: any)
                test.is_nil(grant)
                local fault = failure and failure.error
                test.eq(fault and fault.message, "application runtime access has no approved receipt")
            end
        end)
        test.it("reads no registry for host traits on a call", function()
            open():release()
            local configured = assert(external_profile.current())
            local scope = assert(security.new_scope({assert(security.policy("bee.tests.gateway:surface_test_policy"))}))
            local reply, problem = funcs.new():with_actor(assert(security.new_actor("bee.tests.gateway:host_call")))
                :with_scope(scope):call("bee.tests.gateway:host_call_probe", {surface = configured.surface, tools = configured.tools})
            test.is_nil(problem, tostring(problem))
            local result = assert(bounds.object(reply))
            test.eq(result.prepared, true, tostring(result.prepare_error))
            test.eq(result.consent, true)
            test.eq(result.call, "access grant no longer admits calls")
        end)
    end)
end
return test.run_cases(define_tests)

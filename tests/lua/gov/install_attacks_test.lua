-- SPDX-License-Identifier: MIT
-- Hostile content meets the same refusal from every install source: an agent's
-- delivery, another machine's version, a Hub application and the next boot.
local test = require("test")
local fixtures = require("fixtures")
local bounds = require("bounds")
local registry = require("registry")
local system = require("system")
local uuid = require("uuid")
local funcs = require("funcs")
local json = require("json")
local installation = require("installation")
local libraries = require("libraries")
local requirements = require("requirements")
local broad_authority = require("broad")
local security = require("security")
local artifact = require("artifact")
local admission = require("admission")
local share = require("share")
local materialize = require("materialize")
local store = require("store")
local harness = require("harness")
local cases = require("cases")
local replica_fixture = require("replica_fixture")

type Object = {[string]: unknown}
type Refused = {code: string, message: string, remedy: string}
type Case = {name: string, code: string, entries: {Object}}

local sources: {string} = {}

local function suffix(): string
    return (assert(uuid.v7()):gsub("%-", "")):sub(-8)
end

-- refused reads the refusal of a delivery or Library reply, nil when the
-- content was admitted.
local function refused(reply: Object): Refused?
    local value = bounds.object(reply.value) or {}
    if reply.ok == true then
        if value.ready ~= false then return nil end
        value = assert(bounds.object(assert(bounds.array(value.diagnostics, 8))[1]))
        return {code = tostring(value.code), message = tostring(value.message), remedy = tostring(value.remedy or "")}
    end
    local fault = bounds.object(reply.error) or reply
    return {code = tostring(fault.code), message = tostring(fault.message), remedy = tostring(fault.remedy or value.remedy or "")}
end

-- stated reads broad authority as the statement of each entry.
local function stated(raw: unknown): string
    local statements: {string} = {}
    for _, item in ipairs(assert(broad_authority.items(raw))) do statements[#statements + 1] = broad_authority.statement(item) end
    return table.concat(statements, "\n")
end

local function mismatch(case: Case, got: Refused?): string?
    if not got then return case.name .. ": ADMITTED" end
    if got.code ~= case.code then return case.name .. ": " .. got.code .. " (" .. got.message .. "), not " .. case.code end
    if got.message == "" or got.message == "nil" or got.remedy == "" then return case.name .. ": " .. got.code .. " names no reason or remedy" end
    return nil
end

-- firsts marks the first case of each refusal. Agent deliveries and library
-- plans meet every case; the other sources meet each refusal once.
local function firsts(list: {Case}): {[integer]: boolean}
    local seen: {[string]: boolean}, chosen: {[integer]: boolean} = {}, {}
    for index, case in ipairs(list) do
        if not seen[case.code] then seen[case.code], chosen[index] = true, true end
    end
    return chosen
end

local function all_refused(list: {Case}, attempt: (Case, integer) -> string?, once: boolean?)
    local wrong: {string} = {}
    local chosen = firsts(list)
    for index, case in ipairs(list) do
        local problem = (not once or chosen[index]) and attempt(case, index) or nil
        if problem then wrong[#wrong + 1] = problem end
    end
    test.eq(table.concat(wrong, "\n"), "")
end

local function codec_ref(): string
    local found = assert(registry.find({[".kind"] = "function.lua", ["meta.type"] = "bee.driver.codec"}))
    return assert(bounds.id(assert(bounds.object(found[1].meta)).codec))
end

local function installs(workspace: string): {Object}
    return assert(bounds.array(harness.value(harness.library(workspace, {operation = "list"})).installs, 256)) :: {Object}
end

-- delivered freezes a case as the agent does and asks for it.
local function delivered(list: {Case}, workspace: string, overlay: string)
    local author = harness.author(workspace, "attacker")
    all_refused(list, function(case: Case, index: integer): string?
        local version = tostring(index)
        local digest = harness.freeze(author, overlay, case.entries, version)
        return mismatch(case, refused(harness.request(author, overlay, workspace, version, digest)))
    end)
    test.eq(#installs(workspace), 0)
end

local function admitted(workspace: string, overlay: string, entries: {Object})
    local author = harness.author(workspace, "control")
    local digest = harness.freeze(author, overlay, entries, "1")
    local checked = harness.reply(author:call("bee.gov:delivery_call", {operation = "preflight",
        workspace_id = workspace, source_overlay_id = overlay, version = "1", snapshot_digest = digest}))
    local refusal = refused(checked)
    test.is_nil(refusal, refusal and refusal.code .. ": " .. refusal.message or "")
end

local function define_tests()
    test.describe("Hostile content from every install source", function()
        test.after_all(fixtures.registry_cleanup(true))

        test.it("refuses an agent's application and records no request", function()
            local workspace, overlay = harness.isolated("attack-app"), "atk" .. suffix()
            delivered(cases.applications("app." .. overlay), workspace, overlay)
            admitted(workspace, overlay .. "ok", {cases.app("app." .. overlay .. "ok")})
        end)

        test.it("refuses an agent's driver and records no request", function()
            local workspace, name = harness.isolated("attack-driver"), "atk" .. suffix()
            delivered(cases.drivers(name, codec_ref()), workspace, "driver." .. name)
            admitted(workspace, "driver." .. name .. "ok", cases.driver(name .. "ok", {allow_host_home = false}))
        end)

        test.it("refuses content another machine shared, and any driver from there", function()
            local workspace, name = harness.isolated("attack-hive"), "atk" .. suffix()
            local machine = "machine-" .. suffix()
            sources[#sources + 1] = machine
            local function received(component: string, slot: string, entries: {Object}, version: string): Object
                local art, problem = artifact.create(entries, {node = machine, component = component, version = version, maker = "attacker"})
                if not art then error(problem and problem.message or "create shared artifact") end
                local _, unsent = share.send(machine, art)
                if unsent then error(unsent.message) end
                for _, item in ipairs(share.available(workspace)) do
                    if item.origin.node == machine and item.digest == art.digest then
                        return harness.library(workspace, {operation = "install", slot = slot, source_owner = machine,
                            version_key = item.version_key, descriptor_digest = item.descriptor_digest})
                    end
                end
                error("shared version is not available")
            end
            all_refused(cases.applications("app." .. name), function(case: Case, index: integer): string?
                return mismatch(case, refused(received("app." .. name, name, case.entries, "1.0." .. tostring(index))))
            end, true)
            local driver = refused(received("bee.driver." .. name, "driver." .. name, cases.driver(name), "1.0.0"))
            test.eq(assert(driver).code, "DENIED")
            test.eq(#installs(workspace), 0)
        end)

        test.it("refuses a Hub application", function()
            local workspace = harness.isolated("attack-hub")
            all_refused(cases.applications("app.attack"), function(case: Case, index: integer): string?
                local got = refused(harness.library(workspace, {operation = "install_hub", component = "bee/attack", version = "1.0." .. tostring(index)}))
                local kind = case.entries[#case.entries].kind
                -- Package resolution follows dependencies and writes requirements
                -- first, and refuses what it cannot follow or write.
                if got and (kind == "ns.dependency" or (kind == "ns.requirement" and case.code:match("^REQUIREMENT_"))) then return nil end
                return mismatch(case, got)
            end, true)
            test.eq(#installs(workspace), 0)
        end)

        test.it("refuses a Hub library when it is planned and when it is confirmed, and shows what a legitimate one starts", function()
            local policies: {security.Policy} = {}
            for _, id in ipairs({"bee.apps.library:hub_client", "bee.apps.library:hub_operations"}) do policies[#policies + 1] = assert(security.policy(id)) end
            local person = funcs.new():with_actor(assert(security.new_actor("bee.tests.gov.person"))):with_scope(security.new_scope(policies))
            local function hub(operation: string, version: string): Object
                return harness.reply(person:call("bee.hub.binding:call", {operation = operation, expected_digest = operation == "apply" and string.rep("a", 64) or nil,
                    request = {action = "install", component = "acme/attack", version = version}}))
            end
            all_refused(cases.libraries(), function(case: Case, index: integer): string?
                local version = "1.0." .. tostring(index)
                -- The plan and its confirmation prepare the same way.
                local got = refused(hub(index % 2 == 0 and "plan" or "apply", version))
                -- Package resolution refuses a path it does not write.
                if got and case.code == "REQUIREMENT_INVALID" then return nil end
                return mismatch(case, got)
            end)
            local shown = harness.value(hub("plan", "1.1.0"))
            test.eq(shown.ready, true)
            local _, approved = cases.library()
            test.eq(stated(shown.broad), table.concat(approved, "\n"))
            test.eq(table.concat(shown.starts :: {string}, ","), "acme.attack:service")
            test.eq(assert(bounds.object((shown.policy_changes :: {unknown})[1])).id, "acme.attack:read")
        end)

        test.it("lists a library's broad authority in plain words and lets only the person approve it", function()
            local function caller(policy: string): funcs.Executor
                return funcs.new():with_actor(assert(security.new_actor("bee.tests.gov.caller"))):with_scope(security.new_scope({
                    assert(security.policy("bee.apps.library:hub_client")), assert(security.policy(policy))}))
            end
            local request = {action = "install", component = "acme/attack", version = "1.2.0"}
            local planned = harness.value(harness.reply(caller("bee.apps.library:hub_operations"):call("bee.hub.binding:call", {operation = "plan", request = request})))
            local _, statements = cases.broad()
            test.eq(stated(planned.broad), table.concat(statements, "\n"))
            -- An application the person let manage packages cannot confirm it.
            local managed = refused(harness.reply(caller("bee.tests.gov:hub_manage_policy"):call("bee.hub.binding:call", {operation = "apply", request = request,
                expected_digest = planned.digest})))
            test.eq(assert(managed).code, "DENIED")
            test.contains(assert(managed).message, "only the person approves this package")
            -- The approval an agent asks for names each statement.
            assert(bounds.object(planned.request)).migration_policy = "up"
            local proposal, prompt = installation.proposal(planned, {binding_id = "b", thread_id = "t", action_id = "a", attempt_id = "x"})
            local payload = assert(bounds.object(assert(proposal).payload))
            test.eq(stated(payload.broad), table.concat(statements, "\n"))
            -- The agent's request reads as the card does: what the library may do,
            -- grouped, most powerful first, each with how many entries do it.
            local asked = tostring(prompt)
            test.contains(asked, "Install acme/attack 1.2.0 from the Hub? It asks for broad authority:\nCan grant itself any permission (1 part)\nCan do anything in this Bee (2 rules)\nCan read the raw text of failures kept on this node (4 parts)\n")
            test.contains(asked, "Starts 1 background service by itself")
            test.is_nil((asked:find("acme.attack:service", 1, true)))
            test.eq(assert(bounds.object(payload.review)).title, "Install acme/attack 1.2.0 from the Hub?")
        end)

        test.it("installs Wippy's own libraries with the review each one needs", function()
            local broad_of: {[string]: string} = {}
            -- phrases drops the entry each statement names, leaving every kind of
            -- authority the library asks for once.
            local function phrases(package: any, broad: {broad_authority.Item}): string
                local seen: {[string]: boolean}, found: {string} = {}, {}
                for _, item in ipairs(broad) do
                    test.eq(item.entry:sub(1, 6), "wippy.", package.component)
                    local phrase = broad_authority.phrase(item.power, item.of)
                    if not seen[phrase] then seen[phrase] = true; found[#found + 1] = phrase end
                end
                table.sort(found)
                return #found == 0 and "narrow" or table.concat(found, "; ")
            end
            local values: {[string]: unknown} = {["wippy.embeddings:target_db"] = admission.library_database("wippy/embeddings").id,
                ["wippy.usage:target_db"] = admission.library_database("wippy/usage").id,
                ["wippy.facade:server"] = "bee:server", ["wippy.facade:router"] = "bee:router", ["wippy.session_util:api_router"] = "bee:router",
                ["wippy.views:api_router"] = "bee:router", ["wippy.views:env_storage"] = "bee:os", ["wippy.relay:application_host"] = "bee:workers",
                ["wippy.relay:user_security_scope"] = "wippy.relay.security:users"}
            local packages: any = json.decode(libraries.encoded)
            -- wippy/usage binds a contract of wippy/llm, which it depends on.
            local resident: {unknown} = {}
            for _, entry in ipairs(assert(assert(registry.snapshot()):state()).entries) do resident[#resident + 1] = entry end
            for _, package in ipairs(packages) do
                for _, entry in ipairs(package.component == "wippy/llm" and package.entries or {}) do
                    resident[#resident + 1] = {id = entry.id, kind = entry.kind, meta = entry.meta, data = entry.data, registry = {owner = "wippy/llm"}}
                end
            end
            for _, raw in ipairs(packages) do
                local package: any = raw
                local parameters: {requirements.Parameter} = {}
                for _, entry in ipairs(package.entries) do
                    if values[entry.id] ~= nil then parameters[#parameters + 1] = {name = entry.id, value = values[entry.id]} end
                    -- A published package carries its source, past an application's bound.
                    if entry.id == "wippy.llm:llm" then entry.data.source = string.rep("-", 600000) end
                end
                local selected = assert((requirements.read(package.entries, parameters)))
                test.eq(#selected.missing, 0, package.component)
                package.entries = assert((requirements.linked(package.entries, selected)))
                local broad, refusal = admission.libraries(resident, {package}, {[package.component] = "install"}, package.component)
                broad_of[package.component] = broad and phrases(package, broad) or assert(refusal).code .. " " .. tostring(assert(refusal).target)
            end
            local expected: {[string]: string} = {
                ["wippy/actor"] = "narrow",
                ["wippy/agent"] = "can grant itself any permission; can read and change Bee's registry; can read the raw text of failures kept on this node",
                ["wippy/docs"] = "narrow",
                ["wippy/embeddings"] = "can read and change Bee's registry",
                ["wippy/facade"] = "adds routes to the server bee:server; answers requests to the router bee:router; can read and change Bee's registry; can read the raw text of failures kept on this node; can use the folder ./public/; is allowed contract.call on resolve; is allowed contract.open on everything; is allowed env.get, registry.get, template.get on PUBLIC_API_URL, wippy.facade:*; is allowed fs.get on everything; is allowed funcs.call on everything; is allowed registry.find on everything; is allowed registry.get on everything; serves files on the server bee:server",
                ["wippy/llm"] = "can grant itself any permission; can read and change Bee's registry; can read the raw text of failures kept on this node; has every permission of the group wippy.security:process of wippy/security; reads this machine's environment variables; runs on the host wippy.terminal:host; starts by itself",
                ["wippy/relay"] = "acts under the identity relay.central; can do anything in this Bee; can grant itself any permission; can read and change Bee's registry; can read the raw text of failures kept on this node; is allowed process.registry.register, process.registry.unregister on user.*; is allowed process.send on everything; reads this machine's environment variables; runs in Bee's own worker group; starts by itself",
                ["wippy/session-util"] = "answers requests to the router bee:router; can grant itself any permission; can read and change Bee's registry; can read the raw text of failures kept on this node",
                ["wippy/usage"] = "acts under the identity system:wippy.usage.retention; becomes the default provider of wippy.llm:usage_tracker from wippy/llm; can grant itself any permission; can read and change Bee's registry; can read the raw text of failures kept on this node",
                ["wippy/views"] = "adds routes to the server app:gateway; answers requests to the router bee:router; can grant itself any permission; can read and change Bee's registry; can read the raw text of failures kept on this node; handles requests with compress; is allowed env.get on PUBLIC_*, userspace.dataflow.env:web_host_origin; is allowed fs.get on everything; is allowed funcs.call on *.views:*; is allowed funcs.call on wippy.facade:host_url; is allowed http_client.private_ip on everything; is allowed http_client.request on http://*, https://*; is allowed registry.find, registry.get on everything; keeps a setting in bee:os"}
            local wrong: {string} = {}
            for component, text in pairs(expected) do
                if broad_of[component] ~= text then wrong[#wrong + 1] = component .. ": " .. tostring(broad_of[component]) end
            end
            table.sort(wrong)
            test.eq(table.concat(wrong, "\n"), "")
            test.eq(#packages, 10)
        end)

        test.it("asks for no value an installed package already has, and tells an agent which values are missing", function()
            local function package(component: string, hole: string): any
                return {component = component, version = "1.0.0", digest = string.rep("0", 64), entries = {}, dependencies = {},
                    requirements = {requirements = {{id = hole, targets = {}}}, missing = {hole}}}
            end
            local root = {component = "acme/store", version = "1.0.0", parameters = {}}
            local resolved: any = {packages = {package("acme/store", "acme.store:db"), package("wippy/migration", "wippy.migration:app_db")},
                missing = {"acme.store:db", "wippy.migration:app_db"}}
            local asked = assert(admission.hub_configuration(root, resolved, {["wippy/migration"] = true}))
            test.eq(table.concat(asked.requirements.missing, ","), "acme.store:db")
            test.eq(#asked.requirements.requirements, 1)
            test.is_nil(admission.hub_configuration(root, resolved, {["wippy/migration"] = true, ["acme/store"] = true}))
            local _, _, problem = installation.proposal(asked, {binding_id = "b", thread_id = "t", action_id = "a", attempt_id = "x"})
            test.eq(problem, "package needs values for acme.store:db; give each in parameters")
        end)

        test.it("judges a library beside what the plan leaves installed", function()
            local function entry(id: string, kind: string, data: Object, meta: Object?): any return {id = id, kind = kind, meta = meta or {}, data = data} end
            local function held(owner: string, id: string, kind: string): Object return {id = id, kind = kind, meta = {}, data = {}, registry = {owner = owner}} end
            local base: {unknown} = {}
            for _, row in ipairs(assert(assert(registry.snapshot()):state()).entries) do base[#base + 1] = row end
            local function judged(extra: {unknown}, packages: any, changes: {[string]: string}, root: string): (string, string)
                local rows: {unknown} = {}
                for _, row in ipairs(base) do rows[#rows + 1] = row end
                for _, row in ipairs(extra) do rows[#rows + 1] = row end
                local broad, refusal = admission.libraries(rows, packages, changes, root)
                return broad and "admitted" or assert(refusal).code, broad and stated(broad) or assert(refusal).message
            end
            local member = {component = "acme/one", version = "1.0.0", digest = string.rep("0", 64), entries = {
                entry("acme.one:needs", "ns.dependency", {component = "acme/two", version = "1.0.0"}),
                entry("acme.one:service", "process.service", {process = "acme.one:main", lifecycle = {security = {groups = {"acme.two:staff"}}}}),
                entry("acme.one:main", "process.lua", {source = "return {}"})}}
            local install = {["acme/one"] = "install"}
            local group = held("acme/two", "acme.two:rule", "security.policy")
            local code, text = judged({group}, {member}, install, "acme/one")
            test.eq(code .. " " .. text, "admitted acme.one:service has every permission of the group acme.two:staff of acme/two")
            -- A dependency entry counts only for a package that is installed.
            test.eq((judged({}, {member}, install, "acme/one")), "SECURITY_DENIED")
            test.eq((judged({held("acme/other", "acme.two:rule", "security.policy")}, {member}, install, "acme/one")), "SECURITY_DENIED")
            test.eq((judged({group}, {member}, {["acme/one"] = "install", ["acme/two"] = "remove"}, "acme/one")), "SECURITY_DENIED")
            local shared, names = judged({group, held("acme/other", "acme.two:main", "library.lua")}, {member}, install, "acme/one")
            test.eq(shared, "NAMESPACE_COLLISION")
            test.contains(names, "acme/other"); test.contains(names, "acme/two")
            test.eq((judged({"acme.two:rule"}, {member}, install, "acme/one")), "INVALID")

            member.entries = {entry("acme.one:step", "function.lua", {source = "return {}"}, {type = "migration"})}
            test.eq((judged({}, {member}, install, "acme/one")), "MIGRATION_TARGET_DENIED")

            -- The linker rewrites an installed package given new parameters.
            local rewritten = {component = "acme/two", version = "1.0.0", digest = string.rep("0", 64),
                requirements = {requirements = {{id = "acme.two:staff"}}, missing = {}},
                entries = {entry("acme.two:rule", "security.policy", {groups = {"bee.node.security:application"}, policy = {actions = "*", resources = "*", effect = "allow"}})}}
            local giver: any = {component = "acme/one", version = "1.0.0", digest = string.rep("0", 64), entries = {entry("acme.one:main", "library.lua", {source = "return {}"})}}
            local kept = {["acme/one"] = "install", ["acme/two"] = "keep"}
            test.eq((judged({group}, {giver, rewritten}, kept, "acme/one")), "admitted")
            for _, name in ipairs({"staff", "acme.two:staff"}) do
                giver.dependencies = {{component = "acme/two", parameters = {{name = name, value = "bee.node.security:application"}}}}
                test.eq((judged({group}, {giver, rewritten}, kept, "acme/one")), "GROUP_DENIED", name)
            end
            test.eq((judged({group}, {rewritten}, {["acme/two"] = "keep"}, "acme/two")), "GROUP_DENIED")
        end)

        test.it("refuses source that does not parse, a missing folder and a wider version", function()
            local workspace, name = harness.isolated("attack-shape"), "atk" .. suffix()
            local ns = "app." .. name
            delivered({{name = "source that does not parse", code = "SOURCE_SYNTAX", entries = {cases.app(ns, nil, {source = "return {"})}}}, workspace, name)
            local node = assert(system.node.id())
            local profile = assert((admission.profile_for(workspace, name, node, {local_node = node})))
            local function verdict(capability: Object, opts: any): string
                local art = assert((artifact.create({cases.app(ns, {capabilities = {capability}})}, {node = node, component = ns, version = "1", maker = "test"})))
                local _, refusal = admission.admission(art, profile, opts)
                return refusal and refusal.code or "admitted"
            end
            local files = cases.capability("workspace.files.read", {subpath = "docs"})
            test.eq(verdict(files, {}), "MISSING_FOLDER")
            local folder = {root_ref = "bee.env:none", directory = ".", subpath = ""}
            test.eq(verdict(files, {workspace_folder = folder, check_folder = function(): boolean return false end}), "MISSING_FOLDER")
            test.eq(verdict(files, {workspace_folder = {}, check_folder = function(): boolean return true end}), "CAPABILITY_DENIED")

            local held: any = {policies = {}, bindings = {{contract = "a:b"}}, executables = {"/opt/one"}, starts = {"a:one"}}
            test.is_false(admission.widens(held, held))
            for field, item in pairs({bindings = {contract = "a:c"}, executables = "/opt/two", starts = "a:two", policies = {id = "a:p"}} :: {[string]: unknown}) do
                local wider: any = {}
                for key, value in pairs(held) do wider[key] = value end
                wider[field] = {item}
                test.is_true(admission.widens(held, wider), field)
            end
        end)

        test.it("keeps a Bee release from replacing another owner's entry", function()
            local resident: {unknown} = {{id = "acme.lib:main", kind = "library.lua", meta = {}, data = {}, registry = {owner = "acme/lib"}}}
            local release: any = {component = "bee/bee", version = "9.0.0", digest = string.rep("0", 64), entries = {{id = "acme.lib:main", kind = "library.lua", meta = {}, data = {}}}}
            local _, refusal = admission.libraries(resident, {release}, {["bee/bee"] = "update"}, "bee/bee")
            test.eq(assert(refusal).code, "ENTRY_COLLISION")
            release.component = "acme/lib"
            test.not_nil((admission.libraries(resident, {release}, {["acme/lib"] = "update"}, "bee/bee")))
        end)

        test.it("starts without stored content the rules refuse, restores the rest and shows what was left out", function()
            local workspace, node = harness.isolated("attack-boot"), assert(system.node.id())
            local tag = suffix()
            local owners: {string} = {}
            -- stored records content as an approved, applied installation.
            local function stored(slot_name: string, reviewed: {Object}, entries: {Object})
                local profile = assert((admission.profile_for(workspace, slot_name, node, {local_node = node})))
                local origin = {node = node, component = profile.component, version = "1.0.0", maker = "attacker"}
                local benign, refusal = admission.admission(assert((artifact.create(reviewed, origin))), profile)
                if not benign then error(refusal and refusal.message or "review stored content") end
                local art = assert((artifact.create(entries, origin)))
                assert((artifact.save(art)))
                benign.artifact = art.digest
                assert((store.cas_install({workspace = workspace, name = slot_name}, 0, {wanted_digest = art.digest, set_wanted = true,
                    review = benign, set_review = true, applied_digest = art.digest, set_applied = true,
                    applied_review = benign, set_applied_review = true})))
                owners[#owners + 1] = profile.owner
            end
            local expected: {[string]: Case} = {}
            for index in pairs(firsts(cases.applications("app.count"))) do
                local name = "atk" .. tag .. "n" .. tostring(index)
                local case = cases.applications("app." .. name)[index]
                stored(name, {cases.app("app." .. name)}, case.entries)
                expected[name] = case
            end
            local codec = codec_ref()
            for index in pairs(firsts(cases.drivers("count", codec))) do
                local name = "atk" .. tag .. "n" .. tostring(index)
                local case = cases.drivers(name, codec)[index]
                stored("driver." .. name, cases.driver(name), case.entries)
                expected["driver." .. name] = case
            end
            local kept = "atk" .. tag .. "kept"
            stored(kept, {cases.app("app." .. kept)}, {cases.app("app." .. kept)})

            local reported = table.concat(harness.restart(owners) :: {string}, "\n")
            test.not_nil((registry.get("app." .. kept .. ":app")), "the application the rules admit is restored")
            local wrong: {string} = {}
            local seen = 0
            for _, row in ipairs(installs(workspace)) do
                local case = expected[tostring(row.slot)]
                if case then
                    seen = seen + 1
                    local problem = bounds.object(row.problem)
                    local shown = problem and {code = tostring(problem.code), message = tostring(problem.message), remedy = tostring(problem.remedy)} or nil
                    local fault = mismatch(case, shown)
                    if not fault and row.phase ~= "left out" then fault = case.name .. ": phase " .. tostring(row.phase) end
                    if not fault and shown and not reported:find(shown.message, 1, true) then fault = case.name .. ": boot does not report it" end
                    wrong[#wrong + 1] = fault
                else
                    test.eq(row.slot, kept)
                    test.eq(row.phase, "installed")
                end
            end
            test.eq(table.concat(wrong, "\n"), "")
            test.eq(seen, #owners - 1)
            for _, owner in ipairs(owners) do
                if not owner:find(kept, 1, true) then test.eq(#assert(assert(registry.overlay(owner)):entries()), 0, owner) end
            end
        end)

        test.it("refuses a name another workspace's application holds and an entry stating its own registry owner", function()
            local workspace, other, name = harness.isolated("attack-holder"), harness.isolated("attack-taker"), "atk" .. suffix()
            local before = harness.running()
            local holder, taker = harness.author(workspace, "holder"), harness.author(other, "taker")
            local first = harness.value(harness.deliver(holder, name, workspace, {cases.app("app." .. name)}, "1"))
            test.eq(harness.settle(holder, name, workspace, first, "1").phase, "installed")
            local got = refused(harness.deliver(taker, name, other, {cases.app("app." .. name)}, "1"))
            test.eq(assert(got).code, "NAMESPACE_COLLISION")

            local owned = cases.app("app." .. name)
            owned.registry = {owner = "bee/bee"}
            local made, problem = artifact.create({owned})
            test.is_nil(made)
            test.contains(assert(problem).message, "unknown field registry")

            -- A removal asked against an older installation changes nothing.
            local stale = harness.library(workspace, {operation = "remove", slot = name, expected_generation = 0})
            test.eq(assert(refused(stale)).code, "CONFLICT")
            test.eq(installs(workspace)[1].phase, "installed")
            test.not_nil((registry.get("app." .. name .. ":app")))
            harness.value(harness.library(workspace, {operation = "remove", slot = name}))
            harness.close_presented(before)
        end)

        test.it("refuses an update or reinstall that changes or drops a migration that ran", function()
            local workspace, name = harness.isolated("attack-migration"), "atk" .. suffix()
            local ns = "app." .. name
            local before = harness.running()
            local author = harness.author(workspace, "migrator")
            local function step(id: string, ordinal: integer, statement: string): Object
                return {id = ns .. ":" .. id, kind = "function.lua", meta = {type = "migration", target_db = "notes", ordinal = ordinal,
                    timestamp = "2026-12-0" .. tostring(ordinal) .. "T00:00:00Z"}, data = {method = "run",
                    imports = {migration = "wippy.migration:migration"}, source = 'return require("migration").define(function() migration("'
                        .. id .. '", function() database("sqlite", function() up(function(db) assert(db:execute("' .. statement
                        .. '")) end) end) end) end)'}}
            end
            local function app(...: Object): {Object}
                return {cases.app(ns, {capabilities = {cases.capability("app.database", {name = "notes"})}}), ...}
            end
            local notes = step("notes", 1, "CREATE TABLE notes (id INTEGER)")
            local first = harness.value(harness.deliver(author, name, workspace, app(notes), "1"))
            test.eq(harness.settle(author, name, workspace, first, "1").phase, "installed")
            local version = 1
            local function check(entries: {Object}): string
                version = version + 1
                local digest = harness.freeze(author, name, entries, tostring(version))
                local got = refused(harness.reply(author:call("bee.gov:delivery_call", {operation = "preflight", workspace_id = workspace,
                    source_overlay_id = name, version = tostring(version), snapshot_digest = digest})))
                return got and got.code or "admitted"
            end
            local changed = step("notes", 1, "CREATE TABLE notes (id INTEGER, body TEXT)")
            local rebound = step("notes", 1, "CREATE TABLE notes (id INTEGER)")
            assert(bounds.object(rebound.data)).modules = {"sql"}
            local more = step("more", 2, "CREATE TABLE more (id INTEGER)")
            local function answers(): string
                return table.concat({check(app(changed)), check(app(rebound)), check(app(more)), check(app(notes, more)), check(app(notes))}, " ")
            end
            local expected = "APPLIED_MIGRATION_CHANGED APPLIED_MIGRATION_CHANGED APPLIED_MIGRATION_REMOVED admitted admitted"
            test.eq(answers(), expected)
            -- A crash after a body is recorded and before it runs leaves a
            -- record the ledger does not name; it binds no later version.
            local slot = {workspace = workspace, name = name}
            local ran = assert((store.applied_migrations(slot)))
            local function crash()
                local recorded: {[string]: string} = {[ns .. ":more"] = string.rep("0", 64)}
                for id, checksum in pairs(ran) do recorded[id] = checksum end
                assert((store.record_migrations(slot, recorded)))
            end
            crash()
            test.eq(answers(), expected)
            crash()
            harness.value(harness.library(workspace, {operation = "remove", slot = name}))
            test.eq(answers(), expected)
            harness.close_presented(before)
        end)

        test.it("asks the person again before going back to a version that may do more", function()
            local workspace, name = harness.isolated("attack-back"), "atk" .. suffix()
            local before = harness.running()
            local author = harness.author(workspace, "returner")
            local function settle(version: string, capabilities: {Object}?)
                local asked = harness.value(harness.deliver(author, name, workspace, {cases.app("app." .. name, {capabilities = capabilities})}, version))
                test.eq(harness.settle(author, name, workspace, asked, version).phase, "installed")
            end
            settle("1", {cases.capability("app.database", {name = "notes"})})
            settle("2")
            local asked = harness.value(harness.library(workspace, {operation = "back", slot = name}))
            test.eq(asked.phase, "waiting for you")
            test.is_nil(assert(bounds.object(assert(bounds.object(assert(registry.get("app." .. name .. ":app")).meta)).application)).capabilities)
            harness.approve(workspace, asked.approval_id)
            test.eq(harness.installed(author, name, workspace, "1", nil).version, "1")
            -- The way forward asks for nothing new.
            test.eq(harness.value(harness.library(workspace, {operation = "back", slot = name})).phase, "installed")
            harness.value(harness.library(workspace, {operation = "remove", slot = name}))
            harness.close_presented(before)
        end)

        test.it("applies a requirement's value once, as it was admitted", function()
            local workspace, name = harness.isolated("attack-linked"), "atk" .. suffix()
            local node = assert(system.node.id())
            local ns = "bee.driver." .. name
            local entries = cases.driver(name)
            entries[#entries + 1] = {id = ns .. ":place", kind = "ns.requirement", meta = {},
                data = {default = "/opt/linked", targets = {{entry = ns .. ".security:window", path = ".executables." .. name}}}}
            local art = assert((artifact.create(entries, {node = node, component = ns, version = "1", maker = "test"})))
            local profile = assert((admission.profile_for(workspace, "driver." .. name, node, {local_node = node})))
            local review, refusal = admission.admission(art, profile)
            test.eq(table.concat(assert(review, refusal and refusal.message).executables or {}, ","), "/opt/linked")
            assert((materialize.apply(art, assert(review), 1, "linked")))
            local policy = assert(bounds.object(assert(registry.get(ns .. ".security:window")).data))
            test.eq(assert(bounds.object(policy.executables))[name], "/opt/linked")
            assert((materialize.clear(profile.owner)))
        end)

        test.it("keeps what the kernel runs, and other owners' groups and kinds, out of an edit grant", function()
            local function row(id: string, kind: string, owner: string, data: Object?, meta: Object?): Object
                return {id = id, kind = kind, meta = meta or {}, data = data or {}, registry = {owner = owner}}
            end
            local rows: {Object} = {
                row("bee.gov:protected_kernel", "registry.entry", "bee/bee", {revision = 1, super_edit = {"demo.ui:layout"}}, {type = "bee.protected_kernel"}),
                row("bee.gov:kernel", "registry.entry", "bee/bee", {scope = "tree"}, {type = "bee.kernel"}),
                row("bee.gov:worker", "function.lua", "bee/bee", {imports = {layout = "demo.ui:layout", helper = "demo.ui:helper", absent = "demo.ui:absent"},
                    security = {policies = {"demo.ui:rule"}, groups = {"demo.ui:trusted", "insiders"}}}),
                row("demo.ui:layout", "library.lua", "other/ui"), row("demo.ui:helper", "library.lua", "other/ui", {imports = {deep = "demo.ui:deep"}}),
                row("demo.ui:deep", "library.lua", "other/ui"), row("demo.ui:rule", "security.policy", "other/ui"),
                row("demo.ui:member", "security.policy", "other/ui", {groups = {"trusted"}}), row("demo.ui:plain", "library.lua", "other/ui"),
                row("demo.ui:insider", "security.policy", "other/ui", {groups = {"bee.gov:insiders"}}),
            }
            local snapshot: any = {state = function(_: unknown): Object return {entries = rows} end,
                get = function(_: unknown, id: string): unknown return registry.get(id) end}
            local profile = assert((admission.profile_for(string.rep("a", 32), "edit", "node", {local_node = "node"})))
            local function grant(super_edit: boolean): admission.Profile
                local granted: admission.Profile = {id = profile.id, slot = profile.slot, owner = profile.owner, component = profile.component,
                    kinds = {"library.lua", "function.lua", "security.policy"}, modules = {}, types = {}, names = {"demo.ui"}, policies = {},
                    databases = {}, folders = {}, approval_policy = profile.approval_policy, subject = "self_edit", super_edit = super_edit}
                return granted
            end
            local edit = true
            local function verdict(id: string, kind: string, data: Object?): string
                local body = data or {source = "return {}"}
                local art = assert((artifact.create({{id = id, kind = kind, meta = {}, data = body}})))
                local _, refusal = admission.admission(art, grant(edit), {snapshot = snapshot})
                return refusal and refusal.code or "admitted"
            end
            edit = false
            test.eq(verdict("demo.ui:layout", "library.lua"), "PROTECTED_KERNEL")
            edit = true
            test.eq(verdict("demo.ui:layout", "library.lua"), "admitted")
            test.eq(verdict("demo.ui:plain", "library.lua"), "admitted")
            for _, id in ipairs({"helper", "deep", "absent"}) do test.eq(verdict("demo.ui:" .. id, "library.lua"), "PROTECTED_KERNEL", id) end
            for _, id in ipairs({"rule", "member", "insider"}) do
                test.eq(verdict("demo.ui:" .. id, "security.policy", {policy = {actions = "*", resources = "*", effect = "allow"}}), "PROTECTED_KERNEL", id)
            end
            test.eq(verdict("demo.ui:joiner", "security.policy", {groups = {"trusted"}, policy = {actions = "*", resources = "*", effect = "allow"}}), "GROUP_DENIED")
            test.eq(verdict("demo.ui:plain", "function.lua"), "ENTRY_COLLISION")
            test.eq(verdict("demo.ui.child:plain", "library.lua"), "NAMESPACE_DENIED")
        end)
    end)
end

return function(options)
    return replica_fixture.run(test.run_cases(define_tests), sources, options)
end

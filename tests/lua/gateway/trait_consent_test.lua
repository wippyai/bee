-- MIT. A saved profile's consent covers its active application traits as
-- the person saw them: the same application revision and the same tools.
local test = require("test")
local schema = require("schema")
local store = require("store")
local grants = require("grants")
local clock = require("clock")
local bounds = require("bounds")
local traits = require("traits")
local retire = require("retire")
local TRAIT = "bee.tests.memory:tools_only"
local RUNTIME = "bee.app:runtime"
local BEE = {mcp = {{tool = "app_tools", scope = {}}}, permission_answers = "ask"}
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
local LISTENING = "bee.tests.memory:trait"
local function pin(revision: string?, tools: {string}?, id: string?): {[string]: unknown}
    local live = assert(traits.load(id or TRAIT))
    return {application_ref = live.application_ref, application_revision = revision or live.application_revision,
        digest = live.digest, tools = tools or live.tools}
end
local function saved(tx: sql.Transaction, id: string, active: {string}, pinned: {[string]: unknown}?)
    local record: grants.Grant = {grant_id = id, domain = "profile_choices", owner_node = "node", workspace_id = "workspace", requester_id = "person",
        granted_by = "person", subject = {principal_id = "node", audience = "profile"},
        scope = {type = "exact", parameters = {profile_id = "profile", profile_revision = 1, configuration = {bee = BEE, active_traits = active}, trait_consents = pinned}},
        terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "consent"},
        metadata = {profile_id = "profile", profile_revision = 1}, state = "active", revision = 1, used = 0, created_at = clock.now()}
    assert(not grants.create(tx, record))
end
local function declaration(id: string, active: {string}, requestable: {string}?): {[string]: unknown}
    local offered = {}
    for _, trait in ipairs(active) do offered[#offered + 1] = trait end
    for _, trait in ipairs(requestable or {}) do offered[#offered + 1] = trait end
    return {authority_grant_id = id, profile = BEE, base_tools = {"app_tools"}, active_traits = active,
        selectable_traits = offered, access = {policy = "access", traits = offered}}
end
local function covered(tx: sql.Transaction, id: string, active: {string}, requestable: {string}?): string
    local consent, err = store.saved_consent(tx, "binding", "workspace", declaration(id, active, requestable), clock.milliseconds())
    if not consent then error(tostring(err and err.message)) end
    return table.concat(consent, ",")
end
local WINDOW = {"app_tools", "application_open", "components", "docs", "hub_install", "publish", "thread_read"}
local CONSENT = {"bee.app:runtime", "bee.app:share", "bee.app:tools", "bee.hub:library"}
local function chosen(tools: {string}): {[string]: unknown}
    local items: {unknown} = {}
    for _, name in ipairs(tools) do items[#items + 1] = {tool = name, scope = {}} end
    return {mcp = items, permission_answers = "ask"}
end
-- authorities states, for each tool of a window launch with a saved profile,
-- where per-call authority comes from: the saved consent, a runtime access
-- grant, or a refusal.
local function authorities(tx: sql.Transaction, id: string, bee: {[string]: unknown}, base: {string}, active: {string}, now: integer): string
    local declaration = {authority_grant_id = id, profile = bee, base_tools = base, active_traits = active,
        selectable_traits = CONSENT, access = {policy = "agent-access", traits = CONSENT}}
    local lines: {string} = {}
    for _, name in ipairs(WINDOW) do
        local authority, fault = store.call_authority(tx, "binding", "workspace", declaration, name, now)
        local outcome = authority == id and "saved" or authority and authority:match(":grant$") and "grant"
            or authority and authority or "denied " .. tostring(fault and fault.message)
        lines[#lines + 1] = name .. " " .. outcome
    end
    return table.concat(lines, "\n")
end
local function record(tx: sql.Transaction, id: string, bee: {[string]: unknown}, active: {string}, provenance: {[string]: unknown}, state: string, until_ms: integer?)
    local granted: grants.Grant = {grant_id = id, domain = "profile_choices", owner_node = "node", workspace_id = "workspace", requester_id = "person",
        granted_by = "person", subject = {principal_id = "node", audience = "profile"},
        scope = {type = "exact", parameters = {profile_id = "profile", profile_revision = 1, configuration = {bee = bee, active_traits = active}}},
        terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = provenance,
        metadata = {profile_id = "profile", profile_revision = 1}, state = state, revision = 1, used = 0, created_at = clock.now(), until_ms = until_ms}
    assert(not grants.create(tx, granted))
end
local AUTHORITY = [==[
# consented
app_tools denied access grant no longer admits calls
application_open saved
components saved
docs saved
hub_install saved
publish saved
thread_read saved
# revoked
app_tools denied surface consent is no longer active
application_open denied surface consent is no longer active
components denied surface consent is no longer active
docs denied surface consent is no longer active
hub_install denied surface consent is no longer active
publish denied surface consent is no longer active
thread_read denied surface consent is no longer active
# expired
app_tools denied surface consent is no longer active
application_open denied surface consent is no longer active
components denied surface consent is no longer active
docs denied surface consent is no longer active
hub_install denied surface consent is no longer active
publish denied surface consent is no longer active
thread_read denied surface consent is no longer active
# delegated
app_tools denied access grant no longer admits calls
application_open denied access grant no longer admits calls
components denied access grant no longer admits calls
docs saved
hub_install denied access grant no longer admits calls
publish denied access grant no longer admits calls
thread_read saved
# legacy
app_tools denied access grant no longer admits calls
application_open denied access grant no longer admits calls
components denied access grant no longer admits calls
docs saved
hub_install denied access grant no longer admits calls
publish denied access grant no longer admits calls
thread_read saved
# unbacked
app_tools denied access grant no longer admits calls
application_open denied access grant no longer admits calls
components denied access grant no longer admits calls
docs saved
hub_install denied access grant no longer admits calls
publish saved
thread_read saved
# narrowed
app_tools denied access grant no longer admits calls
application_open denied access grant no longer admits calls
components denied access grant no longer admits calls
docs saved
hub_install denied access grant no longer admits calls
publish denied access grant no longer admits calls
thread_read saved
# exceeding
app_tools denied surface exceeds saved profile consent
application_open denied surface exceeds saved profile consent
components denied surface exceeds saved profile consent
docs denied surface exceeds saved profile consent
hub_install denied surface exceeds saved profile consent
publish denied surface exceeds saved profile consent
thread_read denied surface exceeds saved profile consent]==]
type Case = {name: string, grant: string, bee: {[string]: unknown}, base: {string}, active: {string}}
local function run()
    test.describe("Saved profile consent for application traits", function()
        test.it("covers an active application trait the person saved with the installed version", function()
            local db = open()
            local tx = begin(db)
            saved(tx, "pinned", {TRAIT, RUNTIME}, {[TRAIT] = pin()})
            test.eq(covered(tx, "pinned", {TRAIT, RUNTIME}), TRAIT .. "," .. RUNTIME)
            tx:rollback()
            db:release()
        end)
        test.it("covers an active application trait that listens to events the person saved with the installed version", function()
            local db = open()
            local tx = begin(db)
            test.is_true(#assert(traits.load(LISTENING)).listens > 0)
            saved(tx, "listening", {LISTENING}, {[LISTENING] = pin(nil, nil, LISTENING)})
            test.eq(covered(tx, "listening", {LISTENING}), LISTENING)
            saved(tx, "listening-older", {LISTENING}, {[LISTENING] = pin("0", nil, LISTENING)})
            test.eq(covered(tx, "listening-older", {LISTENING}), "")
            tx:rollback()
            db:release()
        end)
        test.it("asks again when the application revision or its tools differ from the saved ones", function()
            local db = open()
            local tx = begin(db)
            saved(tx, "older-app", {TRAIT}, {[TRAIT] = pin("0")})
            test.eq(covered(tx, "older-app", {TRAIT}), "")
            saved(tx, "fewer-tools", {TRAIT}, {[TRAIT] = pin(nil, {})})
            test.eq(covered(tx, "fewer-tools", {TRAIT}), "")
            saved(tx, "unpinned", {TRAIT}, nil)
            test.eq(covered(tx, "unpinned", {TRAIT}), "")
            tx:rollback()
            db:release()
        end)
        test.it("records the installed application and tools of each active tools-only trait when the profile is saved", function()
            local db = open()
            local tx = begin(db)
            local profile = {schema_revision = "bee.agent-profile@3", name = "p", definition_ref = "d:a", driver_binding_ref = "d:b",
                provider = {}, bee = BEE, active_traits = {TRAIT, RUNTIME}}
            local record = assert(retire.save(tx, "node", "workspace", "profile-saved", 1, profile, "person", nil,
                {approval_id = "approval", workspace_id = "workspace", proposal = {}, decision_id = "decision", decider_id = "person", decided_at = clock.now()}))
            local recorded = assert(bounds.object(assert(bounds.object(record.scope.parameters)).trait_consents))
            local entry = assert(bounds.object(recorded[TRAIT]))
            test.eq(entry.application_ref, "bee.tests.memory:app")
            test.eq(entry.application_revision, "1")
            test.is_nil(recorded[RUNTIME])
            tx:rollback()
            db:release()
        end)
        test.it("leaves a requestable application trait to the request card", function()
            local db = open()
            local tx = begin(db)
            saved(tx, "requestable", {}, {[TRAIT] = pin()})
            test.eq(covered(tx, "requestable", {}, {TRAIT}), "")
            tx:rollback()
            db:release()
        end)
        test.it("pins per-call authority of every consent state of a saved window profile", function()
            local db = open()
            local tx = begin(db)
            local now = clock.milliseconds()
            local all = chosen(WINDOW)
            local active = {"bee.app:runtime", "bee.app:share", "bee.hub:library"}
            local base = {"app_tools", "application_open", "components", "docs", "hub_install", "publish", "thread_read"}
            record(tx, "consented", all, active, {kind = "consent"}, "active")
            record(tx, "revoked", all, active, {kind = "consent"}, "revoked")
            record(tx, "expired", all, active, {kind = "consent"}, "active", now - 1)
            -- An agent saving a profile under the person's approval of a profile
            -- with no active trait: the save may name active traits, which
            -- never become the person's consent.
            record(tx, "approving", all, {}, {kind = "consent"}, "active")
            record(tx, "delegated", all, active, {kind = "delegated", approving_grant_id = "approving"}, "active")
            record(tx, "legacy", all, active, {kind = "legacy"}, "active")
            record(tx, "unbacked", chosen({"docs", "thread_read"}), {"bee.app:share"}, {kind = "consent"}, "active")
            record(tx, "narrowed", chosen({"docs", "thread_read"}), {}, {kind = "consent"}, "active")
            local states: {string} = {}
            local narrow = chosen({"docs", "thread_read"})
            local cases: {Case} = {
                {name = "consented", grant = "consented", bee = all, base = base, active = active},
                {name = "revoked", grant = "revoked", bee = all, base = base, active = active},
                {name = "expired", grant = "expired", bee = all, base = base, active = active},
                {name = "delegated", grant = "delegated", bee = all, base = base, active = active},
                {name = "legacy", grant = "legacy", bee = all, base = base, active = active},
                {name = "unbacked", grant = "unbacked", bee = narrow, base = {"docs", "thread_read"}, active = {"bee.app:share"}},
                {name = "narrowed", grant = "narrowed", bee = narrow, base = {"docs", "thread_read"}, active = {}},
                {name = "exceeding", grant = "narrowed", bee = narrow, base = {"docs", "publish", "thread_read"}, active = {}}}
            for _, case in ipairs(cases) do
                states[#states + 1] = "# " .. case.name .. "\n" .. authorities(tx, case.grant, case.bee, case.base, case.active, now)
            end
            tx:rollback()
            db:release()
            local actual = table.concat(states, "\n")
            test.eq(actual, AUTHORITY)
        end)
    end)
end
return test.run_cases(run)

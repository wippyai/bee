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
        metadata = {profile_id = "profile", profile_revision = 1}, state = "active", revision = 1, used = 0, reserved = 0, created_at = clock.now()}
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
            local record = assert(retire.save(tx, "node", "workspace", "profile-saved", 1, profile, "legacy:person", true, clock.now(), nil))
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
    end)
end
return test.run_cases(run)

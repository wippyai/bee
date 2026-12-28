-- MIT. An access grant to an agent session belongs to that session: another
-- session of the same profile does not hold it, and a restart of the session
-- that holds it does.
local test = require("test")
local schema = require("schema")
local store = require("store")
local grants = require("grants")
local ended = require("ended")
local access = require("access")
local hash = require("hash")
local clock = require("clock")
local json = require("json")
local retire = require("retire")
local TRAIT = "bee.hub:library"
local OWNER_NODE, WORKSPACE = "node", "workspace"
local FIRST, SECOND = "bs:node:workspace:first", "bs:node:workspace:second"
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
local function bind(tx: sql.Transaction, binding: string, subject: string)
    assert(tx:execute([[INSERT INTO bee_gateway_bindings
        (binding_id,subject,action_id,attempt_id,thread_id,owner_incarnation,carrier_epoch,tools_json,hooks_json,epoch,credential_generation,expires_at,created_at,workspace_id,placement_backed)
        VALUES (?,?,?,?,'thread',1,1,'[]','[]',0,0,'2099-01-01T00:00:00.000Z','2026-09-15T00:00:00.000Z',?,0)]], {binding, subject, binding, binding, WORKSPACE}))
    local state, initialize_error = store.initialize(tx, binding, "{}", "[]", "{}")
    if not state then error(tostring(initialize_error and initialize_error.message)) end
end
local function approve(tx: sql.Transaction, binding: string, subject: string, approval: string, resolved: access.Resolved?): string?
    local surface = assert(tx:query("SELECT surface_json FROM bee_gateway_surfaces WHERE binding_id = ?", {binding}))[1]
    local request: ended.Ended = {approval_id = approval, owner_node = OWNER_NODE, workspace_id = WORKSPACE, requester_id = subject, outcome = "approved",
        decider_id = "person", decision_id = approval .. ":decision:2", operation = "bee.gateway:access", proposal = {}, proposal_digest = string.rep("c", 64),
        reviewed_digest = string.rep("a", 64), at = clock.now(),
        payload = {binding_id = binding, subject = subject, session_ref = subject, configuration_digest = assert(hash.sha256(tostring(surface.surface_json))),
            capability = {scope = {traits = {TRAIT}}}, declarations = {}}}
    return access.decided(store.access_rows(tx), grants.issue(tx, request), request, resolved)
end
local function profile_consent(tx: sql.Transaction, profile: string, revision: integer, active: {string}): grants.Grant
    local record: grants.Grant = {grant_id = profile .. ":" .. tostring(revision), domain = "profile_choices", owner_node = OWNER_NODE, workspace_id = WORKSPACE,
        requester_id = "person", granted_by = "person", subject = {principal_id = OWNER_NODE, audience = profile},
        scope = {type = "exact", parameters = {profile_id = profile, profile_revision = revision, configuration = {bee = BEE, active_traits = active}}},
        terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "consent"},
        metadata = {profile_id = profile, profile_revision = revision}, state = "active", revision = 1, used = 0, created_at = clock.now()}
    assert(not grants.create(tx, record))
    return record
end
local function offered(): boolean return true end
local function carried(tx: sql.Transaction, binding: string, subject: string): string
    return table.concat(assert(store.carry(tx, binding, subject, WORKSPACE, offered, clock.milliseconds())), ",")
end
local function run()
    test.describe("Access granted to one agent session", function()
        test.it("is carried by the session's own restarted binding and by no other session", function()
            local db = open()
            local tx = begin(db)
            bind(tx, "first-one", FIRST)
            test.is_nil(approve(tx, "first-one", FIRST, "grant-scope-one", {}))
            bind(tx, "second-one", SECOND)
            test.eq(carried(tx, "second-one", SECOND), "")
            test.eq(#assert(store.grants(tx, "second-one")), 0)
            bind(tx, "first-two", FIRST)
            test.eq(carried(tx, "first-two", FIRST), TRAIT)
            tx:rollback()
            db:release()
        end)
        test.it("is refused to a connection that expired, that an earlier listener admitted, or whose traits changed", function()
            local db = open()
            local tx = begin(db)
            bind(tx, "late", FIRST)
            test.contains(tostring(approve(tx, "late", FIRST, "grant-unresolved", nil)), "INTERNAL")
            test.eq(approve(tx, "late", FIRST, "grant-changed", {refused = "DENIED: trait changed"}), "DENIED: trait changed")
            assert(tx:execute("UPDATE bee_gateway_bindings SET expires_at = '2020-01-01T00:00:00.000Z' WHERE binding_id = 'late'"))
            test.contains(tostring(approve(tx, "late", FIRST, "grant-late", {})), "DENIED: agent binding is no longer current")
            assert(tx:execute("UPDATE bee_gateway_bindings SET expires_at = '2099-01-01T00:00:00.000Z', epoch = 7 WHERE binding_id = 'late'"))
            test.contains(tostring(approve(tx, "late", FIRST, "grant-earlier", {})), "DENIED: agent binding is no longer current")
            tx:rollback()
            db:release()
        end)
        test.it("is not saved consent of a profile edited to leave the trait off", function()
            local db = open()
            local tx = begin(db)
            local before = profile_consent(tx, "profile-scope", 1, {})
            bind(tx, "running", FIRST)
            assert(tx:execute("UPDATE bee_gateway_surfaces SET surface_json = ? WHERE binding_id = 'running'",
                {assert(json.encode({authority_grant_id = before.grant_id, profile = BEE, base_tools = {"app_tools"}}))}))
            test.is_nil(approve(tx, "running", FIRST, "grant-scope-two", {}))
            local after = profile_consent(tx, "profile-scope", 2, {})
            test.is_nil(retire.retire(tx, OWNER_NODE, WORKSPACE, "profile-scope", "person", after.grant_id, true))
            test.eq(assert(grants.read(tx, before.grant_id)).state, "active")
            bind(tx, "later", SECOND)
            local declaration = {authority_grant_id = after.grant_id, profile = BEE, base_tools = {"app_tools"}, active_traits = {},
                selectable_traits = {}, access = {policy = "access", traits = {}}}
            test.eq(table.concat(assert(store.saved_consent(tx, "later", WORKSPACE, declaration, clock.milliseconds())), ","), "")
            test.eq(carried(tx, "later", SECOND), "")
            test.eq(#assert(store.grants(tx, "later")), 0)
            test.eq(#assert(store.grants(tx, "running")), 1)
            tx:rollback()
            db:release()
        end)
        test.it("keeps a profile's lasting consent to that profile", function()
            local db = open()
            local tx = begin(db)
            local first = profile_consent(tx, "profile-first", 1, {TRAIT})
            local other = profile_consent(tx, "profile-other", 1, {})
            local function consent(record: grants.Grant): string
                local declaration = {authority_grant_id = record.grant_id, profile = BEE, base_tools = {"app_tools"}, active_traits = {TRAIT},
                    selectable_traits = {TRAIT}, access = {policy = "access", traits = {TRAIT}}}
                local covered, refused = store.saved_consent(tx, "binding", WORKSPACE, declaration, clock.milliseconds())
                return covered and table.concat(covered, ",") or tostring(refused and refused.code)
            end
            test.eq(consent(first), TRAIT)
            test.eq(consent(other), "")
            tx:rollback()
            db:release()
        end)
    end)
end
return test.run_cases(run)

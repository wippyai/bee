-- MIT. A profile edit leaves running sessions on the revision they launched
-- with; the revision's consent retires when its last binding ends, and a
-- removal of the profile cuts live access at once.
local test = require("test")
local schema = require("schema")
local store = require("store")
local grants = require("grants")
local retire = require("retire")
local consent = require("consent")
local clock = require("clock")
local bounds = require("bounds")
local json = require("json")
local function open(): sql.DB
    local first = schema.open("bee.tests.gateway:surface_test_db", "bee.approvals.migrations")
    first:release()
    -- Folder trust rests on a profile's consent and ends with it.
    schema.open("bee.tests.gateway:surface_test_db", "bee.placement.native.migrations"):release()
    return schema.open("bee.tests.gateway:surface_test_db", "bee.gateway.migrations")
end
local BEE = {mcp = {{tool = "app_tools", scope = {}}}, permission_answers = "ask"}
local function profile_grant(tx: sql.Transaction, id: string, profile: string, revision: integer): grants.Grant
    local record: grants.Grant = {grant_id = id, domain = "profile_choices", owner_node = "node", workspace_id = "workspace", requester_id = "person",
        granted_by = "person", subject = {principal_id = "node", audience = profile},
        scope = {type = "exact", parameters = {profile_id = profile, profile_revision = revision, configuration = {bee = BEE}}},
        terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "consent"},
        metadata = {profile_id = profile, profile_revision = revision}, state = "active", revision = 1, used = 0, created_at = clock.now()}
    assert(not grants.create(tx, record))
    return record
end
local function bind(tx: sql.Transaction, binding: string, grant: string)
    assert(tx:execute([[INSERT INTO bee_gateway_bindings
        (binding_id,subject,action_id,attempt_id,thread_id,owner_incarnation,carrier_epoch,tools_json,hooks_json,epoch,credential_generation,expires_at,created_at,placement_backed)
        VALUES (?,'author',?,?,'thread',1,1,'[]','[]',1,0,'2099-01-01T00:00:00.000Z','2026-09-15T00:00:00.000Z',0)]], {binding, binding, binding}))
    local surface = assert(json.encode({authority_grant_id = grant, profile = BEE, base_tools = {"app_tools"}}))
    local state, state_err = store.initialize(tx, binding, surface, "[]", "{}")
    if not state then error(tostring(state_err)) end
end
-- run_attempt records a running placement attempt named like its binding.
local function run_attempt(db: sql.Transaction, attempt_id: string)
    assert(db:execute("INSERT INTO bee_attempts (attempt_id, owner_id, owner_incarnation, thread_id, action_id, prepared_record_id, request_key, request_digest, placement_kind, execution_state, capability, required_cleanup, exit_observation, control_token, created_at, updated_at) " ..
        "VALUES (?, 'owner', 1, 'thread', ?, ?, ?, 'digest', 'native', 'running', 'direct_process', 'direct_process', 'independent', ?, '2026-10-01T00:00:00.000Z', '2026-10-01T00:00:00.000Z')",
        {attempt_id, attempt_id, attempt_id, attempt_id, attempt_id}))
end
local function declaration(grant: string): {[string]: unknown}
    return {authority_grant_id = grant, profile = BEE, base_tools = {"app_tools"}}
end
local function begin(db: sql.DB): sql.Transaction
    local tx, err = db:begin()
    if not tx then error(tostring(err)) end
    return tx
end
local function run()
    test.describe("Saved profile consent and running sessions", function()
        test.it("keeps a running session's consent through an edit and retires it when the session ends", function()
            local db = open()
            local tx = begin(db)
            local old = profile_grant(tx, "profile-1-r1", "profile-1", 1)
            bind(tx, "running", old.grant_id)
            local edited = profile_grant(tx, "profile-1-r2", "profile-1", 2)
            test.is_nil(retire.retire(tx, "node", "workspace", "profile-1", "person", edited.grant_id, true))
            test.not_nil((store.profile_authority(tx, "running", "workspace", declaration(old.grant_id))))
            test.eq(assert(grants.read(tx, old.grant_id)).state, "active")
            test.eq(consent.release(tx, {old.grant_id}, "gateway"), nil)
            test.eq(assert(grants.read(tx, old.grant_id)).state, "active")
            assert(tx:execute("UPDATE bee_gateway_bindings SET revoked_at = '2026-09-16T00:00:00.000Z', sealed_at = '2026-09-16T00:00:00.000Z' WHERE binding_id = 'running'"))
            test.is_nil(consent.release(tx, {old.grant_id, edited.grant_id}, "gateway"))
            test.eq(assert(grants.read(tx, old.grant_id)).state, "revoked")
            test.eq(assert(grants.read(tx, edited.grant_id)).state, "active")
            test.is_nil((store.profile_authority(tx, "running", "workspace", declaration(old.grant_id))))
            tx:rollback()
            db:release()
        end)
        test.it("lets only a live connection opened under a saved profile act under its consent", function()
            local db = open()
            local tx = begin(db)
            local current = profile_grant(tx, "profile-held-r1", "profile-held", 1)
            local now = clock.milliseconds()
            test.contains(tostring(grants.allowed(tx, current, "author", "workspace", now)), "another holder")
            bind(tx, "held", current.grant_id)
            test.is_nil(grants.allowed(tx, current, "author", "workspace", now))
            test.is_nil(grants.allowed(tx, current, "person", "workspace", now))
            test.contains(tostring(grants.allowed(tx, current, "stranger", "workspace", now)), "another holder")
            assert(tx:execute("UPDATE bee_gateway_bindings SET revoked_at = '2026-09-16T00:00:00.000Z' WHERE binding_id = 'held'"))
            test.contains(tostring(grants.allowed(tx, current, "author", "workspace", now)), "another holder")
            tx:rollback()
            db:release()
        end)
        test.it("is not held by the connection of an attempt that ended, without any revocation", function()
            local db = open()
            local tx = begin(db)
            local current = profile_grant(tx, "profile-ended-r1", "profile-ended", 1)
            bind(tx, "ended", current.grant_id)
            local now = clock.milliseconds()
            test.is_nil(grants.allowed(tx, current, "author", "workspace", now))
            test.is_true(consent.in_use(tx, current.grant_id, now))
            assert(tx:execute("UPDATE bee_gateway_bindings SET placement_backed = 1 WHERE binding_id = 'ended'"))
            test.contains(tostring(grants.allowed(tx, current, "author", "workspace", now)), "another holder")
            test.is_false(consent.in_use(tx, current.grant_id, now))
            tx:rollback()
            db:release()
        end)
        test.it("is held by a connection only until its attempt is stopped, exits or fails to start", function()
            local db = open()
            local tx = begin(db)
            local now = clock.milliseconds()
            for _, move in ipairs({{"stopping", "stop_reason = 'stop.requested: by the case'"}, {"exited", "exit_source = 'runner'"}, {"start_failed", "start_failure = 'no child'"}}) do
                local id = "attempt-" .. move[1]
                local current = profile_grant(tx, "profile-" .. move[1], "profile-" .. move[1], 1)
                run_attempt(tx, id)
                bind(tx, id, current.grant_id)
                assert(tx:execute("UPDATE bee_gateway_bindings SET placement_backed = 1 WHERE binding_id = ?", {id}))
                test.is_nil(grants.allowed(tx, current, "author", "workspace", now))
                test.is_true(consent.in_use(tx, current.grant_id, now))
                assert(tx:execute("UPDATE bee_attempts SET execution_state = '" .. move[1] .. "', " .. move[2] .. " WHERE attempt_id = ?", {id}))
                test.contains(tostring(grants.allowed(tx, current, "author", "workspace", now)), "another holder", move[1])
                test.is_false(consent.in_use(tx, current.grant_id, now), move[1])
            end
            tx:rollback()
            db:release()
        end)
        test.it("cuts a live session at once when the person removes the profile", function()
            local db = open()
            local tx = begin(db)
            local current = profile_grant(tx, "profile-2-r1", "profile-2", 1)
            bind(tx, "live", current.grant_id)
            test.not_nil((store.profile_authority(tx, "live", "workspace", declaration(current.grant_id))))
            test.is_nil(retire.retire(tx, "node", "workspace", "profile-2", "person", nil))
            test.eq(assert(grants.read(tx, current.grant_id)).state, "revoked")
            test.is_nil((store.profile_authority(tx, "live", "workspace", declaration(current.grant_id))))
            tx:rollback()
            db:release()
        end)
        test.it("never retires the current revision when a session on it ends", function()
            local db = open()
            local tx = begin(db)
            local current = profile_grant(tx, "profile-3-r1", "profile-3", 1)
            bind(tx, "ended", current.grant_id)
            assert(tx:execute("UPDATE bee_gateway_bindings SET revoked_at = '2026-09-16T00:00:00.000Z' WHERE binding_id = 'ended'"))
            test.is_nil(consent.release(tx, {current.grant_id}, "gateway"))
            test.eq(assert(grants.read(tx, current.grant_id)).state, "active")
            tx:rollback()
            db:release()
        end)
    end)
end
return test.run_cases(run)

local test = require("test")
local sql = require("sql")
local registry = require("registry")
local uuid = require("uuid")
local grants = require("grants")
local service = require("service")
local schema = require("schema")
local bounds = require("bounds")
local clock = require("clock")
type Object = {[string]: unknown}
local function value(result: {ok: boolean,code: string?,message: string?,value: unknown}): Object
    assert(result.ok,tostring(result.code) .. ": " .. tostring(result.message))
    return assert(bounds.object(result.value))
end
local function record(workspace: string, domain: string, now: integer): grants.Grant
    return {grant_id = assert(uuid.v4()),domain = domain,owner_node = "node",workspace_id = workspace,requester_id = "subject",granted_by = "another-person",subject = {principal_id = "subject",audience = "destination"},scope = {type = "exact",parameters = {path = "one"}},terms = {kind = "bounded",time_basis = "absolute"},provenance = {kind = "legacy",source = "test-domain"},metadata = {},state = "active",revision = 1,used = 0,until_ms = now + 100,max_uses = 1,created_at = clock.stamp(now)}
end
-- connections opens the approvals store beside the gateway's, whose bindings a
-- grant of one connection names.
local function connections(): sql.DB
    schema.open("bee.tests.approvals:test_db","bee.approvals.migrations"):release()
    return schema.open("bee.tests.approvals:test_db","bee.gateway.migrations")
end
local function connect(db: sql.DB, binding_id: string, sealed_at: string?)
    assert(db:execute("INSERT INTO bee_gateway_bindings (binding_id, subject, action_id, attempt_id, placement_backed, thread_id, owner_incarnation, carrier_epoch, tools_json, epoch, credential_generation, expires_at, sealed_at, created_at) " ..
        "VALUES (?, 's', 'a', ?, 0, 'th', 1, 1, '[]', 1, 0, '2099-01-01T00:00:00.000Z', ?, '2026-10-01T00:00:00.000Z')",{binding_id,binding_id,sealed_at or sql.NULL}))
end
-- run_attempt records a running placement attempt named like its binding.
local function run_attempt(db: sql.DB, attempt_id: string)
    assert(db:execute("INSERT INTO bee_attempts (attempt_id, owner_id, owner_incarnation, thread_id, action_id, prepared_record_id, request_key, request_digest, placement_kind, execution_state, capability, required_cleanup, exit_observation, control_token, created_at, updated_at) " ..
        "VALUES (?, 'owner', 1, 'thread', ?, ?, ?, 'digest', 'native', 'running', 'direct_process', 'direct_process', 'independent', ?, '2026-10-01T00:00:00.000Z', '2026-10-01T00:00:00.000Z')",
        {attempt_id, attempt_id, attempt_id, attempt_id, attempt_id}))
end
local function define_tests()
    test.describe("common Grant authority",function()
        test.it("keeps owner queries and grant effects inside the caller transaction",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now = clock.milliseconds()
            local grant = record(assert(uuid.v4()),"governance_lease",now)
            grant.metadata = {lease_id = "lease"}
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            local found = assert(grants.find(tx,{domain = grant.domain,owner_node = grant.owner_node,workspace_id = grant.workspace_id,metadata_key = "lease_id",metadata_value = "lease"}))
            test.eq(#found,1)
            test.eq(found[1].grant_id,grant.grant_id)
            test.eq(grants.state(found[1],now),"active")
            test.eq(grants.state(found[1],now + 100),"expired")
            assert(tx:rollback())
            test.eq(grants.read(db,grant.grant_id),nil)
            db:release()
        end)
        test.it("records expiry without undoing admitted uses",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now = clock.milliseconds()
            local grant = record(assert(uuid.v4()),"runtime_lease",now)
            grant.max_uses = nil
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            for index = 1,70 do
                local replay, err = grants.use(tx,grant,tostring(index),string.rep("a",64),grant.revision,"subject",now)
                assert(replay == false,err)
            end
            assert(not grants.expire(tx,grant,now + 100))
            test.eq(grant.used,70)
            test.eq(grant.state,"expired")
            assert(tx:commit())
            db:release()
        end)
        test.it("enforces atomic single-step consume, idempotent retries, scope conflicts, expiry, revocation and rollback",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local grant = record(workspace,"runtime_lease",now)
            grant.max_uses = 2
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            assert(tx:commit())

            local digest_a, digest_b = string.rep("a",64),string.rep("b",64)
            -- Rollback inside a caller transaction leaves neither used nor grant_uses mutated.
            tx = assert(db:begin())
            local rolled = assert(grants.read(tx,grant.grant_id))
            local replayed, err = grants.use(tx,rolled,"rolled-1",digest_a,rolled.revision,"subject",now)
            assert(replayed == false,err)
            assert(tx:rollback())
            local untouched = assert(grants.read(db,grant.grant_id))
            test.eq(untouched.used,0)
            test.eq(untouched.revision,1)
            test.eq(#assert(db:query("SELECT * FROM bee_approval_grant_uses WHERE grant_id = ?",{grant.grant_id})),0)

            -- Atomic consume increments used and revision by 1; identical retry replays without spending another use.
            tx = assert(db:begin())
            local live = assert(grants.read(tx,grant.grant_id))
            replayed, err = grants.use(tx,live,"use-1",digest_a,live.revision,"subject",now)
            assert(replayed == false,err)
            test.eq(live.used,1)
            test.eq(live.revision,2)
            local retry, retry_err = grants.use(tx,live,"use-1",digest_a,live.revision,"subject",now)
            assert(retry == true,retry_err)
            test.eq(live.used,1)
            test.eq(live.revision,2)
            -- Same effect_key with a different digest conflicts.
            local conflict, conflict_err = grants.use(tx,live,"use-1",digest_b,live.revision,"subject",now)
            test.is_nil(conflict)
            test.contains(tostring(conflict_err),"CONFLICT:")
            -- Exact expiry boundary blocks new effects while already-admitted effect still replays.
            local expired_use, expired_err = grants.use(tx,live,"use-expired",digest_a,live.revision,"subject",now + 100)
            test.is_nil(expired_use)
            test.contains(tostring(expired_err),"DENIED:")
            local expired_retry, expired_retry_err = grants.use(tx,live,"use-1",digest_a,live.revision,"subject",now + 100)
            assert(expired_retry == true,expired_retry_err)
            -- Revocation blocks remaining uses while preserving admitted replay.
            assert(not grants.revoke(tx,live,live.revision,"person",now + 1))
            test.eq(live.state,"revoked")
            local after_revoke, revoke_use_err = grants.use(tx,live,"use-2",digest_a,live.revision,"subject",now + 2)
            test.is_nil(after_revoke)
            test.contains(tostring(revoke_use_err),"DENIED:")
            local admitted_retry, admitted_retry_err = grants.use(tx,live,"use-1",digest_a,live.revision,"subject",now + 2)
            assert(admitted_retry == true,admitted_retry_err)
            assert(tx:commit())
            db:release()
        end)
        test.it("is written by the grants module alone",function()
            local seen = 0
            for _, kind in ipairs({"library.lua","function.lua","process.lua"}) do
                for _, entry in ipairs(assert(registry.find({[".kind"] = kind}))) do
                    local data = bounds.object(entry.data)
                    local source = data and data.source
                    if type(source) == "string" and entry.id:sub(1,10) ~= "bee.tests." then
                        seen = seen + 1
                        local imports = bounds.object(data.imports) or {}
                        for _, statement in ipairs({"INSERT INTO bee_approval_grant","UPDATE bee_approval_grant","DELETE FROM bee_approval_grant"}) do
                            if source:find(statement,1,true) then test.eq(entry.id,"bee.approvals.grants:store") end
                        end
                        for name, target in pairs(imports) do
                            if target == "bee.approvals.grants:store" and source:find("%f[%w_]" .. tostring(name) .. "%.create%(") then
                                test.eq(entry.id:sub(1,14),"bee.approvals.",entry.id .. " writes a grant row itself")
                            end
                        end
                    end
                end
            end
            test.is_true(seen > 100,"read " .. tostring(seen) .. " sources")
        end)
        test.it("admits only its holder in its workspace",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local grant = record(workspace,"runtime_lease",now)
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            test.is_nil(grants.allowed(tx,grant,"subject",workspace,now))
            test.contains(tostring(grants.allowed(tx,grant,"another-person",workspace,now)),"DENIED")
            test.contains(tostring(grants.allowed(tx,grant,"subject","another-workspace",now)),"DENIED")
            local used, err = grants.use(tx,grant,"effect",string.rep("a",64),grant.revision,"another-person",now)
            test.is_nil(used)
            test.contains(tostring(err),"DENIED")
            assert(tx:rollback())
            db:release()
        end)
        test.it("lists all workspace domains in one place with their provenance and revocation",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local tx = assert(db:begin())
            for _, domain in ipairs({"follow_source","docker_environment","gateway_access","runtime_lease"}) do
                local grant = record(workspace,domain,now)
                assert(not grants.create(tx,grant))
            end
            assert(tx:commit())
            local listed = value(service.execute(db,"person","grant",{operation = "list",workspace_id = workspace},now))
            local rows = assert(bounds.array(listed.grants,64))
            test.eq(#rows,4)
            for _, raw in ipairs(rows) do
                local grant = assert(bounds.object(raw))
                test.eq(assert(bounds.object(grant.provenance)).kind,"legacy")
                value(service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = grant.revision},now))
                local detail = value(service.execute(db,"person","grant",{operation = "read",grant_id = grant.grant_id},now))
                test.eq(assert(bounds.object(detail.grant)).state,"revoked")
            end
            test.eq(#assert(bounds.array(value(service.execute(db,"person","grant",{operation = "list",workspace_id = workspace},now)).grants,64)),4)
            db:release()
        end)
        test.it("ends a binding grant with the attempt of its connection, without any revocation",function()
            local db = connections()
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local binding_id = "binding-" .. assert(uuid.v4())
            connect(db,binding_id,nil)
            local grant = record(workspace,"gateway_access",now)
            grant.terms = {kind = "binding",time_basis = "absolute"}
            grant.metadata = {binding_id = binding_id}
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            assert(tx:commit())
            test.eq(assert(grants.read(db,grant.grant_id)).state,"active")
            assert(db:execute("UPDATE bee_gateway_bindings SET placement_backed = 1 WHERE binding_id = ?",{binding_id}))
            test.eq(assert(grants.read(db,grant.grant_id)).state,"revoked")
            assert(db:execute("DELETE FROM bee_gateway_bindings WHERE binding_id = ?",{binding_id}))
            db:release()
        end)
        test.it("ends a binding grant as the attempt of its connection is stopped, exits or fails to start",function()
            local db = connections()
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            for _, move in ipairs({{"stopping", "stop_reason = 'stop.requested: by the case'"}, {"exited", "exit_source = 'runner'"}, {"start_failed", "start_failure = 'no child'"}}) do
                local binding_id = "binding-" .. assert(uuid.v4())
                run_attempt(db, binding_id)
                connect(db,binding_id,nil)
                assert(db:execute("UPDATE bee_gateway_bindings SET placement_backed = 1 WHERE binding_id = ?",{binding_id}))
                local grant = record(workspace,"gateway_access",now)
                grant.terms = {kind = "binding",time_basis = "absolute"}
                grant.metadata = {binding_id = binding_id}
                local tx = assert(db:begin())
                assert(not grants.create(tx,grant))
                assert(tx:commit())
                test.eq(assert(grants.read(db,grant.grant_id)).state,"active")
                assert(db:execute("UPDATE bee_attempts SET execution_state = '" .. move[1] .. "', " .. move[2] .. " WHERE attempt_id = ?",{binding_id}))
                test.eq(assert(grants.read(db,grant.grant_id)).state,"revoked",move[1])
                assert(db:execute("DELETE FROM bee_gateway_bindings WHERE binding_id = ?",{binding_id}))
                assert(db:execute("DELETE FROM bee_attempts WHERE attempt_id = ?",{binding_id}))
            end
            db:release()
        end)
        test.it("persists revocation on a physically active grant whose binding is already sealed",function()
            local db = connections()
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local binding_id = "binding-" .. assert(uuid.v4())
            connect(db,binding_id,clock.stamp(now))
            local grant = record(workspace,"gateway_access",now)
            grant.terms = {kind = "binding",time_basis = "absolute"}
            grant.metadata = {binding_id = binding_id}
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            assert(tx:commit())

            -- Observed state is revoked due to sealed binding, while physical row is still active.
            test.eq(assert(grants.read(db,grant.grant_id)).state,"revoked")
            test.eq(assert(db:query("SELECT state FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id}))[1].state,"active")

            -- Stale revision must still conflict without mutating the grant.
            test.eq(service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 2},now).code,"CONFLICT")
            test.eq(assert(db:query("SELECT state FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id}))[1].state,"active")

            -- Revoking at the live revision persists revocation.
            local revoked = service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 1},now)
            test.eq(revoked.ok,true,tostring(revoked.message))
            test.eq(revoked.replayed,false)
            test.eq(assert(db:query("SELECT state FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id}))[1].state,"revoked")

            -- Unsealing the binding cannot resurrect the explicitly revoked grant.
            assert(db:execute("UPDATE bee_gateway_bindings SET sealed_at = NULL,expires_at = '2099-01-01T00:00:00.000Z' WHERE binding_id = ?",{binding_id}))
            test.eq(assert(grants.read(db,grant.grant_id)).state,"revoked")

            -- Repeated revoke replays.
            local replayed = service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 1},now)
            test.eq(replayed.ok,true,tostring(replayed.message))
            test.eq(replayed.replayed,true)
            assert(db:execute("DELETE FROM bee_gateway_bindings WHERE binding_id = ?",{binding_id}))
            db:release()
        end)
    end)
end
return test.run_cases(define_tests)

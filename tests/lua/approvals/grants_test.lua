local test = require("test")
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
    return {grant_id = assert(uuid.v4()),domain = domain,owner_node = "node",workspace_id = workspace,requester_id = "subject",granted_by = "another-person",subject = {principal_id = "subject",audience = "destination"},scope = {type = "exact",parameters = {path = "one"}},terms = {kind = "bounded",time_basis = "absolute"},provenance = {kind = "legacy",source = "test-domain"},metadata = {},state = "active",revision = 1,used = 0,reserved = 0,until_ms = now + 100,max_uses = 1,created_at = clock.stamp(now)}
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
            test.eq(grants.count_active(tx,grant.domain,grant.owner_node,grant.workspace_id,now),1)
            test.eq(grants.count_active(tx,grant.domain,grant.owner_node,grant.workspace_id,now + 100),0)
            assert(not grants.register_effect(tx,grant.grant_id,"placement.folder_trust","attempt",{home_path = "fixture"}))
            test.eq(#assert(tx:query("SELECT * FROM bee_approval_grant_effects WHERE grant_id = ?",{grant.grant_id})),1)
            assert(not grants.retire_effect(tx,"placement.folder_trust","attempt"))
            test.eq(#assert(tx:query("SELECT * FROM bee_approval_grant_effects WHERE grant_id = ?",{grant.grant_id})),0)
            assert(tx:rollback())
            test.eq(grants.read(db,grant.grant_id),nil)
            db:release()
        end)
        test.it("pages durable use history and records expiry without undoing admitted uses",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now = clock.milliseconds()
            local grant = record(assert(uuid.v4()),"runtime_lease",now)
            grant.max_uses = nil
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            for index = 1,70 do
                local replay, err = grants.use(tx,grant,"consume",tostring(index),string.rep("a",64),grant.revision,"subject",now)
                assert(replay == false,err)
            end
            assert(not grants.expire(tx,grant,now + 100))
            test.eq(grant.used,70)
            test.eq(grant.state,"expired")
            assert(tx:commit())
            local first = value(service.execute(db,"subject","grant",{operation = "history",grant_id = grant.grant_id},now + 100))
            test.eq(#assert(bounds.array(first.history,64)),64)
            test.eq(first.more,true)
            local second = value(service.execute(db,"subject","grant",{operation = "history",grant_id = grant.grant_id,after_revision = first.next_revision},now + 100))
            local history = assert(bounds.array(second.history,64))
            test.eq(#history,8)
            test.eq(assert(bounds.object(history[#history])).kind,"grant.expired")
            test.eq(second.more,false)
            db:release()
        end)
        test.it("keeps reservations distinct, fences competing uses, and replays only admitted effects",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now = clock.milliseconds()
            local grant = record(assert(uuid.v4()),"governance_lease",now)
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant)); assert(tx:commit())
            local input: Object = {operation = "reserve",grant_id = grant.grant_id,expected_revision = 1,subject = grant.subject,scope = grant.scope,effect_key = "a"}
            value(service.execute(db,"subject","grant",input,now))
            local reserved = value(service.execute(db,"subject","grant",{operation = "read",grant_id = grant.grant_id},now))
            local current = assert(bounds.object(reserved.grant))
            test.eq(current.used,0); test.eq(current.reserved,1); test.eq(current.state,"exhausted")
            input.effect_key = "b"
            test.eq(service.execute(db,"subject","grant",input,now).ok,false)
            input.effect_key,input.operation,input.expected_revision = "a","release",2
            value(service.execute(db,"subject","grant",input,now))
            input.effect_key,input.operation,input.expected_revision = "c","reserve",3
            value(service.execute(db,"subject","grant",input,now))
            test.eq(service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 3},now).code,"CONFLICT")
            value(service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 4},now))
            input.operation,input.expected_revision = "admit",4
            test.eq(service.execute(db,"subject","grant",input,now).ok,false)
            local expired = record(grant.workspace_id,"governance_lease",now)
            tx = assert(db:begin()); assert(not grants.create(tx,expired)); assert(tx:commit())
            input = {operation = "reserve",grant_id = expired.grant_id,expected_revision = 1,subject = expired.subject,scope = expired.scope,effect_key = "d"}
            value(service.execute(db,"subject","grant",input,now))
            input.operation,input.expected_revision = "admit",2
            test.eq(service.execute(db,"subject","grant",input,now + 100).ok,false)
            value(service.execute(db,"subject","grant",input,now + 99))
            test.eq(service.execute(db,"subject","grant",input,now + 100).replayed,true)
            value(service.execute(db,"person","grant",{operation = "revoke",grant_id = expired.grant_id,expected_revision = 3},now + 100))
            test.eq(service.execute(db,"subject","grant",input,now + 101).replayed,true)
            input.operation,input.effect_key,input.expected_revision = "reserve","e",4
            test.eq(service.execute(db,"subject","grant",input,now + 101).ok,false)
            db:release()
        end)
        test.it("does not wake the worker for a read and keeps its reply a first answer",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local lease = record(workspace,"governance_lease",now)
            local tx = assert(db:begin())
            assert(not grants.create(tx,lease)); assert(tx:commit())
            local before = assert(db:query("SELECT COUNT(*) AS n FROM bee_approval_grant_history"))[1].n
            local reads: {Object} = {
                {operation = "list",workspace_id = workspace},
                {operation = "read",grant_id = lease.grant_id},
                {operation = "history",grant_id = lease.grant_id},
                {operation = "check",grant_id = lease.grant_id,subject = lease.subject,scope = lease.scope},
            }
            for _,read in ipairs(reads) do
                local result = service.execute(db,"person","grant",read,now)
                assert(result.ok,tostring(read.operation) .. ": " .. tostring(result.code) .. " " .. tostring(result.message))
                test.eq(result.replayed,false)
                test.eq(service.reads_only("grant",read),true)
            end
            test.eq(assert(db:query("SELECT COUNT(*) AS n FROM bee_approval_grant_history"))[1].n,before)
            test.eq(service.reads_only("events",{}),true)
            test.eq(service.reads_only("events",{acknowledge = {"absent"}}),false)
            test.eq(service.reads_only("grant",{operation = "revoke"}),false)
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
            local replayed, err = grants.use(tx,rolled,"consume","rolled-1",digest_a,rolled.revision,"subject",now)
            assert(replayed == false,err)
            assert(tx:rollback())
            local untouched = assert(grants.read(db,grant.grant_id))
            test.eq(untouched.used,0)
            test.eq(untouched.revision,1)
            test.eq(#assert(db:query("SELECT * FROM bee_approval_grant_uses WHERE grant_id = ?",{grant.grant_id})),0)

            -- Atomic consume increments used and revision by 1; identical retry replays without spending another use.
            tx = assert(db:begin())
            local live = assert(grants.read(tx,grant.grant_id))
            replayed, err = grants.use(tx,live,"consume","use-1",digest_a,live.revision,"subject",now)
            assert(replayed == false,err)
            test.eq(live.used,1)
            test.eq(live.revision,2)
            local retry, retry_err = grants.use(tx,live,"consume","use-1",digest_a,live.revision,"subject",now)
            assert(retry == true,retry_err)
            test.eq(live.used,1)
            test.eq(live.revision,2)
            -- Same effect_key with a different digest conflicts.
            local conflict, conflict_err = grants.use(tx,live,"consume","use-1",digest_b,live.revision,"subject",now)
            test.is_nil(conflict)
            test.contains(tostring(conflict_err),"CONFLICT:")
            -- Exact expiry boundary blocks new effects while already-admitted effect still replays.
            local expired_use, expired_err = grants.use(tx,live,"consume","use-expired",digest_a,live.revision,"subject",now + 100)
            test.is_nil(expired_use)
            test.contains(tostring(expired_err),"DENIED:")
            local expired_retry, expired_retry_err = grants.use(tx,live,"consume","use-1",digest_a,live.revision,"subject",now + 100)
            assert(expired_retry == true,expired_retry_err)
            -- Revocation blocks remaining uses and fences any pending reservation while preserving admitted replay.
            local reserved, reserve_err = grants.use(tx,live,"reserve","use-reserved",digest_a,live.revision,"subject",now)
            assert(reserved == false,reserve_err)
            assert(not grants.revoke(tx,live,live.revision,"person",now + 1))
            test.eq(live.state,"revoked")
            local fenced = assert(tx:query("SELECT state FROM bee_approval_grant_uses WHERE grant_id = ? AND effect_key = 'use-reserved'",{grant.grant_id}))[1]
            test.eq(fenced.state,"fenced")
            local after_revoke, revoke_use_err = grants.use(tx,live,"consume","use-2",digest_a,live.revision,"subject",now + 2)
            test.is_nil(after_revoke)
            test.contains(tostring(revoke_use_err),"DENIED:")
            local fenced_retry, fenced_err = grants.use(tx,live,"consume","use-reserved",digest_a,live.revision,"subject",now + 2)
            test.is_nil(fenced_retry)
            test.contains(tostring(fenced_err),"DENIED:")
            local admitted_retry, admitted_retry_err = grants.use(tx,live,"consume","use-1",digest_a,live.revision,"subject",now + 2)
            assert(admitted_retry == true,admitted_retry_err)
            assert(tx:commit())
            db:release()
        end)
        test.it("lists all workspace domains in one place with legacy provenance and revocation history",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local tx = assert(db:begin())
            for _, domain in ipairs({"follow_source","profile_choices","docker_environment","gateway_access","runtime_lease"}) do
                local grant = record(workspace,domain,now)
                assert(not grants.create(tx,grant))
            end
            assert(tx:commit())
            local listed = value(service.execute(db,"person","grant",{operation = "list",workspace_id = workspace},now))
            local rows = assert(bounds.array(listed.grants,64))
            test.eq(#rows,5)
            for _, raw in ipairs(rows) do
                local grant = assert(bounds.object(raw))
                test.eq(assert(bounds.object(grant.provenance)).kind,"legacy")
                value(service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = grant.revision},now))
                local detail = value(service.execute(db,"person","grant",{operation = "history",grant_id = grant.grant_id},now))
                test.eq(assert(bounds.object(detail.grant)).state,"revoked")
                test.eq(#assert(bounds.array(detail.history,64)),2)
            end
            test.eq(#assert(bounds.array(value(service.execute(db,"person","grant",{operation = "list",workspace_id = workspace},now)).grants,64)),5)
            db:release()
        end)
        test.it("persists revocation on a physically active grant whose binding is already sealed",function()
            local db = schema.open("bee.tests.approvals:test_db","bee.approvals.migrations")
            local now, workspace = clock.milliseconds(),assert(uuid.v4())
            local binding_id = "binding-" .. assert(uuid.v4())
            assert(db:execute("CREATE TABLE IF NOT EXISTS bee_gateway_bindings(binding_id TEXT PRIMARY KEY,expires_at TEXT,revoked_at TEXT,sealed_at TEXT)"))
            assert(db:execute("INSERT INTO bee_gateway_bindings(binding_id,expires_at,revoked_at,sealed_at) VALUES (?,'2099-01-01T00:00:00.000Z',NULL,?)",{binding_id,clock.stamp(now)}))
            local grant = record(workspace,"gateway_access",now)
            grant.terms = {kind = "binding",time_basis = "absolute"}
            grant.metadata = {binding_id = binding_id}
            local tx = assert(db:begin())
            assert(not grants.create(tx,grant))
            assert(tx:commit())

            -- Observed state is revoked due to sealed binding, while physical row is still active.
            test.eq(assert(grants.read(db,grant.grant_id)).state,"revoked")
            test.eq(assert(db:query("SELECT state FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id}))[1].state,"active")

            -- Stale revision must still conflict without mutating the grant or adding history.
            test.eq(service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 2},now).code,"CONFLICT")
            test.eq(assert(db:query("SELECT state FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id}))[1].state,"active")
            test.eq(#assert(db:query("SELECT kind FROM bee_approval_grant_history WHERE grant_id = ?",{grant.grant_id})),1)

            -- Revoking at the live revision persists revocation and records grant.revoked once.
            local revoked = service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 1},now)
            test.eq(revoked.ok,true,tostring(revoked.message))
            test.eq(revoked.replayed,false)
            test.eq(assert(db:query("SELECT state FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id}))[1].state,"revoked")

            -- Unsealing the binding cannot resurrect the explicitly revoked grant.
            assert(db:execute("UPDATE bee_gateway_bindings SET sealed_at = NULL,expires_at = '2099-01-01T00:00:00.000Z' WHERE binding_id = ?",{binding_id}))
            test.eq(assert(grants.read(db,grant.grant_id)).state,"revoked")

            -- Repeated revoke replays without adding a second grant.revoked entry.
            local replayed = service.execute(db,"person","grant",{operation = "revoke",grant_id = grant.grant_id,expected_revision = 1},now)
            test.eq(replayed.ok,true,tostring(replayed.message))
            test.eq(replayed.replayed,true)
            local history = assert(db:query("SELECT kind FROM bee_approval_grant_history WHERE grant_id = ? ORDER BY revision",{grant.grant_id}))
            test.eq(#history,2)
            test.eq(history[1].kind,"grant.created")
            test.eq(history[2].kind,"grant.revoked")

            assert(db:execute("DELETE FROM bee_gateway_bindings WHERE binding_id = ?",{binding_id}))
            db:release()
        end)
    end)
end
return test.run_cases(define_tests)

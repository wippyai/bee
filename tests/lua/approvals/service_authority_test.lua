-- MIT. Approval service authority.
local test = require("test")
local events = require("events")
local principals = require("principals")
local bounds = require("bounds")
local registry = require("registry")
local process = require("process")
local service = require("service")
local fixture = require("fixture").new()
local REQUESTER = fixture.REQUESTER
local OTHER_REQUESTER = fixture.OTHER_REQUESTER
local ALICE = fixture.ALICE
local key = fixture.key
local scope = fixture.scope
local requester = fixture.requester
local value = fixture.value
local code = fixture.code
local open_test_store = fixture.open_test_store
local executed = fixture.executed
local proposal = fixture.proposal
local request_of = fixture.request_of

local function define_tests()
    test.describe("Approval owner authority", function()
        fixture.setup("bee.tests.approvals:service_authority_db")
        test.it("scopes restored approval snapshots and catch-up to their native owner", function()
            local db = open_test_store()
            local workspace = "ws-restored-" .. key()
            local old = executed(service.execute(db, REQUESTER, "request", request_of(workspace), nil, requester))
            local current = executed(service.execute(db, REQUESTER, "request", request_of(workspace), nil, requester))
            assert(db:execute("UPDATE bee_approval_requests SET owner_node = ? WHERE approval_id = ?", {"previous-owner", old.approval_id}))
            local snapshot = executed(service.execute(db, ALICE, "feed_snapshot", {workspace_id = workspace}, nil, nil))
            local page = executed(service.execute(db, ALICE, "feed_read_after", {workspace_id = workspace, cursor = 0,
                expected_scope_revision = snapshot.scope_revision}, nil, nil))
            local items, events = principals.objects(snapshot.items), principals.objects(page.events)
            test.eq(#items, 1)
            test.eq(items[1].key, current.approval_id)
            test.eq(#events, 1)
            test.eq(events[1].projection_key, current.approval_id)
            test.eq(snapshot.complete, true)
            test.eq(page.more, false)
            db:release()
        end)
        test.it("rejects corrupt persisted approval effect metadata", function()
            local store = open_test_store()
            local created = executed(service.execute(store, REQUESTER, "request", request_of("ws-" .. key()), nil, requester))
            local _, corrupt_error = store:execute("UPDATE bee_approval_requests SET effect_state = 'failed', effect_result_json = 'broken' WHERE approval_id = ?", {created.approval_id})
            test.eq(corrupt_error, nil)
            local result = service.execute(store, REQUESTER, "read", {approval_id = created.approval_id}, nil, nil)
            test.eq(result.ok, false)
            test.eq(result.code, "STORAGE")
            local _, restore_error = store:execute("UPDATE bee_approval_requests SET effect_state = NULL, effect_result_json = NULL WHERE approval_id = ?", {created.approval_id})
            test.eq(restore_error, nil)
            local _, version_error = store:execute("UPDATE bee_approval_requests SET contract_version = 99 WHERE approval_id = ?", {created.approval_id})
            test.not_nil(version_error)
            store:release()
        end)
        test.it("refuses corrupt embedded decision metadata and legacy contract versions plainly", function()
            local db = open_test_store()
            local asked = request_of("ws-refuse-legacy-" .. key(), {ttl_ms = 10,
                proposal = {kind = "operation", ref = "bee.test:effect", revision = "1", payload = {target = "same"}}})
            local created = executed(service.execute(db, REQUESTER, "request", asked, 1000, nil))
            local _, constraint_error = db:execute("UPDATE bee_approval_requests SET contract_version = 1 WHERE approval_id = ?", {created.approval_id})
            test.not_nil(constraint_error)
            executed(service.execute(db, ALICE, "decide", {approval_id = created.approval_id, expected_revision = 1,
                proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest, decision = "approved"}, 1001, nil))
            local original = assert(db:query("SELECT decision_json FROM bee_approval_requests WHERE approval_id = ?", {created.approval_id}))[1].decision_json
            assert(db:execute("UPDATE bee_approval_requests SET decision_json = '{}' WHERE approval_id = ?", {created.approval_id}))
            test.eq(service.execute(db, REQUESTER, "read", {approval_id = created.approval_id}, 1002, nil).code, "STORAGE")
            assert(db:execute("UPDATE bee_approval_requests SET decision_json = ? WHERE approval_id = ?", {original, created.approval_id}))
            test.eq(executed(service.execute(db, REQUESTER, "read", {approval_id = created.approval_id}, 1002, nil)).state, "decided")
            db:release()
        end)
    end)
end
return test.run_cases(define_tests)

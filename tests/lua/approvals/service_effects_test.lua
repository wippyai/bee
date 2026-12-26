-- MIT. What an approval lets its requester do, and what becomes of it.
local test = require("test")
local bounds = require("bounds")
local service = require("service")
local store = require("store")
local fixture = require("fixture").new()
local REQUESTER = fixture.REQUESTER
local ALICE = fixture.ALICE
local OUTBOX = fixture.OUTBOX
local key = fixture.key
local requester = fixture.requester
local alice = fixture.alice
local owner = fixture.owner
local call = fixture.call
local value = fixture.value
local code = fixture.code
local open_test_store = fixture.open_test_store
local executed = fixture.executed
local proposal = fixture.proposal
local request_of = fixture.request_of
local effect_wake = fixture.effect_wake
local OTHER_REQUESTER = fixture.OTHER_REQUESTER
local approved_publication, report = fixture.approved_publication, fixture.report

local function decided(db: sql.DB, request: {[string]: unknown}, at: integer, decision: string): {[string]: unknown}
    local created = executed(service.execute(db, REQUESTER, "request", request, at, requester))
    return executed(service.execute(db, ALICE, "decide", {approval_id = created.approval_id, expected_revision = 1,
        proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest, decision = decision}, at + 1, nil))
end
local function use_of(approved: {[string]: unknown}, operation: string): {[string]: unknown}
    return {approval_id = approved.approval_id, proposal_digest = approved.proposal_digest, effect_key = operation}
end
local function define_tests()
    test.describe("Approval uses and outcomes", function()
        fixture.setup("bee.tests.approvals:service_effects_db")
        test.it("wakes the owner whose rows a decision wrote", function()
            local workspace = "ws-publish-wake-" .. key()
            local created = value(call(requester, "request", request_of(workspace,
                {proposal = {kind = "operation", ref = "bee.hub:publish", revision = "1", payload = {binding_id = "absent"}}})))
            effect_wake("bee.gateway.external", function()
                value(call(alice, "decide", {approval_id = created.approval_id, expected_revision = created.revision,
                    proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest, decision = "approved"}))
            end)
            local db = assert(service.open())
            local work = assert(db:query("SELECT kind, binding_id FROM bee_gateway_hub_changes WHERE approval_id = ?", {created.approval_id}))
            assert(db:execute("DELETE FROM bee_gateway_hub_changes WHERE approval_id = ?", {created.approval_id}))
            db:release()
            test.eq(#work, 1)
            test.eq(work[1].kind, "publication")
            test.eq(work[1].binding_id, "absent")
        end)
        test.it("decides nothing in a batch one owner refuses", function()
            local db = open_test_store()
            local workspace = "ws-batch-refused-" .. key()
            local plain = executed(service.execute(db, REQUESTER, "request", request_of(workspace), 1000, requester))
            local owned = executed(service.execute(db, REQUESTER, "request", request_of(workspace,
                {proposal = {kind = "operation", ref = "bee.hub:publish", revision = "1", payload = {}}}), 1000, requester))
            local items: {unknown} = {}
            for _, view in ipairs({plain, owned}) do
                items[#items + 1] = {approval_id = view.approval_id, expected_revision = 1, proposal_digest = view.proposal_digest,
                    reviewed_digest = view.reviewed_digest, decision = "approved"}
            end
            local refused = service.execute(db, ALICE, "decide_batch", {decisions = items}, 1001, nil)
            test.eq(refused.ok, false)
            test.contains(tostring(refused.message), "names no binding")
            for _, view in ipairs({plain, owned}) do
                test.eq(executed(service.execute(db, REQUESTER, "read", {approval_id = view.approval_id}, 1002, nil)).state, "pending")
            end
            test.eq(#assert(db:query("SELECT * FROM bee_approval_grants WHERE approval_id = ?", {plain.approval_id})), 0)
            db:release()
        end)
        test.it("spends an approval on one operation, once, and fences new use on revocation", function()
            local db = open_test_store()
            local approved = decided(db, request_of("ws-use-" .. key()), 1000, "allow_once")
            local first = service.execute(db, REQUESTER, "consume", use_of(approved, "one"), 1002, nil)
            test.eq(first.ok, true, first.message)
            test.eq(first.replayed, false)
            test.eq(service.execute(db, REQUESTER, "consume", use_of(approved, "one"), 1003, nil).replayed, true)
            test.eq(service.execute(db, REQUESTER, "consume", use_of(approved, "two"), 1003, nil).code, "CONFLICT")
            test.eq(service.execute(db, OTHER_REQUESTER, "consume", use_of(approved, "one"), 1003, nil).code, "DENIED")
            local grant = tostring(approved.approval_id) .. ":grant"
            local spent = assert(bounds.object(executed(service.execute(db, REQUESTER, "grant", {operation = "read", grant_id = grant}, 1003, nil)).grant))
            test.eq(spent.used, 1)
            test.eq(spent.state, "exhausted")
            executed(service.execute(db, REQUESTER, "grant", {operation = "revoke", grant_id = grant, expected_revision = spent.revision}, 1004, nil))
            test.eq(service.execute(db, REQUESTER, "consume", use_of(approved, "one"), 1005, nil).replayed, true)

            local unused = decided(db, request_of("ws-use-" .. key()), 1000, "allow_once")
            executed(service.execute(db, REQUESTER, "grant", {operation = "revoke", grant_id = tostring(unused.approval_id) .. ":grant", expected_revision = 1}, 1002, nil))
            test.eq(service.execute(db, REQUESTER, "consume", use_of(unused, "one"), 1003, nil).code, "DENIED")
            db:release()
        end)
        test.it("keeps the deadline of a decision apart from the deadline of its use", function()
            local db = open_test_store()
            local approved = decided(db, request_of("ws-deadline-" .. key(), {ttl_ms = 10}), 1000, "approved")
            executed(service.execute(db, REQUESTER, "consume", use_of(approved, "late"), 1500, nil))
            test.eq(service.execute(db, REQUESTER, "consume", use_of(approved, "late"), 100000000, nil).replayed, true)
            local idle = decided(db, request_of("ws-deadline-" .. key(), {ttl_ms = 10}), 1000, "approved")
            test.eq(service.execute(db, REQUESTER, "consume", use_of(idle, "late"), 100000000, nil).code, "DENIED")
            db:release()
        end)
        test.it("owes the asking session every terminal outcome", function()
            local db = open_test_store()
            local session = "bs:asking-" .. key()
            for _, ending in ipairs({"approved", "denied", "expired", "withdrawn", "superseded", "invalidated"}) do
                local created = executed(service.execute(db, session, "request", request_of("ws-terminal-" .. key(), {ttl_ms = 10}), 1000, nil))
                local fence: {[string]: unknown} = {approval_id = created.approval_id, expected_revision = 1, proposal_digest = created.proposal_digest}
                if ending == "approved" or ending == "denied" then
                    fence.decision = ending
                    executed(service.execute(db, ALICE, "decide", fence, 1005, nil))
                elseif ending == "expired" then executed(service.execute(db, OUTBOX, "reconcile", {}, 1011, nil))
                elseif ending == "withdrawn" then executed(service.execute(db, session, "withdraw", fence, 1005, nil))
                else fence.outcome = ending; executed(service.execute(db, session, "end_request", fence, 1005, nil)) end
                test.eq(assert(db:query("SELECT notice_revision FROM bee_approval_requests WHERE approval_id = ?", {created.approval_id}))[1].notice_revision, 2)
            end
            db:release()
        end)
        test.it("records what became of approved work once", function()
            local db = open_test_store()
            local approved = approved_publication(db, "ws-outcome-" .. key(), "bs:outcome", "Publish?")
            test.is_nil(approved.effect)
            test.is_nil(assert(db:query("SELECT notice_revision FROM bee_approval_requests WHERE approval_id = ?", {approved.approval_id}))[1].notice_revision)
            report(db, approved.approval_id, "succeeded", {ok = true})
            report(db, approved.approval_id, "succeeded", {ok = true})
            local tx = assert(db:begin())
            test.contains(tostring(store.complete(tx, tostring(approved.approval_id), "failed", "{}", "2026-01-01T00:00:00.000Z")), "CONFLICT")
            assert(tx:rollback())
            local done = executed(service.execute(db, "bee.gov.activation", "read", {approval_id = approved.approval_id}, 1002, nil))
            test.eq(assert(bounds.object(done.effect)).state, "succeeded")
            test.eq(done.revision, 3)
            test.not_nil(done.effect_completed_at)
            db:release()
        end)
    end)
end
return test.run_cases(define_tests)

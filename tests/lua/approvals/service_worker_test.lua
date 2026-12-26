-- MIT. Approval service worker.
local test = require("test")
local events = require("events")
local channel = require("channel")
local time = require("time")
local principals = require("principals")
local bounds = require("bounds")
local registry = require("registry")
local process = require("process")
local service = require("service")
local worker = require("worker")
local store = require("store")
local thread_harness = require("thread_harness")
local fixture = require("fixture").new()
local REQUESTER = fixture.REQUESTER
local ALICE = fixture.ALICE
local key = fixture.key
local requester = fixture.requester
local launcher = fixture.launcher
local stranger = fixture.stranger
local alice = fixture.alice
local outsider = fixture.outsider
local manager = fixture.manager
local owner = fixture.owner
local call = fixture.call
local value = fixture.value
local code = fixture.code
local open_test_store = fixture.open_test_store
local executed = fixture.executed
local proposal = fixture.proposal
local attempt_proposal = fixture.attempt_proposal
local request_of = fixture.request_of
local thread = fixture.thread
local thread_records = fixture.thread_records
local until_records = fixture.until_records
local until_notices = fixture.until_notices

local function define_tests()
    test.describe("Approval owner worker", function()
        fixture.setup("bee.tests.approvals:service_worker_db")
        test.it("commits a request and its decision to the thread exactly once", function()
            local workspace = "ws-" .. key()
            local thread_id = thread_harness.thread(launcher, "Approvals")
            thread_harness.value(launcher:call("admit_action", {thread_id = thread_id, idempotency_key = key(), action_id = "a1", admitted = thread_harness.admitted()}))
            thread_harness.value(launcher:call("prepare_attempt", {thread_id = thread_id, idempotency_key = key(), action_id = "a1", attempt_id = thread_harness.attempt(thread_id, "t1"), prepared = thread_harness.prepared()}))
            test.eq(code(call(requester, "request", request_of(workspace, {thread_id = thread_id, proposal = attempt_proposal(nil, thread_harness.attempt(thread_id, "t1"))}))), "INVALID_ARGUMENT")
            test.eq(code(call(requester, "request", request_of(workspace, {thread_id = thread_id, proposal = attempt_proposal("a1", "t9")}))), "INVALID_ARGUMENT")
            test.eq(code(call(requester, "request", request_of(workspace, {thread_id = thread_id, proposal = attempt_proposal("a9", thread_harness.attempt(thread_id, "t1"))}))), "INVALID_ARGUMENT")
            local created = value(call(requester, "request", request_of(workspace, {thread_id = thread_id, proposal = attempt_proposal("a1", thread_harness.attempt(thread_id, "t1"))})))
            local binding = assert(bounds.object(created.binding))
            test.eq(binding.attempt_id, thread_harness.attempt(thread_id, "t1"))
            test.eq(binding.record_id ~= nil, true)
            local approval_id = created.approval_id
            local records = thread_records(thread_id)
            test.eq(#records, 1)
            test.eq(records[1].kind, "approval.request")
            test.eq(records[1].attempt_id, thread_harness.attempt(thread_id, "t1"))
            test.eq((assert(bounds.object(records[1].body))).requester_id, REQUESTER)
            value(call(alice, "decide", {approval_id = approval_id, expected_revision = 1, decision = "approved", proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest, response = {text = "go"}}))
            records = thread_records(thread_id)
            test.eq(#records, 2)
            local body = assert(bounds.object(records[2].body))
            test.eq(body.state, "approved")
            test.eq(body.decider_id, ALICE)
            test.eq(body.expected_revision, 1)
            test.eq((assert(bounds.object(body.response))).text, "go")
            -- The transition record owes nobody anything, so the outcome is
            -- also addressed to the requester: the obligation it creates is
            -- what the delivery layer carries to the waiting agent.
            local notices = until_notices(thread_id, 1)
            test.eq(#notices, 1)
            test.eq(#thread_records(thread_id), 2)
            local notice = assert(bounds.object(notices[1].body))
            test.eq(notice.message_kind, "notification")
            test.eq(notice.sender_id, service.WORKER_NAME)
            test.eq((principals.strings(notice.recipient_ids))[1], REQUESTER)
            test.eq((assert(bounds.object(notice.content))).text, "Approval " .. approval_id .. " is approved.")
            local claimed = thread_harness.value(launcher:call("claim", {thread_id = thread_id, idempotency_key = key(), consumer_id = "inbox", limit = 4}))
            local pending = principals.objects(claimed.deliveries)
            test.eq(#pending, 1)
            test.eq(pending[1].message_id, notice.message_id)
            -- A refusal is announced on the same path: what leaves an agent
            -- waiting is the silence, not the answer.
            local refused = value(call(requester, "request", request_of(workspace, {thread_id = thread_id})))
            local refused_id = refused.approval_id
            value(call(alice, "decide", {approval_id = refused_id, expected_revision = 1, decision = "denied", proposal_digest = refused.proposal_digest, reviewed_digest = refused.reviewed_digest}))
            local both = until_notices(thread_id, 2)
            test.eq(#both, 2)
            local denial = assert(bounds.object(both[2].body))
            test.eq((assert(bounds.object(denial.content))).text, "Approval " .. refused_id .. " is denied.")
        end)
        test.it("asks only in an open thread the requester belongs to", function()
            local workspace = "ws-" .. key()
            test.eq(code(call(requester, "request", request_of(workspace, {thread_id = "thread-missing"}))), "NOT_FOUND")
            local foreign = thread_harness.thread(stranger, "Foreign")
            test.eq(code(call(requester, "request", request_of(workspace, {thread_id = foreign}))), "DENIED")
        end)
        test.it("runs the owner worker under its own actor", function()
            local pid = process.registry.lookup(service.WORKER_NAME)
            test.eq(pid ~= nil, true)
        end)
        test.it("keeps announcing after a commit larger than its change backlog", function()
            local workspace = "ws-burst-" .. key()
            local before = tostring(process.registry.lookup(service.WORKER_NAME))
            local first = value(call(requester, "request", request_of(workspace)))
            local db = assert(service.open())
            local tx = assert(db:begin())
            for index = 1, 200 do assert(tx:execute("UPDATE bee_approval_requests SET updated_at = ? WHERE approval_id = ?", {tostring(index), first.approval_id})) end
            assert(tx:execute("UPDATE bee_approval_requests SET updated_at = created_at WHERE approval_id = ?", {first.approval_id}))
            assert(tx:commit())
            db:release()
            local announced = assert(events.subscribe(service.ATTENTION, "approval.requested"))
            local second = value(call(requester, "request", request_of(workspace)))
            local deadline = time.after("20s")
            local found = false
            while not found do
                local selected = channel.select({announced:channel():case_receive(), deadline:case_receive()})
                assert(selected.channel ~= deadline, "the owner worker stopped announcing")
                found = assert(bounds.object(selected.value.data)).approval_id == second.approval_id
            end
            announced:close()
            test.eq(tostring(process.registry.lookup(service.WORKER_NAME)), before)
        end)
        test.it("names the next instant stored work falls due and no instant that already passed", function()
            local workspace = "ws-" .. key()
            local db = open_test_store()
            local created = executed(service.execute(db, REQUESTER, "request", request_of(workspace, {ttl_ms = 60000}), nil, requester))
            local rows = assert(db:query("SELECT expires_ms FROM bee_approval_requests WHERE approval_id = ?", {created.approval_id}))
            local expires = assert(bounds.integer(rows[1].expires_ms))
            test.eq(store.next_deadline(db, expires - 1, service.RETENTION_MS), expires)
            local after, deadline_error = store.next_deadline(db, expires, service.RETENTION_MS)
            test.eq(deadline_error, nil)
            test.eq(after ~= expires, true)
            local far, far_error = store.next_deadline(db, expires + service.RETENTION_MS * 1000, service.RETENTION_MS)
            test.eq(far_error, nil)
            test.eq(far, nil)
            db:release()
        end)
        test.it("names the delay to stored work on the store's own clock, whatever the real time", function()
            local instant = assert(registry.get("bee.tests.approvals:fixture_instant"))
            local original = instant.data
            local function pin(data: unknown)
                instant.data = data
                local changes = registry.snapshot():changes()
                changes:update(instant)
                assert(changes:apply())
            end
            pin({milliseconds = 1000})
            local ok, problem = pcall(function()
                local db = open_test_store()
                executed(service.execute(db, REQUESTER, "request", request_of("ws-" .. key(), {ttl_ms = 60000}), nil, requester))
                local delay = assert(service.next_deadline(db))
                db:release()
                test.eq(delay >= 1 and delay <= 60000, true)
            end)
            pin(original)
            if not ok then error(tostring(problem)) end
        end)
        test.it("keeps reconciliation and delivery failures diagnosable", function()
            local reconcile_error = worker.run_pass(function(): service.Reply
                return {ok = false, error = {code = "STORAGE", message = "authority store is corrupt"}, value = nil, replayed = false}
            end, function(): string?
                error("drain must not run after reconciliation fails")
            end)
            test.eq(reconcile_error, "STORAGE: authority store is corrupt")
            local batches = 0
            local batched_error = worker.run_pass(function(): service.Reply
                batches = batches + 1
                return {ok = true, error = nil, value = {more = batches < 3}, replayed = false}
            end, function(): string?
                return nil
            end)
            test.eq(batched_error, nil)
            test.eq(batches, 3)
            local drain_error = worker.run_pass(function(): service.Reply
                return {ok = true, error = nil, value = nil, replayed = false}
            end, function(): string?
                return "database busy"
            end)
            test.eq(drain_error, "database busy")
        end)
    end)
end
return test.run_cases(define_tests)

-- MIT. Approval service notifications.
local test = require("test")
local events = require("events")
local bounds = require("bounds")
local time = require("time")
local channel = require("channel")
local funcs = require("funcs")
local json = require("json")
local process = require("process")
local system = require("system")
local protocol = require("protocol")
local peer_route = require("peer_route")
local service = require("service")
local dispatch = require("dispatch")
local thread_harness = require("thread_harness")
local fixture = require("fixture").new()
type Object = {[string]: unknown}
local ALICE = fixture.ALICE
local POLICY = fixture.POLICY
local key = fixture.key
local caller = fixture.caller
local requester = fixture.requester
local alice = fixture.alice
local owner = fixture.owner
local call = fixture.call
local value = fixture.value
local open_test_store = fixture.open_test_store
local executed = fixture.executed
local install_policy = fixture.install_policy
local proposal = fixture.proposal
local request_of = fixture.request_of
local thread = fixture.thread
local approved_publication, report = fixture.approved_publication, fixture.report

-- A requesting session with one finished request, whose completion notice is
-- waiting for the session.
local function waiting_notice(db: any, workspace: string): (string, string)
    local journal = thread_harness.session_owner(workspace)
    local session = thread_harness.value(journal:call("session_create", {operation_key = key(), route = {delivery = "hook", provider = "claude", definition = "bee.harness.app:app"}})).session
    local approved = approved_publication(db, workspace, tostring(session), "Install Fixture Status 1.0.2?")
    report(db, approved.approval_id, "succeeded", {ok = true})
    return tostring(session), tostring(approved.approval_id)
end
local function notice_owed(db: any, approval_id: string): boolean
    return assert(db:query("SELECT notice_revision FROM bee_approval_requests WHERE approval_id = ?", {approval_id}))[1].notice_revision ~= nil
end

local function define_tests()
    test.describe("Approval owner notifications", function()
        fixture.setup("bee.tests.approvals:service_notifications_db")
        test.it("queues each terminal outcome in the requesting agent session without polling", function()
            install_policy()
            local workspace = string.rep("c", 32)
            local journal = thread_harness.session_owner(workspace)
            local opened = thread_harness.value(journal:call("session_create", {operation_key = key(), route = {delivery = "hook", provider = "claude", definition = "bee.harness.app:app"}}))
            local session = assert(bounds.id(opened.session))
            local stored = thread_harness.value(journal:call("session_describe", {session = session}))
            local thread = assert(bounds.id(stored.thread_ref))
            local agent = caller(session, {"bee.security.approvals:approval_request_policy", "bee.threads.security:observe"}, {workspace_id = workspace})
            local db = assert(service.open())
            local commits = thread_harness.committed(thread)
            local changes = commits.changes
            local replay_worker = caller(service.WORKER_NAME, {"bee.security.approvals:approval_owner_policy", "bee.security.approvals:delivery_workspace_identity_policy", "bee.security.approvals:approval_store_policy"})
            local ok, problem = pcall(function()
                local queued = 0
                for _, outcome in ipairs({"approved", "denied", "expired"}) do
                    local bound_thread: string? = nil
                    if outcome ~= "denied" then bound_thread = thread end
                    local created = value(call(agent, "request", {workspace_id = workspace, idempotency_key = key(), policy = POLICY,
                        request_kind = "permission", proposal = proposal(), prompt = {text = "Use Hub and Library?"}, thread_id = bound_thread, ttl_ms = 60000}))
                    test.eq(created.thread_id, bound_thread)
                    local id = assert(bounds.id(created.approval_id))
                    if outcome == "expired" then
                        assert(db:execute("UPDATE bee_approval_requests SET expires_ms = 0 WHERE approval_id = ?", {id}))
                        value(call(owner, "reconcile", {}))
                    else value(call(alice, "decide", {approval_id = id, expected_revision = 1, decision = outcome, proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest})) end
                    local deadline = time.after("10s")
                    local history: Object? = nil
                    while not history do
                        local page = thread_harness.value(journal:call("work_history", {session = session}))
                        for _, raw in ipairs(assert(bounds.array(page.items, 64))) do
                            local item = assert(bounds.object(raw))
                            if tostring(item.input):find(outcome, 1, true) then history = page end
                        end
                        if not history then
                            local selected = channel.select({changes:case_receive(), deadline:case_receive()})
                            test.eq(selected.channel, changes, "decision reached the thread but did not queue session input")
                        end
                    end
                    queued = queued + 1
                    test.eq(#assert(bounds.array(history.items, 64)), queued)
                    local _, reset_error = db:execute("UPDATE bee_approval_requests SET notice_revision = 2 WHERE approval_id = ?", {id})
                    test.is_nil(reset_error)
                    local replay, replay_error = replay_worker:call("bee.tests.approvals:notice_probe", {})
                    test.is_nil(replay_error)
                    local answer = assert(bounds.object(replay))
                    test.is_true(answer.ok == true, tostring(answer.error))
                    local again = thread_harness.value(journal:call("work_history", {session = session}))
                    test.eq(#assert(bounds.array(again.items, 64)), queued, "a repeated notice queued duplicate work")
                end
            end)
            commits:close(); db:release()
            assert(ok, tostring(problem))
        end)
        test.it("announces a request waiting for the person on the node attention events", function()
            local workspace = "ws-attention-" .. key()
            local subscription = assert(events.subscribe(service.ATTENTION, "approval.requested"))
            local created = value(call(requester, "request", request_of(workspace)))
            local announced: {[string]: unknown}? = nil
            while not announced do
                local selected = channel.select({subscription:channel():case_receive(), time.after("1s"):case_receive()})
                if selected.channel ~= subscription:channel() then break end
                local event = selected.value
                if event.path == workspace then announced = event end
            end
            subscription:close()
            local event = assert(announced)
            test.eq(event.kind, "approval.requested")
            local data = assert(bounds.object(event.data))
            test.eq(data.approval_id, created.approval_id)
            test.eq(data.count, 1)
            test.eq(data.title, assert(bounds.object(created.prompt)).text)
            local own = assert(bounds.object(data.request))
            test.eq(own.approval_id, created.approval_id)
            test.eq(own.requester_id, created.requester_id)
            test.eq(own.state, "pending")
            local sibling = value(call(requester, "request", request_of(workspace, {prompt = {text = "Review the remaining request"}})))
            local changed = assert(events.subscribe(service.ATTENTION, "approval.changed"))
            value(call(requester, "withdraw", {approval_id = created.approval_id, expected_revision = created.revision, proposal_digest = created.proposal_digest}))
            local update = channel.select({changed:channel():case_receive(), time.after("1s"):case_receive()})
            changed:close()
            test.eq(update.channel, changed:channel())
            local remaining = assert(bounds.object(update.value.data))
            test.eq(remaining.count, 1)
            test.eq(remaining.approval_id, sibling.approval_id)
            test.eq(remaining.title, "Review the remaining request")
            local settled = assert(bounds.object(remaining.request))
            test.eq(settled.approval_id, created.approval_id)
            test.eq(settled.state, "withdrawn")
        end)
        test.it("names the session an installation is requested for when it announces the request", function()
            local workspace = string.rep("e", 32)
            local journal = thread_harness.session_owner(workspace)
            local session = thread_harness.value(journal:call("session_create", {operation_key = key(), route = {delivery = "hook", provider = "claude", definition = "bee.harness.app:app"}})).session
            local db = open_test_store()
            local subscription = assert(events.subscribe(service.ATTENTION, "approval.requested"))
            local created = executed(service.execute(db, "bee.gov.activation", "request", request_of(workspace,
                {proposal = {kind = "operation", ref = "bee.hub:publish", revision = "1", payload = {}},
                    origin = {session_id = session},
                    prompt = {text = "Install Fixture Origin 1.0.0?"}}), 1000, nil))
            local announce_error = service.announce_changes(db)
            test.is_nil(announce_error)
            local announced: {[string]: unknown}? = nil
            while not announced do
                local selected = channel.select({subscription:channel():case_receive(), time.after("1s"):case_receive()})
                if selected.channel ~= subscription:channel() then break end
                local data = bounds.object(selected.value.data)
                local request = data and bounds.object(data.request)
                if selected.value.path == workspace and request and request.approval_id == created.approval_id then announced = request end
            end
            subscription:close()
            db:release()
            local request = assert(announced)
            test.eq(request.requester_id, "bee.gov.activation")
            test.eq(request.requesting_session, session)
        end)
        test.it("tells the asking session an application is installed, once", function()
            local workspace = string.rep("d", 32)
            local journal = thread_harness.session_owner(workspace)
            local session = thread_harness.value(journal:call("session_create", {operation_key = key(), route = {delivery = "hook", provider = "claude", definition = "bee.harness.app:app"}})).session
            local db = open_test_store()
            local created = approved_publication(db, workspace, tostring(session), "Install Fixture Status 1.0.1?")
            report(db, created.approval_id, "succeeded", {ok = true, outcome = "applied"})
            test.is_nil(dispatch.notify_sessions(db))
            local page = thread_harness.value(journal:call("work_history", {session = session}))
            test.contains(tostring(assert(bounds.object(assert(bounds.array(page.items, 64))[1])).input), "Installed Fixture Status 1.0.1")
            test.is_nil(dispatch.notify_sessions(db))
            local replay = thread_harness.value(journal:call("work_history", {session = session}))
            test.eq(#assert(bounds.array(replay.items, 64)), 1)
            test.is_false(notice_owed(db, tostring(created.approval_id)))
            db:release()
        end)
        test.it("tells the requesting session one notice for an approved request whose effect completes", function()
            local workspace = string.rep("e", 32)
            local journal = thread_harness.session_owner(workspace)
            local session = thread_harness.value(journal:call("session_create", {operation_key = key(), route = {delivery = "hook", provider = "claude", definition = "bee.harness.app:app"}})).session
            local db = open_test_store()
            local created = approved_publication(db, workspace, tostring(session), "Publish Fixture Status 1.0.1?")
            test.is_nil(dispatch.notify_sessions(db))
            report(db, created.approval_id, "succeeded", {ok = true})
            test.is_nil(dispatch.notify_sessions(db))
            local items = assert(bounds.array(thread_harness.value(journal:call("work_history", {session = session})).items, 64))
            test.eq(#items, 1)
            local input = tostring(assert(bounds.object(items[1])).input)
            test.contains(input, "was approved and completed: Publish Fixture Status 1.0.1?")
            test.is_nil((input:find("was succeeded", 1, true)))
            test.is_false(notice_owed(db, tostring(created.approval_id)))
            db:release()
        end)
        test.it("records on a grant the application principal a person acts through", function()
            install_policy()
            local workspace = string.rep("f", 32)
            local person = caller("bee.application:" .. workspace .. ":inbox-" .. key(), {"bee.security.approvals:approval_decide_policy"},
                {workspace_id = workspace, definition_id = "bee.approvals.inbox.app:app"})
            local asker = caller("bee.test.history-" .. key(), {"bee.security.approvals:approval_request_policy"})
            local created = value(call(asker, "request", {workspace_id = workspace, idempotency_key = key(), policy = POLICY,
                request_kind = "permission", proposal = proposal(), prompt = {text = "Keep history?"}}))
            value(call(person, "decide", {approval_id = created.approval_id, expected_revision = 1, decision = "approved",
                proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest}))
            local grant = assert(bounds.object(value(call(person, "grant", {operation = "read", grant_id = tostring(created.approval_id) .. ":grant"})).grant))
            value(call(person, "grant", {operation = "revoke", grant_id = grant.grant_id, expected_revision = grant.revision}))
            local ended = assert(bounds.object(value(call(person, "grant", {operation = "read", grant_id = grant.grant_id})).grant))
            test.eq(ended.granted_definition, "bee.approvals.inbox.app:app")
            test.eq(ended.revoked_definition, "bee.approvals.inbox.app:app")
        end)
        test.it("relays the outcome to the origin session only for a requester permitted to act for it", function()
            install_policy()
            local workspace = string.rep("e", 32)
            local relayer = caller("bee.test.relayer-" .. key(), {"bee.security.approvals:approval_request_policy", "bee.security.approvals:session_relay_policy"})
            local plain = caller("bee.test.plain-" .. key(), {"bee.security.approvals:approval_request_policy"})
            local function ask(executor: funcs.Executor): Object
                return value(call(executor, "request", {workspace_id = workspace, idempotency_key = key(), policy = POLICY,
                    request_kind = "permission", proposal = proposal(), origin = {session_id = "bs:relayed-agent"}, prompt = {text = "Relay?"}}))
            end
            test.eq(ask(relayer).requesting_session, "bs:relayed-agent")
            test.is_nil(ask(plain).requesting_session)
        end)
        test.it("words each terminal outcome as what happened to the request", function()
            test.contains(dispatch.message({approval_id = "a", state = "decided", decision = "denied"}, {text = "Use Hub?"}), "Your request a was denied: Use Hub?")
            test.contains(dispatch.message({approval_id = "a", state = "expired"}, {text = "Use Hub?"}), "Your request a expired: Use Hub?")
            test.contains(dispatch.message({approval_id = "a", state = "failed", result = {ok = false}}, {text = "Use Hub?"}), "Your request a was approved but failed: Use Hub?")
            test.contains(dispatch.message({approval_id = "a", state = "canceled", result = {ok = false}}, {text = "Use Hub?"}), "Your request a was approved but canceled: Use Hub?")
        end)
        test.it("tells the requesting agent the installation outcome and preserves its reason", function()
            test.contains(dispatch.message({approval_id = "install", state = "succeeded", result = {outcome = "applied"}},
                {text = "Install Fixture Status 1.0.1? It adds: Read workspace files under testdata."}), "Installed Fixture Status 1.0.1")
            test.contains(dispatch.message({approval_id = "install", state = "failed", result = {outcome = "failed", error = "app.fixtures:status:5:19: syntax error"}},
                {text = "Install Fixture Status 1.0.0?"}), "Installation failed: app.fixtures:status:5:19: syntax error")
        end)
        test.it("tells the asking session why approved work failed, once", function()
            local db = open_test_store()
            local created = approved_publication(db, "ws-result-" .. key(), "bs:requesting-agent", "Publish?")
            report(db, created.approval_id, "failed", {ok = false, error = "app.fixtures:status:5:19: syntax error"})
            local heard: {string} = {}
            local function hear(session: string, _: string, _notice_key: string, message: string): (unknown, unknown)
                if session == "bs:requesting-agent" then heard[#heard + 1] = message end
                return {ok = true}, nil
            end
            test.is_nil(dispatch.notify_sessions(db, hear))
            test.is_nil(dispatch.notify_sessions(db, hear))
            test.eq(#heard, 1)
            test.contains(heard[1], "app.fixtures:status:5:19")
            db:release()
        end)
        test.it("settles a notice a session refuses and never sends it again", function()
            local db = open_test_store()
            for _, code in ipairs({"CONFLICT", "NOT_FOUND", "STALE", "DENIED", "INVALID", "INVALID_ARGUMENT"}) do
                local _, approval_id = waiting_notice(db, string.rep("f", 32))
                local sent = 0
                local function refuse(): (unknown, unknown)
                    sent = sent + 1
                    return {ok = false, error = {code = code, message = "the session does not take it"}}, nil
                end
                test.is_nil(dispatch.notify_sessions(db, refuse))
                test.is_false(notice_owed(db, approval_id))
                local after = sent
                test.is_nil(dispatch.notify_sessions(db, refuse))
                test.eq(sent, after)
            end
            db:release()
        end)
        test.it("tells the sessions behind more unreachable ones than a page holds", function()
            local db = open_test_store()
            local workspace = "behind-" .. key()
            local reached = "bs:reachable-" .. key()
            for _ = 1, 3 do
                for _, actor in ipairs({"bs:gone-a", "bs:gone-b"}) do
                    for _ = 1, 12 do
                        local created = executed(service.execute(db, actor .. workspace, "request", request_of(workspace), 1000, nil))
                        executed(service.execute(db, actor .. workspace, "withdraw", {approval_id = created.approval_id, expected_revision = 1, proposal_digest = created.proposal_digest}, 1001, nil))
                    end
                end
            end
            local last = executed(service.execute(db, reached, "request", request_of(workspace), 1000, nil))
            executed(service.execute(db, reached, "withdraw", {approval_id = last.approval_id, expected_revision = 1, proposal_digest = last.proposal_digest}, 1001, nil))
            local problem = dispatch.notify_sessions(db, function(session: string): (unknown, unknown)
                if session == reached then return {ok = true}, nil end
                return nil, "unreachable"
            end)
            test.eq(problem, "unreachable")
            test.is_false(notice_owed(db, tostring(last.approval_id)))
            assert(db:execute("UPDATE bee_approval_requests SET notice_revision = NULL WHERE workspace_id = ?", {workspace}))
            db:release()
        end)
        test.it("announces what changed while nobody listened, once", function()
            local db = open_test_store()
            local workspace = "ws-downtime-" .. key()
            test.is_nil(service.announce_changes(db))
            local created = executed(service.execute(db, "bee.test.offline", "request", request_of(workspace), 1000, nil))
            executed(service.execute(db, "bee.test.offline", "withdraw", {approval_id = created.approval_id, expected_revision = 1, proposal_digest = created.proposal_digest}, 1001, nil))
            local subscription = assert(events.subscribe(service.ATTENTION))
            test.is_nil(service.announce_changes(db))
            test.is_nil(service.announce_changes(db))
            local told = 0
            while true do
                local selected = channel.select({subscription:channel():case_receive(), time.after("300ms"):case_receive()})
                if selected.channel ~= subscription:channel() then break end
                if selected.value.path == workspace then told = told + 1 end
            end
            subscription:close(); db:release()
            test.eq(told, 1)
        end)
        test.it("leaves a notice for a later pass when the session cannot be reached", function()
            local db = open_test_store()
            local _, approval_id = waiting_notice(db, string.rep("f", 32))
            local function unreachable(): (unknown, unknown)
                return {ok = false, error = {code = "UNAVAILABLE", message = "the threads service is not answering"}}, nil
            end
            test.eq(dispatch.notify_sessions(db, unreachable), "the threads service is not answering")
            test.is_true(notice_owed(db, approval_id))
            assert(dispatch.notify_sessions(db, function(): (unknown, unknown) return {ok = true}, nil end) == nil)
            db:release()
        end)
        test.it("delivers a well-formed notice to an existing session without refusal", function()
            local db = open_test_store()
            local workspace = string.rep("f", 32)
            local session, approval_id = waiting_notice(db, workspace)
            local codes: {string} = {}
            local function through(target: string, space: string, notice_key: string, message: string): (unknown, unknown)
                local reply, problem = dispatch.send_notice(target, space, notice_key, message)
                local fault = bounds.object(reply) and bounds.object(assert(bounds.object(reply)).error)
                if fault then codes[#codes + 1] = tostring(fault.code) end
                return reply, problem
            end
            test.is_nil(dispatch.notify_sessions(db, through))
            test.eq(#codes, 0)
            test.is_false(notice_owed(db, approval_id))
            local items = assert(bounds.array(thread_harness.value(thread_harness.session_owner(workspace):call("work_history", {session = session})).items, 64))
            test.eq(#items, 1)
            db:release()
        end)
        test.it("tells a watching peer inbox of each change in the workspace it watches, and no caller on this node", function()
            install_policy()
            local node = assert(system.node.id())
            local workspace = "ws-watch-" .. key()
            local refused = assert(protocol.call(node, "approvals.watch", {workspace_id = workspace}, "5s"))
            test.is_false(refused.ok)
            test.contains(tostring(refused.error), "peer nodes only")
            local announced = assert(events.subscribe(service.ATTENTION))
            local changes = assert(process.listen(peer_route.CHANGED, {message = true}))
            local watchers = peer_route.watchers(node)
            local pid = tostring(process.pid())
            local watched = watchers.watch({op = "watch", args = {workspace_id = workspace}, caller = pid,
                reply_topic = "bee.tests.approvals.watch", expires = 0, peer = node})
            test.is_true(watched.ok, tostring(watched.error))
            value(call(requester, "request", request_of(workspace, {})))
            local deadline = time.after("10s")
            local seen = false
            while not seen do
                local event = channel.select({announced:channel():case_receive(), deadline:case_receive()})
                assert(event.channel ~= deadline, "the owner announced no change of the watched workspace")
                seen = event.value.path == workspace
            end
            announced:close()
            watchers.changed(workspace)
            local selected = channel.select({changes:case_receive(), time.after("10s"):case_receive()})
            process.unlisten(changes)
            watchers.forget(pid)
            test.eq(selected.channel, changes, "the owner tells its watcher of the change")
            test.eq(assert(bounds.object(selected.value:payload():data())).workspace_id, workspace)
        end)
        test.it("announces a failed installation receipt through the shell attention path", function()
            local workspace = "ws-failed-attention-" .. key()
            local db = assert(service.open())
            local subscription = assert(events.subscribe(service.ATTENTION, "approval.failed"))
            local created = value(call(requester, "request", request_of(workspace,
                {proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = "1", payload = {}}})))
            value(call(alice, "decide", {approval_id = created.approval_id, expected_revision = 1, proposal_digest = created.proposal_digest,
                reviewed_digest = created.reviewed_digest, decision = "denied"}))
            report(db, created.approval_id, "failed", {ok = false, error = "app.fixtures:status:5:19: syntax error"})
            db:release()
            local selected = channel.select({subscription:channel():case_receive(), time.after("10s"):case_receive()})
            subscription:close()
            test.eq(selected.channel, subscription:channel())
            local body = assert(bounds.object(selected.value.data))
            test.eq(body.approval_id, created.approval_id)
            test.eq(body.count, 0)
            test.eq(body.failed, true)
            test.contains(tostring(body.title), "app.fixtures:status:5:19")
        end)
    end)
end
return test.run_cases(define_tests)

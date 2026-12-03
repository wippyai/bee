-- MIT. Launch work remains in the thread journal and settles per WorkRef.
local test = require("test")
local events = require("events")
local harness = require("harness")
local bounds = require("bounds")
local owner_store = require("owner")
local WORKSPACE = string.rep("a", 32)
-- A workspace no other suite writes, for assertions over workspace-wide scans.
local function own_workspace(): string
    return (harness.key():gsub("-", ""))
end

local function result(state: string, value: unknown?): {[string]: unknown}
    local settled: {[string]: unknown} = {state = state}
    if state == "succeeded" then
        settled.schema = "bee:Text@1"
        settled.value = value or {text = "done"}
    else
        settled.error = {code = "FAILED", message = "work failed"}
    end
    return settled
end

local function define_tests()
    test.describe("Threads canonical session work store", function()
        test.it("refuses a hook-delivered session that names no driver as its provider", function()
            local sessions = harness.session_owner(WORKSPACE)
            test.eq(harness.code(sessions:call("session_create", {operation_key = harness.key(), route = {delivery = "hook"}})), "INVALID_ARGUMENT")
            test.not_nil(harness.value(sessions:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}})).session)
        end)
        test.it("retains maximum first input through queue history, feed and executor delivery", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local input = string.rep("x", 16384)
            local sent = harness.value(sessions:call("work_send", {session = opened.session, input = input, operation_key = harness.key()}))
            local history = harness.value(sessions:call("work_history", {session = opened.session}))
            test.eq(harness.objects(history.items, 64)[1].input, input)
            local page = harness.value(sessions:call("feed_read", {session = opened.session, after_sequence = 0, limit = 10}))
            local queued = harness.objects(page.events, 64)[2]
            test.eq(queued.kind, "work.queued")
            test.eq(assert(bounds.object(queued.data)).input, input)
            local turn = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local pulled = harness.value(sessions:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
            test.eq(pulled.work, sent.work)
            test.eq(pulled.input, input)
        end)
        test.it("paginates each session feed independently on a shared thread", function()
            local sessions = harness.session_owner(WORKSPACE)
            local owner = harness.principal("sessions-owner", harness.ALL, WORKSPACE)
            local thread = harness.thread(owner, "shared feed")
            local a = harness.value(sessions:call("session_create", {thread_id = thread, operation_key = harness.key()})).session
            local b = harness.value(sessions:call("session_create", {thread_id = thread, operation_key = harness.key()})).session
            for _, session in ipairs({a, b, a, b}) do
                harness.value(sessions:call("work_send", {session = session, input = tostring(session), operation_key = harness.key()}))
            end
            for _, session in ipairs({a, b}) do
                local cursor, count = 0, 0
                repeat
                    local page = harness.value(sessions:call("feed_read", {session = session, after_sequence = cursor, limit = 1}))
                    for _, event in ipairs(harness.objects(page.events, 128)) do
                        test.eq(event.session_ref, session)
                        if event.kind == "work.queued" then count = count + 1 end
                    end
                    local next_cursor = assert(bounds.count(page.cursor))
                    if page.has_more then test.is_true(next_cursor > cursor) end
                    cursor = next_cursor
                until not page.has_more
                test.eq(count, 2)
            end
        end)
        test.it("reports executing sessions across workspaces only to an admitted summary reader", function()
            local reader = harness.principal("summary-reader", {"bee.tests.threads:summary_policy"})
            local sessions = harness.session_owner(WORKSPACE)
            test.eq(harness.code(sessions:call("node_summary", {})), "DENIED")
            test.eq(harness.code(reader:call("node_summary", {workspace_id = WORKSPACE})), "INVALID_ARGUMENT")
            local before = harness.value(reader:call("node_summary", {}))
            local baseline = before.running_sessions
            if type(baseline) ~= "number" then error("invalid running session count") end
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            harness.value(sessions:call("work_send", {session = opened.session, input = "private fixture input", operation_key = harness.key()}))
            local reserved = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            test.eq(harness.value(reader:call("node_summary", {})).running_sessions, before.running_sessions)
            local pulled = harness.value(sessions:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
            harness.value(sessions:call("turn_accept", {turn = reserved.turn, claim = reserved.claim,
                input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            local running = harness.value(reader:call("node_summary", {}))
            test.eq(running.running_sessions, baseline + 1)
            test.eq(running.items, nil)
            test.eq(running.input, nil)
            harness.value(sessions:call("work_settle", {turn = reserved.turn, claim = reserved.claim,
                result = result("succeeded"), operation_key = harness.key()}))
            test.eq(harness.value(reader:call("node_summary", {})).running_sessions, before.running_sessions)
        end)
        test.it("attaches an admitted participant to its workspace thread while refusing outsiders", function()
            local owner = harness.principal("thread-owner", harness.ALL, WORKSPACE)
            local thread = harness.thread(owner, "host-shared interactive thread")
            local participant = harness.principal("admitted-app", {"bee.threads.security:sessions_owner"}, WORKSPACE)
            harness.value(owner:call("join", {thread_id = thread, member_id = participant.id, role = "participant",
                expected_revision = 1, idempotency_key = harness.key()}))
            local opened = harness.value(participant:call("session_create", {thread_id = thread, operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            test.eq(harness.value(participant:call("session_describe", {session = opened.session})).thread_ref, thread)
            local observer = harness.principal("observer-app", {"bee.threads.security:sessions_owner"}, WORKSPACE)
            harness.value(owner:call("join", {thread_id = thread, member_id = observer.id, role = "observer",
                expected_revision = 2, idempotency_key = harness.key()}))
            test.eq(harness.code(observer:call("session_create", {thread_id = thread, operation_key = harness.key()})), "DENIED")
            local stranger = harness.principal("outsider", {"bee.threads.security:sessions_owner"}, WORKSPACE)
            test.eq(harness.code(stranger:call("session_create", {thread_id = thread, operation_key = harness.key()})), "DENIED")
        end)
        test.it("names sessions from the first work without changing the profile name", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key(), title = "Claude Code", route = {delivery = "hook", provider = "claude"}}))
            harness.value(sessions:call("work_send", {session = opened.session, input = "Fix the API\nKeep tests passing", operation_key = harness.key()}))
            local described = harness.value(sessions:call("session_describe", {session = opened.session}))
            test.eq(described.title, "Claude Code · Fix the API")
        end)
        test.it("attaches windows to one durable session and excludes hook work from the pull executor", function()
            local workspace = own_workspace()
            local sessions = harness.session_owner(workspace)
            local thread_owner = harness.principal("sessions-owner", harness.ALL, workspace)
            local thread = harness.thread(thread_owner, "interactive")
            local open_key = harness.key()
            local request = {thread_id = thread, route = {delivery = "hook", provider = "fixture"}, operation_key = open_key}
            local opened = harness.value(sessions:call("session_create", request))
            test.eq(harness.value(sessions:call("session_describe", {session = opened.session})).thread_ref, thread)
            local attach_key = harness.key()
            local attach = {session = opened.session, attempt_id = "window-one", operation_key = attach_key}
            harness.value(sessions:call("session_attach", attach))
            test.is_true(sessions:call("session_attach", attach).replayed)
            harness.value(sessions:call("session_attach", {session = opened.session, attempt_id = "window-two", operation_key = harness.key()}))
            test.eq(harness.value(sessions:call("session_create", request)).session, opened.session)
            local snapshot = harness.value(sessions:call("session_describe", {session = opened.session}))
            test.eq(snapshot.route.native_attempt_id, "window-two")
            local stranger = harness.principal("stranger", {"bee.threads.security:sessions_owner"}, workspace)
            test.eq(harness.code(stranger:call("session_attach", {session = opened.session, attempt_id = "forged", operation_key = harness.key()})), "DENIED")
            test.is_true(harness.value(sessions:call("work_scan", {include_hooks = true})).interactive_active)
            test.eq(harness.code(sessions:call("work_scan", {include_hooks = "invalid"})), "INVALID_ARGUMENT")
            local sent = harness.value(sessions:call("work_send", {session = opened.session, input = "peer message", operation_key = harness.key()}))
            local headless = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local eligible = harness.value(sessions:call("work_send", {session = headless.session, input = "headless work", operation_key = harness.key()}))
            local found_headless = false
            for _, row in ipairs(harness.value(sessions:call("work_scan", {})).items) do
                test.ok(row.work ~= sent.work, "hook work must not enter the pull executor")
                if row.work == eligible.work then found_headless = true end
            end
            test.is_true(found_headless)
            local turn = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            test.eq(turn.work, sent.work)
            local pulled = harness.value(sessions:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
            test.eq(pulled.sender.id, sessions.id)
            harness.value(sessions:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest, checkpoint = {attempt_id = "window-two"}, operation_key = harness.key()}))
            test.eq(harness.value(sessions:call("session_describe", {session = opened.session})).active_turn.work, sent.work)
            harness.value(sessions:call("work_settle", {turn = turn.turn, claim = turn.claim, result = result("succeeded"), operation_key = harness.key()}))
        end)
        test.it("preserves a reserved message for the replacement when the exited window's prompt arrives late", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "fixture"}}))
            harness.value(sessions:call("session_attach", {session = opened.session, attempt_id = "old-window", operation_key = harness.key()}))
            local sent = harness.value(sessions:call("work_send", {session = opened.session, input = "waiting", operation_key = harness.key()}))
            local turn = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            harness.value(sessions:call("session_transition", {session = opened.session, state = "suspended", exited_attempt = "old-window", operation_key = harness.key()}))
            local prompt = {turn = turn.turn, claim = turn.claim, input_digest = turn.input_digest,
                checkpoint = {attempt_id = "old-window", hook_event = "old-prompt"}, operation_key = harness.key()}
            test.eq(harness.code(sessions:call("turn_accept", prompt)), "STALE")
            harness.value(sessions:call("session_attach", {session = opened.session, attempt_id = "replacement", operation_key = harness.key()}))
            test.eq(harness.code(sessions:call("turn_accept", prompt)), "STALE")
            prompt.checkpoint = {attempt_id = "replacement", hook_event = "new-prompt"}
            harness.value(sessions:call("turn_accept", prompt))
            test.eq(harness.value(sessions:call("work_describe", {work = sent.work})).phase, "accepted")
        end)
        test.it("pages immutable history and associates the last result with its session thread", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key(), route = {provider = "fixture"}}))
            local first = harness.value(sessions:call("work_send", {session = opened.session, input = "one", operation_key = harness.key()}))
            harness.value(sessions:call("work_send", {session = opened.session, input = "two", operation_key = harness.key()}))
            local page = harness.value(sessions:call("work_history", {session = opened.session, limit = 1}))
            test.eq(page.items[1].work, first.work)
            test.eq(page.items[1].input, "one")
            test.not_nil(page.next)
            local next_page = harness.value(sessions:call("work_history", {session = opened.session, limit = 1, cursor = page.next}))
            test.eq(next_page.items[1].input, "two")
            test.is_nil(next_page.next)
            local turn = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local pulled = harness.value(sessions:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
            harness.value(sessions:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            harness.value(sessions:call("work_settle", {turn = turn.turn, claim = turn.claim, result = result("succeeded", {text = "answer"}), operation_key = harness.key()}))
            local snapshot = harness.value(sessions:call("session_describe", {session = opened.session}))
            test.eq(snapshot.thread_ref, snapshot.route.thread_id)
            test.eq(snapshot.workspace, WORKSPACE)
            test.eq(snapshot.last_result.work, first.work)
            test.eq(snapshot.last_result.summary, "answer")
        end)
        test.it("lets the node scheduler reserve and settle workspace-homed work without a home identity", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local sent = harness.value(sessions:call("work_send", {session = opened.session, input = "node turn", operation_key = harness.key()}))
            local node = harness.session_owner()
            local turn = harness.value(node:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            test.eq(turn.work, sent.work)
            local pulled = harness.value(node:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
            harness.value(node:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            harness.value(node:call("work_uncertain", {turn = turn.turn, claim = turn.claim,
                evidence = {summary = "node uncertainty", artifacts = {}}, operation_key = harness.key()}))
            harness.value(node:call("work_settle", {turn = turn.turn, claim = turn.claim, result = result("succeeded"), operation_key = harness.key()}))
            test.eq(harness.value(sessions:call("work_describe", {work = sent.work})).phase, "settled")
        end)
        test.it("lets the node scheduler describe and close a workspace session once its work settles", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local node = harness.session_owner()
            local described = harness.value(node:call("session_describe", {session = opened.session}))
            test.eq(described.session, opened.session)
            harness.value(node:call("session_transition", {session = opened.session, state = "closing", operation_key = harness.key()}))
            harness.value(node:call("session_transition", {session = opened.session, state = "closed", operation_key = harness.key()}))
            test.eq(harness.value(sessions:call("session_describe", {session = opened.session})).state, "closed")
        end)
        test.it("keeps cross-workspace visibility separate from mutation authority", function()
            local other_workspace = "cccccccccccccccccccccccccccccccc"
            local other = harness.session_owner(other_workspace)
            local opened = harness.value(other:call("session_create", {operation_key = harness.key(), title = "peer"}))
            local local_owner = harness.session_owner(WORKSPACE)
            test.eq(harness.code(local_owner:call("session_describe", {session = opened.session})), "NOT_FOUND")
            local reader = harness.principal("reader", {"bee.threads.security:sessions_owner", "bee.threads.security:workspace_list"}, WORKSPACE)
            test.eq(harness.value(reader:call("session_describe", {session = opened.session})).workspace, other_workspace)
            test.eq(harness.code(reader:call("work_send", {session = opened.session, input = "hello", operation_key = harness.key()})), "DENIED")
            local sender = harness.principal("sender", {"bee.threads.security:sessions_owner", "bee.tests.threads:sessions_other_workspace_policy"}, WORKSPACE)
            local sent = harness.value(sender:call("work_send", {session = opened.session, input = "hello", operation_key = harness.key()}))
            test.is_true(sent.work:find(":" .. other_workspace .. ":", 1, true) ~= nil)
            test.eq(harness.value(other:call("work_describe", {work = sent.work})).sender.id, "sender")
            local page = harness.value(reader:call("session_scan", {workspace = other_workspace}))
            local found = false
            for _, ref in ipairs(page.items) do if ref == opened.session then found = true end end
            test.is_true(found)
        end)
        test.it("creates sessions and immutable queued work with keyed replay and journal events", function()
            local sessions = harness.session_owner(WORKSPACE)
            local open_key = harness.key()
            local open_request = {operation_key = open_key, title = "review", route = {
                definition = "bee.test:definition", profile_id = "batch"}}
            local opened_reply = sessions:call("session_create", open_request)
            local opened = harness.value(opened_reply)
            local session_ref = opened.session
            test.is_true(string.sub(session_ref, 1, 3) == "bs:")
            local open_replay = sessions:call("session_create", open_request)
            test.is_true(open_replay.replayed)
            test.eq(open_replay.value.session, session_ref)
            test.eq(harness.code(sessions:call("session_create", {operation_key = open_key, title = "different"})), "CONFLICT")
            local described = harness.value(sessions:call("session_describe", {session = session_ref}))
            test.eq(described.state, "active")
            test.eq(described.revision, 1)
            test.eq(described.route.session_ref, session_ref)
            test.eq(described.route.action_id, session_ref)
            test.eq(described.route.workspace_id, WORKSPACE)
            test.eq(described.route.owner_id, "sessions-owner")
            test.is_true(type(described.route.thread_id) == "string" and described.route.thread_id ~= "")

            local key = harness.key()
            local request = {session = session_ref, operation_key = key, input = {text = "inspect"}, output_schema = "bee:Text@1"}
            local receipt = harness.value(sessions:call("work_send", request))
            test.is_true(string.sub(receipt.work, 1, 3) == "bw:")
            test.eq(receipt.state, "queued")
            local replay = sessions:call("work_send", request)
            test.is_true(replay.ok)
            test.is_true(replay.replayed)
            test.eq(replay.value.work, receipt.work)

            local changed = {session = session_ref, operation_key = key, input = {text = "replace"}, output_schema = "bee:Text@1"}
            test.eq(harness.code(sessions:call("work_send", changed)), "CONFLICT")
            local work = harness.value(sessions:call("work_describe", {work = receipt.work}))
            test.eq(work.phase, "queued")
            test.is_nil(work.result)
            local found = harness.value(sessions:call("operation_lookup", {operation_key = key}))
            test.eq(found.operation_key, key)
            test.eq(found.receipt.work, receipt.work)
            local described = harness.value(sessions:call("operation_describe", {operation = receipt.operation}))
            test.eq(described.operation_key, key)
            test.eq(described.receipt.work, receipt.work)

            local page = harness.value(sessions:call("feed_read", {session = session_ref, after_sequence = 0, limit = 16}))
            test.eq(#page.events, 2)
            test.eq(page.events[1].kind, "session.created")
            test.eq(page.events[2].kind, "work.queued")
            test.eq(page.events[2].schema, "bee.sessions.event@1")
            test.eq(page.events[2].owner, "threads")
            local db = harness.open()
            local thread = harness.query(db, "SELECT thread_id FROM bee_sessions WHERE session_ref = ?", {session_ref})
            local count = harness.query(db, "SELECT COUNT(*) AS count FROM bee_thread_records WHERE thread_id = ?", {thread[1].thread_id})
            db:release()
            test.eq(count[1].count, 2)
        end)

        test.it("reserves work independently across sessions", function()
            local sessions = harness.session_owner(WORKSPACE)
            local producer = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local consumer = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            harness.value(sessions:call("work_send", {session = producer.session, operation_key = harness.key(), input = {text = "first"}}))
            local second = harness.value(sessions:call("work_send", {session = consumer.session, operation_key = harness.key(), input = {text = "second"}}))
            local reservation = harness.value(sessions:call("turn_reserve", {session = consumer.session, operation_key = harness.key()}))
            test.eq(reservation.work, second.work)
            test.eq(reservation.state, "reserved")
        end)

        test.it("scans durable sessions with a stable reference cursor", function()
            local sessions = harness.session_owner(string.rep("b", 32))
            harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local first = harness.value(sessions:call("session_scan", {limit = 1}))
            test.eq(#first.items, 1)
            test.not_nil(first.next)
            local second = harness.value(sessions:call("session_scan", {cursor = first.next, limit = 1}))
            test.eq(#second.items, 1)
            test.is_nil(second.next)
            test.neq(first.items[1], second.items[1])
            local repeat_first = harness.value(sessions:call("session_scan", {limit = 1}))
            test.eq(first.items[1], repeat_first.items[1])
        end)

        test.it("keeps work independent when another session's work fails", function()
            local sessions = harness.session_owner(WORKSPACE)
            local producer = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local consumer = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local first = harness.value(sessions:call("work_send", {session = producer.session, operation_key = harness.key(), input = {text = "fails"}}))
            local second = harness.value(sessions:call("work_send", {session = consumer.session, operation_key = harness.key(), input = {text = "independent"}}))

            local reservation = harness.value(sessions:call("turn_reserve", {session = producer.session, operation_key = harness.key()}))
            local envelope = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            harness.value(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = envelope.input_digest, checkpoint = {}, operation_key = harness.key()}))
            harness.value(sessions:call("work_settle", {turn = reservation.turn, claim = reservation.claim,
                result = result("failed"), operation_key = harness.key()}))

            local independent = harness.value(sessions:call("turn_reserve", {session = consumer.session, operation_key = harness.key()}))
            test.eq(independent.work, second.work)
            test.eq(independent.state, "reserved")
            test.eq(harness.value(sessions:call("work_describe", {work = second.work})).phase, "reserved")
        end)

        test.it("seals lifecycle changes only when queued work is settled", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local work = harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = {text = "finish before close"}}))
            test.eq(harness.code(sessions:call("session_transition", {session = opened.session, state = "closed", operation_key = harness.key()})), "BLOCKED")
            harness.value(sessions:call("session_transition", {session = opened.session, state = "suspended", operation_key = harness.key()}))
            test.eq(harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()})).state, "suspended")
            test.eq(harness.code(sessions:call("session_transition", {session = opened.session, state = "active", expected_revision = 1, operation_key = harness.key()})), "CONFLICT")
            harness.value(sessions:call("session_transition", {session = opened.session, state = "active", expected_revision = 2, operation_key = harness.key()}))
            local reservation = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            test.eq(reservation.work, work.work)
            local envelope = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            harness.value(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = envelope.input_digest, checkpoint = {}, operation_key = harness.key()}))
            harness.value(sessions:call("work_settle", {turn = reservation.turn, claim = reservation.claim,
                result = result("succeeded"), operation_key = harness.key()}))
            harness.value(sessions:call("session_transition", {session = opened.session, state = "closing", expected_revision = 3, operation_key = harness.key()}))
            harness.value(sessions:call("session_transition", {session = opened.session, state = "closed", expected_revision = 4, operation_key = harness.key()}))
            test.eq(harness.value(sessions:call("session_describe", {session = opened.session})).state, "closed")
        end)

        test.it("serializes concurrent FIFO reservations and fences old claims after owner restart", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local first = harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = {text = "first"}}))
            harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = {text = "second"}}))
            local left_request = {session = opened.session, operation_key = harness.key()}
            local right_request = {session = opened.session, operation_key = harness.key()}
            local left = sessions:start("turn_reserve", left_request)
            local right = sessions:start("turn_reserve", right_request)
            local a, b = harness.await(left), harness.await(right)
            test.is_true(a.ok and b.ok)
            local reserved_a = a.value.turn ~= nil
            local reserved_b = b.value.turn ~= nil
            test.is_true(reserved_a ~= reserved_b)
            local claim = reserved_a and a.value or b.value
            test.eq(claim.work, first.work)
            local winning_request = reserved_a and left_request or right_request
            local replay = sessions:call("turn_reserve", winning_request)
            test.is_true(replay.ok)
            test.is_true(replay.replayed)
            test.eq(replay.value.turn, claim.turn)

            local reader = harness.principal("summary-restart-reader", {"bee.tests.threads:summary_policy"})
            local pulled = harness.value(sessions:call("turn_pull", {turn = claim.turn, claim = claim.claim}))
            harness.value(sessions:call("turn_accept", {turn = claim.turn, claim = claim.claim,
                input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            local active = harness.value(reader:call("node_summary", {})).running_sessions
            if type(active) ~= "number" then error("invalid running count") end
            test.is_true(active >= 1)
            local before = harness.open()
            local _, restart_error = owner_store.establish(before)
            before:release()
            test.is_nil(restart_error)
            test.eq(harness.value(reader:call("node_summary", {})).running_sessions, 0)
            local stale = sessions:call("turn_pull", {turn = claim.turn, claim = claim.claim})
            test.eq(harness.code(stale), "STALE")
            test.eq(harness.code(sessions:call("turn_accept", {turn = claim.turn, claim = claim.claim,
                input_digest = claim.input_digest, checkpoint = {}, operation_key = harness.key()})), "STALE")
        end)

        test.it("awaits work until it reaches a result or uncertainty, waking on the session thread's commits", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local first = harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = {text = "first"}}))
            local second = harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = {text = "second"}}))

            local at_once = harness.value(sessions:call("work_await", {works = {first.work}, wait_ms = 0}))
            test.is_true(at_once.timed_out == true)
            test.eq(assert(bounds.object(assert(bounds.array(at_once.works, 4))[1])).phase, "queued")

            local blocked = sessions:start("work_await", {works = {first.work, second.work}, wait_ms = 20000})
            local reservation = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local envelope = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            harness.value(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = envelope.input_digest, checkpoint = {frontier = 1}, operation_key = harness.key()}))
            harness.value(sessions:call("work_settle", {turn = reservation.turn, claim = reservation.claim,
                result = result("succeeded"), operation_key = harness.key()}))
            local woke = harness.value(harness.await(blocked))
            test.is_false(woke.timed_out == true)
            local states = assert(bounds.array(woke.works, 4))
            test.eq(#states, 2)
            local settled = assert(bounds.object(states[1]))
            test.eq(settled.work, first.work)
            test.eq(assert(bounds.object(settled.result)).state, "succeeded")
            test.eq(assert(bounds.object(states[2])).phase, "queued")

            local done = harness.value(sessions:call("work_await", {works = {first.work}, wait_ms = 20000}))
            test.is_false(done.timed_out == true)
            local quiet = harness.value(sessions:call("work_await", {works = {second.work}, wait_ms = 300}))
            test.is_true(quiet.timed_out == true)
            test.eq(assert(bounds.object(assert(bounds.array(quiet.works, 4))[1])).phase, "queued")

            test.eq(harness.code(sessions:call("work_await", {works = {}, wait_ms = 0})), "INVALID_ARGUMENT")
            test.eq(harness.code(sessions:call("work_await", {works = {first.work, first.work}, wait_ms = 0})), "INVALID_ARGUMENT")
            test.eq(harness.code(sessions:call("work_await", {works = {first.work}, wait_ms = -1})), "INVALID_ARGUMENT")
            test.eq(harness.code(harness.session_owner(string.rep("b", 32)):call("work_await", {works = {first.work}, wait_ms = 0})), "NOT_FOUND")
        end)

        test.it("commits acceptance and one per-work result, and replays settlement by key", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local work = harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = {text = "finish"}}))
            local reservation = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local envelope = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            test.eq(harness.code(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = string.rep("0", 64), checkpoint = {frontier = 1}, operation_key = harness.key()})), "CONFLICT")
            harness.value(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = envelope.input_digest, checkpoint = {frontier = 1}, operation_key = harness.key()}))

            local key = harness.key()
            local settle = {turn = reservation.turn, claim = reservation.claim, result = result("succeeded"), operation_key = key}
            local receipt = harness.value(sessions:call("work_settle", settle))
            test.eq(receipt.work, work.work)
            test.eq(receipt.result.state, "succeeded")
            local replay = sessions:call("work_settle", settle)
            test.is_true(replay.ok)
            test.is_true(replay.replayed)
            test.eq(replay.value.work, work.work)
            local described = harness.value(sessions:call("work_describe", {work = work.work}))
            test.eq(described.phase, "settled")
            test.eq(described.result.state, "succeeded")
            test.eq(harness.value(sessions:call("operation_lookup", {operation_key = key})).receipt.work, work.work)
            test.eq(harness.value(sessions:call("operation_describe", {operation = receipt.operation})).receipt.work, work.work)
            test.eq(harness.code(sessions:call("work_settle", {turn = reservation.turn, claim = reservation.claim,
                result = result("failed"), operation_key = harness.key()})), "CONFLICT")
        end)

        test.it("rolls back the journal event, turn and receipt when persisting settlement fails", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local sent = harness.value(sessions:call("work_send", {session = opened.session,
                input = "atomic settlement", operation_key = harness.key()}))
            local reserved = harness.value(sessions:call("turn_reserve", {session = opened.session,
                operation_key = harness.key()}))
            harness.value(sessions:call("turn_accept", {turn = reserved.turn, claim = reserved.claim,
                input_digest = reserved.input_digest, checkpoint = {}, operation_key = harness.key()}))
            local before = harness.value(sessions:call("feed_read", {session = opened.session, after_sequence = 0}))
            local db = harness.open()
            harness.execute(db, "CREATE TRIGGER journal_reject_settlement BEFORE UPDATE OF phase ON bee_session_work " ..
                "WHEN NEW.phase = 'settled' BEGIN SELECT RAISE(ABORT, 'fixture settlement failure'); END", {})
            db:release()
            local operation_key = harness.key()
            local request = {turn = reserved.turn, claim = reserved.claim, result = result("succeeded"),
                operation_key = operation_key}
            local refused = sessions:call("work_settle", request)
            local cleanup_db = harness.open()
            harness.execute(cleanup_db, "DROP TRIGGER journal_reject_settlement", {})
            cleanup_db:release()
            test.eq(harness.code(refused), "CONFLICT")
            test.eq(harness.value(sessions:call("work_describe", {work = sent.work})).phase, "accepted")
            test.eq(harness.value(sessions:call("turn_pull", {turn = reserved.turn, claim = reserved.claim})).phase, "accepted")
            test.is_false(harness.value(sessions:call("operation_lookup", {operation_key = operation_key})).found)
            local after = harness.value(sessions:call("feed_read", {session = opened.session, after_sequence = 0}))
            test.eq(#after.events, #before.events)
            local committed = sessions:call("work_settle", request)
            test.is_true(committed.ok)
            test.is_false(committed.replayed)
            test.eq(harness.value(sessions:call("work_describe", {work = sent.work})).phase, "settled")
        end)

        test.it("appends normalized observations only while the current turn claim is accepted", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local work = harness.value(sessions:call("work_send", {session = opened.session,
                operation_key = harness.key(), input = {text = "observe live output"}}))
            local reservation = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local envelope = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            harness.value(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = envelope.input_digest, checkpoint = {}, operation_key = harness.key()}))
            local event = {type = "text", event_key = "claude:1:assistant", data = {type = "text", segment_id = "answer",
                operation = "append", text = "live text", channel = "answer"}}
            local escaped = string.rep('"\\\n', 5000)
            local large = events.tool_result("large-doc-reply", "docs-call", "succeeded", escaped, nil)
            harness.value(sessions:call("turn_observation", {turn = reservation.turn, claim = reservation.claim,
                operation_key = harness.key(), observation = large}))
            for _, piece in ipairs(events.text("large-text", "answer", "replace", escaped, "answer")) do
                harness.value(sessions:call("turn_observation", {turn = reservation.turn, claim = reservation.claim,
                    operation_key = harness.key(), observation = piece}))
            end
            local operation_key = harness.key()
            local request = {turn = reservation.turn, claim = reservation.claim, operation_key = operation_key, observation = event, checkpoint = {permission_checkpoint = {phase = "requested"}}}
            local appended = harness.value(sessions:call("turn_observation", request))
            test.eq(appended.session, opened.session)
            test.eq(appended.work, work.work)
            test.eq(appended.event_key, event.event_key)
            test.is_true(sessions:call("turn_observation", request).replayed)
            local saved = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            test.eq(saved.checkpoint.permission_checkpoint.phase, "requested")
            local page = harness.value(sessions:call("feed_read", {session = opened.session, after_sequence = 0, limit = 64}))
            local found = false
            for _, row in ipairs(page.events) do
                if row.kind == "turn.observation" and row.data.observation.event_key == event.event_key then
                    found = true
                    test.eq(row.data.observation.event_key, event.event_key)
                    test.eq(row.data.observation.data.text, "live text")
                end
            end
            test.is_true(found)
            test.eq(harness.code(sessions:call("turn_observation", {turn = reservation.turn, claim = "wrong-claim",
                operation_key = harness.key(), observation = event})), "DENIED")
            harness.value(sessions:call("work_settle", {turn = reservation.turn, claim = reservation.claim,
                result = result("succeeded"), operation_key = harness.key()}))
            test.eq(harness.code(sessions:call("turn_observation", {turn = reservation.turn, claim = reservation.claim,
                operation_key = harness.key(), observation = event})), "CONFLICT")
        end)
        test.it("persists session usage across turns, receipt replay and owner restart and seals exhausted intake", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key(), route = {budgets = {session = {tokens = 10}}}}))
            local first_send = {session = opened.session, operation_key = harness.key(), input = "first"}
            harness.value(sessions:call("work_send", first_send))
            local reserved = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local pulled = harness.value(sessions:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
            harness.value(sessions:call("turn_accept", {turn = reserved.turn, claim = reserved.claim, input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            local observed = {turn = reserved.turn, claim = reserved.claim, operation_key = harness.key(), observation = {type = "turn.signal", event_key = "usage:first", data = {type = "turn.signal", phase = "ended", usage = {input_tokens = 3, output_tokens = 2}}}}
            harness.value(sessions:call("turn_observation", observed))
            test.is_true(sessions:call("turn_observation", observed).replayed)
            harness.value(sessions:call("work_settle", {turn = reserved.turn, claim = reserved.claim, operation_key = harness.key(), result = result("succeeded")}))
            test.eq(harness.value(sessions:call("session_describe", {session = opened.session})).budget_consumption.tokens, 5)
            local second = harness.value(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = "second"}))
            reserved = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            pulled = harness.value(sessions:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
            test.eq(pulled.session_consumption.tokens, 5)
            harness.value(sessions:call("turn_accept", {turn = reserved.turn, claim = reserved.claim, input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            observed.turn, observed.claim, observed.operation_key = reserved.turn, reserved.claim, harness.key()
            observed.observation.event_key = "usage:second"
            harness.value(sessions:call("turn_observation", observed))
            harness.value(sessions:call("work_settle", {turn = reserved.turn, claim = reserved.claim, operation_key = harness.key(), result = result("succeeded")}))
            local db = harness.open()
            local _, restart_error = owner_store.establish(db)
            db:release()
            test.is_nil(restart_error)
            test.eq(harness.value(sessions:call("session_describe", {session = opened.session})).budget_consumption.tokens, 10)
            test.eq(harness.code(sessions:call("work_send", {session = opened.session, operation_key = harness.key(), input = "third"})), "BUDGET_EXCEEDED")
            test.is_true(sessions:call("work_send", first_send).replayed)
            test.eq(second.session, opened.session)
        end)
        test.it("marks a live quiet turn stalled with its latest progress evidence", function()
            local sessions = harness.session_owner(WORKSPACE)
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key(),
                route = {supervision = {quiet_period_ms = 1, on_stall = "report"}}}))
            local work = harness.value(sessions:call("work_send", {session = opened.session,
                operation_key = harness.key(), input = "quiet turn"}))
            local reserved = harness.value(sessions:call("turn_reserve", {session = opened.session,
                operation_key = harness.key()}))
            local pulled = harness.value(sessions:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
            harness.value(sessions:call("turn_accept", {turn = reserved.turn, claim = reserved.claim,
                input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
            local db = harness.open()
            harness.execute(db, "UPDATE bee_session_turns SET last_progress_at_ms = 1 WHERE turn_ref = ?", {reserved.turn})
            db:release()
            local snapshot = harness.value(sessions:call("session_describe", {session = opened.session}))
            test.eq(snapshot.activity, "stalled")
            test.eq(snapshot.activity_evidence.kind, "quiet")
            test.eq(snapshot.activity_evidence.turn, reserved.turn)
            test.eq(snapshot.activity_evidence.quiet_period_ms, 1)
            test.is_true(snapshot.activity_evidence.quiet_for_ms >= 1)
            test.eq(work.session, opened.session)
        end)

        test.it("cancels queued work immediately and records active cancellation for the scheduler", function()
            local sessions = harness.session_owner(own_workspace())
            local opened = harness.value(sessions:call("session_create", {operation_key = harness.key()}))
            local queued = harness.value(sessions:call("work_send", {session = opened.session,
                operation_key = harness.key(), input = {text = "cancel before activation"}}))
            local cancel_key = harness.key()
            local cancel_request = {work = queued.work, operation_key = cancel_key, reason = "not needed"}
            local receipt = harness.value(sessions:call("work_cancel", cancel_request))
            test.eq(receipt.effect, "cancel")
            test.eq(receipt.subject, queued.work)
            local cancelled = harness.value(sessions:call("work_describe", {work = queued.work}))
            test.eq(cancelled.phase, "settled")
            test.eq(cancelled.result.state, "cancelled")
            test.eq(cancelled.result.artifacts[1], "work was cancelled before executor activation")
            test.is_true(sessions:call("work_cancel", cancel_request).replayed)
            test.eq(harness.value(sessions:call("operation_describe", {operation = receipt.operation})).receipt.effect, "cancel")

            local active = harness.value(sessions:call("work_send", {session = opened.session,
                operation_key = harness.key(), input = {text = "cancel active turn"}}))
            local reservation = harness.value(sessions:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local envelope = harness.value(sessions:call("turn_pull", {turn = reservation.turn, claim = reservation.claim}))
            harness.value(sessions:call("turn_accept", {turn = reservation.turn, claim = reservation.claim,
                input_digest = envelope.input_digest, checkpoint = {attempt_id = reservation.turn, generation = 1},
                operation_key = harness.key()}))
            local active_cancel = harness.value(sessions:call("work_cancel", {work = active.work,
                operation_key = harness.key(), reason = "stop the active turn"}))
            local cancelling = harness.value(sessions:call("work_describe", {work = active.work}))
            test.is_true(cancelling.cancelling)
            test.eq(cancelling.turn, reservation.turn)
            test.eq(cancelling.claim, reservation.claim)
            local due = harness.value(sessions:call("work_scan", {limit = 16}))
            local found = false
            for _, row in ipairs(due.items) do if row.work == active.work then found = row.cancel_requested == true end end
            test.is_true(found)
            test.eq(harness.value(sessions:call("operation_describe", {operation = active_cancel.operation})).receipt.subject, active.work)
            harness.value(sessions:call("work_settle", {turn = reservation.turn, claim = reservation.claim,
                result = result("cancelled"), operation_key = harness.key()}))
            local redirected = harness.value(sessions:call("work_send", {session = opened.session,
                operation_key = harness.key(), input = "redirect after cancellation"}))
            local next_due = harness.value(sessions:call("work_scan", {limit = 16}))
            local next_found = false
            for _, row in ipairs(next_due.items) do
                test.is_true(row.work ~= active.work, "settled cancellation is absent from pull scans")
                if row.work == redirected.work then
                    next_found = true
                    test.eq(row.state, "queued")
                end
            end
            test.is_true(next_found)

        end)

        test.it("allows launch journal mutations only through the sessions owner scope", function()
            local caller = harness.principal("ordinary-client", {}, WORKSPACE)
            test.eq(harness.code(caller:call("session_create", {operation_key = harness.key()})), "DENIED")
        end)
    end)
end

return test.run_cases(define_tests)

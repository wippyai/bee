-- MIT. Atomic session_send delivery, route-change retry, and idempotent replay.
local test = require("test")
local harness = require("harness")
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local process = require("process")
local fixture = require("fixture")
local delivery = require("delivery")
local database = require("database")
local sql = require("sql")

local WORKSPACE = fixture.WORKSPACE
local with_window_probes = fixture.with_window_probes
local with_resume_probe = fixture.with_resume_probe
local with_type_probe = fixture.with_type_probe
local received = fixture.received
local owner_caller = fixture.owner_caller
local owner_call = fixture.owner_call
local hook_boundary = fixture.hook_boundary

type Object = {[string]: unknown}

local M = {}

local function call_probe(request: Object, actor_id: string?): Object
    local actor = assert(security.new_actor(actor_id or "sessions-owner", {workspace_id = WORKSPACE}))
    local scope = security.new_scope({assert(security.policy("bee.tests.threads.sessions:probe_policy"))})
    local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.tests.threads.sessions:send_delivery_probe", request)
    if err then error(tostring(err)) end
    return assert(bounds.object(raw))
end

local function primed_window(journal: harness.Client, attempt: string, route_extra: Object?): (Object, (event: string, input: string?, answer: string?) -> ())
    local route: Object = {delivery = "hook", provider = "claude"}
    for name, value in pairs(route_extra or {}) do route[name] = value end
    local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = route}))
    harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
    local hook = hook_boundary(opened.session, attempt)
    hook("UserPromptSubmit", "warmup")
    hook("Stop", nil, "ready")
    return opened, hook
end

function M.probe(raw_request: unknown): Object
    local request = assert(bounds.object(raw_request))
    local mode = tostring(request.mode)
    if mode == "route_retry" then
        local session = assert(bounds.id(request.session))
        local operation_key = tostring(request.operation_key)
        local steps = assert(bounds.array(request.steps, 16))
        local journal = harness.session_owner(WORKSPACE)
        local seen: {string} = {}
        local calls = 0
        local reply, problem = delivery.send(session, operation_key, request.input, nil, function(def: string): string?
            calls = calls + 1
            seen[calls] = def
            local step = bounds.object(steps[calls])
            if step and type(step.attach_attempt) == "string" then
                local attach_req: Object = {session = session, attempt_id = step.attach_attempt, operation_key = harness.key()}
                if type(step.next_definition) == "string" then attach_req.admission = {definition = step.next_definition} end
                harness.value(journal:call("session_attach", attach_req))
            end
            return step and type(step.refusal) == "string" and step.refusal or nil
        end)
        return {reply = reply, problem = problem, calls = calls, seen = seen}
    end
    if mode == "send_result" then
        local session = assert(bounds.id(request.session))
        local operation_key = tostring(request.operation_key)
        local reply, problem = delivery.send(session, operation_key, request.input, nil, function(_: string): string? return nil end)
        return {reply = reply, problem = problem}
    end
    if mode == "bump_epoch" then
        local db, open_err = database.open()
        if not db then error(tostring(open_err)) end
        local _, exec_err = db:execute("UPDATE bee_thread_owner SET incarnation = incarnation + 1 WHERE singleton = 1")
        db:release()
        if exec_err then error(tostring(exec_err)) end
        return {ok = true}
    end
    error("unknown send_delivery_probe mode: " .. mode)
end

local function define_tests()
    test.describe("Session send delivery and idempotency", function()
        test.it("sends locally without holding a DB write lock during terminal IO, replays without retyping, and handles conflicts and terminal failures atomically", function()
            local journal = harness.session_owner(WORKSPACE)
            local headless = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {}}))
            local headless_raw, headless_err = owner_caller():call("bee.threads.sessions.binding:send",
                {session = headless.session, input = "no terminal", operation_key = harness.key()})
            test.is_nil(headless_err)
            local headless_reply = assert(bounds.object(headless_raw))
            test.eq(headless_reply.ok, false)
            test.eq(assert(bounds.object(headless_reply.error)).code, "CONFLICT")
            local headless_history = harness.value(journal:call("work_history", {session = headless.session}))
            test.eq(#assert(bounds.array(headless_history.items, 16)), 0)

            local opened, hook = primed_window(journal, "send-refactor-attempt")
            local sender_session = harness.value(journal:call("session_create", {operation_key = harness.key(), title = "Helper Agent", route = {delivery = "hook", provider = "claude"}}))

            -- 1. No DB write lock held during present_type; cross-session sender title resolved in-tx.
            local send_key = harness.key()
            local sender_caller = owner_caller(assert(bounds.id(sender_session.session)))
            local first_work: unknown = nil
            with_type_probe("type_write_probe", function(typed: process.Listener)
                local raw, err = sender_caller:call("bee.threads.sessions.binding:send",
                    {session = opened.session, input = "check lock", operation_key = send_key})
                test.is_nil(err)
                local reply = assert(bounds.object(raw))
                test.is_true(reply.ok == true, tostring(reply.error and assert(bounds.object(reply.error)).message))
                first_work = assert(bounds.object(reply.value)).work
                local report = assert(received(typed), "expected typed report")
                test.is_true(report.write_ok == true, "DB write lock held during present_type: " .. tostring(report.write_error))
                test.contains(tostring(report.text), " from Helper Agent]\ncheck lock")

                -- Conflict on same operation_key with different input.
                local conflict_raw, conflict_err = sender_caller:call("bee.threads.sessions.binding:send",
                    {session = opened.session, input = "different payload", operation_key = send_key})
                test.is_nil(conflict_err)
                local conflict_reply = assert(bounds.object(conflict_raw))
                test.eq(conflict_reply.ok, false)
                test.eq(assert(bounds.object(conflict_reply.error)).code, "CONFLICT")

                -- Settle the turn, then replay the original send: exact same work, no second type.
                hook("UserPromptSubmit", tostring(report.text))
                hook("Stop", nil, "done")
                local replay_raw, replay_err = sender_caller:call("bee.threads.sessions.binding:send",
                    {session = opened.session, input = "check lock", operation_key = send_key})
                test.is_nil(replay_err)
                local replay_reply = assert(bounds.object(replay_raw))
                test.is_true(replay_reply.ok == true)
                test.eq(assert(bounds.object(replay_reply.value)).work, first_work)
                -- Send a second message to act as a barrier on the typed listener so we prove replay emitted nothing.
                local second_raw = owner_call("send", {session = opened.session, input = "after replay", operation_key = harness.key()})
                local next_report = assert(received(typed), "expected barrier typed report")
                test.contains(tostring(next_report.text), "after replay")
                test.is_true(second_raw.work ~= first_work)
                hook("UserPromptSubmit", tostring(next_report.text))
                hook("Stop", nil, "done two")
            end)

            -- 2. When present_type fails, work is atomically accepted + settled as UNDELIVERED with no stranded turn,
            -- including with a 128-byte operation key and an oversized (>4096-byte) terminal error message.
            local fail_key = string.rep("k", 128)
            with_type_probe("type_fail_probe", function(typed: process.Listener)
                local sent = owner_call("send", {session = opened.session, input = "will fail typing", operation_key = fail_key})
                local report = assert(received(typed), "expected failed type report")
                test.is_true(report.failed == true)
                local described = harness.value(journal:call("work_describe", {work = sent.work}))
                test.eq(described.phase, "settled")
                local result = assert(bounds.object(described.result))
                test.eq(result.state, "failed")
                test.eq(assert(bounds.object(result.error)).code, "UNDELIVERED")
                local session_now = harness.value(journal:call("session_describe", {session = opened.session}))
                test.is_nil(session_now.active_turn)
                -- Replay after UNDELIVERED failure returns the same work and does NOT re-type.
                local replayed = owner_call("send", {session = opened.session, input = "will fail typing", operation_key = fail_key})
                test.eq(replayed.work, sent.work)

                local long_sent = owner_call("send", {session = opened.session, input = "long-error", operation_key = harness.key()})
                local long_report = assert(received(typed), "expected long-error type report")
                test.is_true(long_report.failed == true)
                test.contains(tostring(long_report.text), "long-error")
                local long_described = harness.value(journal:call("work_describe", {work = long_sent.work}))
                test.eq(long_described.phase, "settled")
                local long_result = assert(bounds.object(long_described.result))
                test.eq(long_result.state, "failed")
                test.eq(assert(bounds.object(long_result.error)).code, "UNDELIVERED")
                test.is_nil(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)

                -- 3. Replaying an earlier work_send key must not reserve or type an unrelated queued message.
                local queued_key = harness.key()
                local first_queued = harness.value(journal:call("work_send", {session = opened.session, input = "queued-one", operation_key = queued_key}))
                local replay_queued = owner_call("send", {session = opened.session, input = "queued-one", operation_key = queued_key})
                test.eq(replay_queued.work, first_queued.work)
                test.eq(harness.value(journal:call("work_describe", {work = first_queued.work})).phase, "queued")
                test.is_nil(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)
            end)
        end)

        test.it("ends a turn and reserves the next message in one commit, so a failed end leaves both as they were", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened, hook = primed_window(journal, "atomic-stop")
            with_type_probe("type_probe", function(typed: process.Listener)
                local first = owner_call("send", {session = opened.session, input = "first", operation_key = harness.key()})
                hook("UserPromptSubmit", tostring(assert(received(typed)).text))
                local second = owner_call("send", {session = opened.session, input = "second", operation_key = harness.key()})
                local boundary = funcs.new():with_actor(assert(security.new_actor(tostring(opened.session), {workspace_id = WORKSPACE})))
                    :with_scope(security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))}))
                local request = {session = opened.session, event = "Stop", operation_key = harness.key(), attempt_id = "atomic-stop", answer = "done"}
                local function stop(): Object
                    local raw, err = boundary:call("bee.threads.sessions.binding:hook_boundary", request)
                    test.is_nil(err)
                    return assert(bounds.object(raw))
                end
                local db = harness.open()
                harness.execute(db, "CREATE TRIGGER reject_reservation BEFORE INSERT ON bee_session_turns BEGIN SELECT RAISE(ABORT, 'fixture reservation failure'); END", {})
                db:release()
                local refused = stop()
                local cleanup = harness.open()
                harness.execute(cleanup, "DROP TRIGGER reject_reservation", {})
                cleanup:release()
                test.eq(refused.ok, false)
                test.eq(harness.value(journal:call("work_describe", {work = first.work})).phase, "accepted")
                test.eq(harness.value(journal:call("work_describe", {work = second.work})).phase, "queued")
                test.eq(stop().ok, true)
                test.contains(tostring(assert(received(typed)).text), "second")
                test.eq(harness.value(journal:call("work_describe", {work = first.work})).phase, "settled")
                test.eq(harness.value(journal:call("work_describe", {work = second.work})).phase, "reserved")
            end)
        end)

        test.it("retries deterministically when a session route changes between route check and send commit", function()
            local journal = harness.session_owner(WORKSPACE)

            -- 1. Revision bump with the same definition retries once without re-running check_delivery.
            local same_def = harness.value(journal:call("session_create", {operation_key = harness.key(),
                route = {delivery = "hook", provider = "claude", definition = "def-same"}}))
            harness.value(journal:call("session_attach", {session = same_def.session, attempt_id = "route-retry-1", operation_key = harness.key()}))
            with_window_probes(function(resumed: process.Listener, _: process.Listener, _: process.Listener)
                local outcome = call_probe({mode = "route_retry", session = same_def.session, operation_key = harness.key(),
                    input = "after revision bump", steps = {{attach_attempt = "route-retry-2"}}})
                local reply = assert(bounds.object(outcome.reply))
                test.eq(reply.ok, true)
                test.eq(outcome.calls, 1)
                local seen = assert(bounds.array(outcome.seen, 8))
                test.eq(#seen, 1)
                test.eq(seen[1], "def-same")
                test.eq(assert(received(resumed), "expected resume after reattach").session, same_def.session)
                local history = harness.value(journal:call("work_history", {session = same_def.session}))
                test.eq(#assert(bounds.array(history.items, 16)), 1)
            end)

            -- 2. Definition change to a refused definition re-checks the target definition and refuses without queuing.
            local switched = harness.value(journal:call("session_create", {operation_key = harness.key(),
                route = {delivery = "hook", provider = "claude", definition = "def-allowed"}}))
            harness.value(journal:call("session_attach", {session = switched.session, attempt_id = "switch-1", operation_key = harness.key()}))
            local refused_outcome = call_probe({mode = "route_retry", session = switched.session, operation_key = harness.key(),
                input = "refused after switch", steps = {
                    {attach_attempt = "switch-2", next_definition = "def-refused"},
                    {refusal = "target definition cannot receive work"},
                }})
            local refused_reply = assert(bounds.object(refused_outcome.reply))
            test.eq(refused_reply.ok, false)
            local refused_err = assert(bounds.object(refused_reply.error))
            test.eq(refused_err.code, "CONFLICT")
            test.eq(refused_err.message, "target definition cannot receive work")
            test.eq(refused_outcome.calls, 2)
            local refused_seen = assert(bounds.array(refused_outcome.seen, 8))
            test.eq(refused_seen[1], "def-allowed")
            test.eq(refused_seen[2], "def-refused")
            test.eq(#assert(bounds.array(harness.value(journal:call("work_history", {session = switched.session})).items, 16)), 0)

            -- 3. Persistent route churn across all three attempts queues nothing and names the retry that works.
            local churning = harness.value(journal:call("session_create", {operation_key = harness.key(),
                route = {delivery = "hook", provider = "claude", definition = "def-0"}}))
            harness.value(journal:call("session_attach", {session = churning.session, attempt_id = "churn-0", operation_key = harness.key()}))
            local churn_key = harness.key()
            local churned = call_probe({mode = "route_retry", session = churning.session, operation_key = churn_key,
                input = "exhausted retries", steps = {
                    {attach_attempt = "churn-1", next_definition = "def-1"},
                    {attach_attempt = "churn-2", next_definition = "def-2"},
                    {attach_attempt = "churn-3", next_definition = "def-3"},
                }})
            local churn_reply = assert(bounds.object(churned.reply))
            test.eq(churn_reply.ok, false)
            local churn_fault = assert(bounds.object(churn_reply.error))
            test.eq(churn_fault.code, "UNAVAILABLE")
            test.eq(churn_fault.retry, "same_key")
            test.eq(churn_fault.operation_key, churn_key)
            test.eq(churned.calls, 3)
            local churn_seen = assert(bounds.array(churned.seen, 8))
            test.eq(churn_seen[1], "def-0")
            test.eq(churn_seen[2], "def-1")
            test.eq(churn_seen[3], "def-2")
            test.eq(#assert(bounds.array(harness.value(journal:call("work_history", {session = churning.session})).items, 16)), 0)
            with_window_probes(function(_: process.Listener, _: process.Listener, _: process.Listener)
                local settled = call_probe({mode = "send_result", session = churning.session, operation_key = churn_key, input = "exhausted retries"})
                test.eq(assert(bounds.object(settled.reply)).ok, true)
            end)
            test.eq(#assert(bounds.array(harness.value(journal:call("work_history", {session = churning.session})).items, 16)), 1)
        end)

        test.it("answers a busy store as unavailable under the caller's key, whose repeat takes effect once", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "busy-store", operation_key = harness.key()}))
            local requests: {[string]: Object} = {send = {session = opened.session, input = "once", operation_key = harness.key()},
                rename = {session = opened.session, name = "Once", operation_key = harness.key()},
                remove = {session = opened.session, operation_key = harness.key()}}
            local function busy_wait(milliseconds: integer)
                local db = harness.open()
                harness.query(db, "PRAGMA busy_timeout = " .. tostring(milliseconds))
                db:release()
            end
            busy_wait(20)
            local rival = assert(sql.get("bee.tests.threads:rival_db"))
            local held = assert(rival:begin({isolation = sql.isolation.SERIALIZABLE}))
            local _, hold_error = held:execute("UPDATE bee_thread_owner SET singleton = singleton WHERE singleton = 1")
            local refusals: {[string]: Object} = {}
            for method, request in pairs(requests) do
                refusals[method] = assert(bounds.object((owner_caller():call("bee.threads.sessions.binding:" .. method, request))))
            end
            held:rollback()
            rival:release()
            busy_wait(5000)
            test.is_nil(hold_error)
            for method, request in pairs(requests) do
                local refused = refusals[method]
                test.eq(refused.ok, false, method)
                local fault = assert(bounds.object(refused.error))
                test.eq(fault.code, "UNAVAILABLE", method)
                test.eq(fault.retry, "same_key", method)
                test.eq(fault.operation_key, request.operation_key, method)
                test.eq(fault.message, "thread database is busy", method)
            end
            with_window_probes(function(_: process.Listener, _: process.Listener, _: process.Listener)
                local sent = owner_call("send", requests.send)
                test.eq(owner_call("send", requests.send).work, sent.work)
            end)
            test.eq(#assert(bounds.array(harness.value(journal:call("work_history", {session = opened.session})).items, 16)), 1)
            local renamed = owner_call("rename", requests.rename)
            test.eq(owner_call("rename", requests.rename).operation, renamed.operation)
        end)

        test.it("takes up at start the messages no agent had begun, and leaves a turn an agent began", function()
            local owner = "bee.application:" .. WORKSPACE .. ":waiting"
            local journal = harness.principal(owner, {"bee.threads.security:sessions_owner"}, WORKSPACE)
            local function opened(attempt: string): string
                local created = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
                harness.value(journal:call("session_attach", {session = created.session, attempt_id = attempt, operation_key = harness.key()}))
                return tostring(created.session)
            end
            local function queue(session: string) harness.value(journal:call("work_send", {session = session, input = "waiting", operation_key = harness.key()})) end
            -- Its agent waited for the person when the node stopped.
            local starting = opened("waiting-start")
            queue(starting)
            -- Its message had its turn reserved for an agent that never took it.
            local reserved = opened("waiting-reserved")
            -- Its agent began a turn whose end nobody saw, and another message waits.
            local begun = opened("waiting-begun")
            local hook = hook_boundary(begun, "waiting-begun")
            with_window_probes(function(resumed: process.Listener, typed: process.Listener, _: process.Listener)
                hook("UserPromptSubmit", "warmup"); hook("Stop", nil, "ready")
                owner_call("send", {session = begun, input = "begun", operation_key = harness.key()}, owner)
                hook("UserPromptSubmit", tostring(assert(received(typed)).text))
                queue(begun)
                hook_boundary(reserved, "waiting-reserved")("UserPromptSubmit", "warmup")
                hook_boundary(reserved, "waiting-reserved")("Stop", nil, "ready")
                owner_call("send", {session = reserved, input = "reserved", operation_key = harness.key()}, owner)
                test.eq(assert(received(typed)).session, reserved)
                local raw, err = funcs.new():with_actor(assert(security.new_actor("bee.sessions.waiting")))
                    :with_scope(security.new_scope({assert(security.policy("bee.threads.sessions.security:waiting_messages_policy"))}))
                    :call("bee.threads.sessions.binding:deliver_waiting", {})
                test.is_nil(err)
                local reply = assert(bounds.object(raw))
                test.eq(reply.ok, true)
                -- A closing mark follows every resume the pass asked for.
                assert(process.send(process.pid(), "bee.test.resumed", {done = true}))
                local taken: {[string]: boolean} = {}
                while true do
                    local report = assert(received(resumed))
                    if report.done then break end
                    taken[tostring(report.session)] = true
                end
                test.eq(taken[starting], true)
                test.eq(taken[reserved], true)
                test.is_nil(taken[begun])
            end)
        end)

        test.it("replays committed sends on sessions that become undeliverable", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened, hook = primed_window(journal, "undeliverable-1", {
                definition = "bee.driver.claude.profiles:default_window",
                placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_exited"},
            })
            local committed_key = harness.key()
            local first_work: unknown = nil
            with_type_probe("type_probe", function(typed: process.Listener)
                local sent = owner_call("send", {session = opened.session, input = "before becoming undeliverable", operation_key = committed_key})
                first_work = sent.work
                local report = assert(received(typed), "expected initial typed report")
                hook("UserPromptSubmit", tostring(report.text))
                hook("Stop", nil, "completed")
            end)

            -- Switch the session to a window driver that cannot receive work.
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "undeliverable-2",
                admission = {definition = "bee.driver.pi.profiles:default_window"}, operation_key = harness.key()}))
            local fresh_raw, fresh_err = owner_caller():call("bee.threads.sessions.binding:send",
                {session = opened.session, input = "fresh rejected", operation_key = harness.key()})
            test.is_nil(fresh_err)
            local fresh_reply = assert(bounds.object(fresh_raw))
            test.eq(fresh_reply.ok, false)
            test.eq(assert(bounds.object(fresh_reply.error)).code, "CONFLICT")
            test.contains(tostring(assert(bounds.object(fresh_reply.error)).message), "can't receive work")

            -- Replaying the committed key succeeds with the original receipt; a mutated payload conflicts.
            local replay_after_def = owner_call("send", {session = opened.session, input = "before becoming undeliverable", operation_key = committed_key})
            test.eq(replay_after_def.work, first_work)
            local mismatch_raw, mismatch_err = owner_caller():call("bee.threads.sessions.binding:send",
                {session = opened.session, input = "mutated payload", operation_key = committed_key})
            test.is_nil(mismatch_err)
            local mismatch_reply = assert(bounds.object(mismatch_raw))
            test.eq(mismatch_reply.ok, false)
            test.eq(assert(bounds.object(mismatch_reply.error)).code, "CONFLICT")
            test.eq(#assert(bounds.array(harness.value(journal:call("work_history", {session = opened.session})).items, 16)), 2)

            -- Closing the session rejects fresh sends but still replays the committed operation key.
            owner_call("close", {session = opened.session, operation_key = harness.key()})
            test.eq(harness.value(journal:call("session_describe", {session = opened.session})).state, "closed")
            local closed_fresh_raw, closed_fresh_err = owner_caller():call("bee.threads.sessions.binding:send",
                {session = opened.session, input = "after close", operation_key = harness.key()})
            test.is_nil(closed_fresh_err)
            test.eq(assert(bounds.object(closed_fresh_raw)).ok, false)
            test.eq(assert(bounds.object(assert(bounds.object(closed_fresh_raw)).error)).code, "CONFLICT")
            local replay_closed = owner_call("send", {session = opened.session, input = "before becoming undeliverable", operation_key = committed_key})
            test.eq(replay_closed.work, first_work)

            -- Replaying an earlier work_send key on a headless session returns its receipt instead of a route conflict.
            local headless = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {}}))
            local headless_key = harness.key()
            local headless_work = harness.value(journal:call("work_send", {session = headless.session, input = "headless work", operation_key = headless_key}))
            local headless_replay = owner_call("send", {session = headless.session, input = "headless work", operation_key = headless_key})
            test.eq(headless_replay.work, headless_work.work)
        end)

        test.it("reports already-running unprimed windows, recovers long-attempt launch prompts across owner restarts, and does not treat agy SessionStart as idle readiness", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(),
                route = {delivery = "hook", provider = "agy", definition = "interactive-fixture"}}))
            local long_attempt = "attempt-agy-" .. string.rep("a", 148)
            test.eq(#long_attempt, 160)
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = long_attempt, operation_key = harness.key()}))

            -- 1. First send on an already-running unprimed window (started = false) keeps work queued
            -- and reports an explicit deferral problem instead of silently returning nil.
            local first_work: unknown = nil
            with_resume_probe("resume_already_running_probe", function(resumed: process.Listener)
                local outcome = call_probe({mode = "send_result", session = opened.session, operation_key = harness.key(),
                    input = "first agy message"})
                local reply = assert(bounds.object(outcome.reply))
                test.eq(reply.ok, true)
                first_work = assert(bounds.object(reply.value)).work
                local report = assert(received(resumed), "expected resume probe call")
                test.eq(report.session, opened.session)
                test.eq(report.started, false)
                test.contains(tostring(outcome.problem), "already running with no completed turn")
                test.eq(harness.value(journal:call("work_describe", {work = first_work})).phase, "queued")
                test.is_nil(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)
            end)

            -- 2. A fresh executor start (started = true) returns no warning.
            with_resume_probe("resume_started_probe", function(resumed: process.Listener)
                local outcome = call_probe({mode = "send_result", session = opened.session, operation_key = harness.key(),
                    input = "second agy message"})
                local reply = assert(bounds.object(outcome.reply))
                test.eq(reply.ok, true)
                local report = assert(received(resumed), "expected resume probe call")
                test.eq(report.started, true)
                test.is_nil(outcome.problem)
            end)

            -- 3. launch_prompt handles a 160-byte attempt_id and reserves the first queued work once;
            -- repeated calls across two owner epoch bumps recover the same turn without STALE or duplicates.
            local function launch_prompt(): {[string]: unknown}
                local actor = assert(security.new_actor("window", {workspace_id = WORKSPACE}))
                local window = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
                local raw, err = window:call("bee.threads.sessions.binding:launch_prompt", {session = opened.session})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if reply.ok ~= true then error("launch_prompt: " .. tostring((assert(bounds.object(reply.error))).message)) end
                return assert(bounds.object(reply.value))
            end

            local first_prompt = launch_prompt().prompt
            test.contains(tostring(first_prompt), "first agy message")
            local first_turn = assert(bounds.object(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)).turn
            test.eq(harness.value(journal:call("work_describe", {work = first_work})).phase, "reserved")

            -- Sending another message while the first turn is already reserved does not emit the unprimed warning.
            with_resume_probe("resume_already_running_probe", function(resumed: process.Listener)
                local outcome = call_probe({mode = "send_result", session = opened.session, operation_key = harness.key(),
                    input = "queued behind reserved"})
                test.eq(assert(bounds.object(outcome.reply)).ok, true)
                test.eq(assert(received(resumed)).started, false)
                test.is_nil(outcome.problem)
            end)

            -- Owner epoch bumps twice; launch_prompt recovers the exact same reserved turn both times.
            test.eq(call_probe({mode = "bump_epoch"}).ok, true)
            test.eq(launch_prompt().prompt, first_prompt)
            test.eq(assert(bounds.object(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)).turn, first_turn)
            test.eq(call_probe({mode = "bump_epoch"}).ok, true)
            test.eq(launch_prompt().prompt, first_prompt)
            test.eq(assert(bounds.object(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)).turn, first_turn)

            -- 4. agy-shaped SessionStart (no source, with lastUserInput) does not accept or settle the reserved turn
            -- or type queued work. UserPromptSubmit + Stop accepts and settles turn 1, then types turn 2.
            local hook = hook_boundary(opened.session, long_attempt)
            hook("SessionStart", nil, nil)
            test.eq(harness.value(journal:call("work_describe", {work = first_work})).phase, "reserved")
            hook("UserPromptSubmit", tostring(first_prompt))
            test.eq(harness.value(journal:call("work_describe", {work = first_work})).phase, "accepted")
            with_type_probe("type_probe", function(typed: process.Listener)
                hook("Stop", nil, "first reply")
                local delivered = assert(received(typed), "expected second message to be typed after Stop")
                test.contains(tostring(delivered.text), "second agy message")
                local settled = harness.value(journal:call("work_describe", {work = first_work}))
                test.eq(settled.phase, "settled")
                test.eq(assert(bounds.object(assert(bounds.object(settled.result)).value)).text, "first reply")
                -- Second reserved turn on the same 160-byte attempt also works cleanly in launch_prompt recovery
                -- (no operation-key CONFLICT with turn 1's launch-recover key).
                local second_turn = assert(bounds.object(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)).turn
                test.neq(second_turn, first_turn)
                test.eq(call_probe({mode = "bump_epoch"}).ok, true)
                test.contains(tostring(launch_prompt().prompt), "second agy message")
                test.eq(assert(bounds.object(harness.value(journal:call("session_describe", {session = opened.session})).active_turn)).turn, second_turn)
            end)
        end)
    end)
end

M.run = test.run_cases(define_tests)
return M

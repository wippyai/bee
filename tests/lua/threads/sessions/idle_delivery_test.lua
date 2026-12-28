-- SPDX-License-Identifier: MIT
-- A message for a window whose agent has ended no turn is typed once the
-- driver's session start proves the agent is at its prompt.
local test = require("test")
local harness = require("harness")
local funcs = require("funcs")
local bounds = require("bounds")
local process = require("process")
local security = require("security")
local cdc = require("cdc")
local fixture = require("fixture")
local WORKSPACE = fixture.WORKSPACE
local owner_text = fixture.owner_text
local reserved_turn = fixture.reserved_turn
local with_window_probes = fixture.with_window_probes
local received = fixture.received
local owner_call = fixture.owner_call
local with_type_probe = fixture.with_type_probe

-- waits_for is the wait the sessions contract reports for a session.
local function waits_for(session: unknown): unknown
    local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
    local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
        assert(security.policy("bee.tests.threads:session_wait_caller")), assert(security.policy("bee.tests.threads:session_wait_reader"))})
    local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:waits", {sessions = {session}})
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    assert(reply.ok == true, "waits refused")
    local value = assert(bounds.object(reply.value))
    return (assert(bounds.object(value.waits)))[tostring(session)]
end

-- agy_window is a session whose Agy window attempt reports its status.
local function agy_window(journal: harness.Client, attempt: string): (unknown, (state: string, pending: boolean?) -> ())
    local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "agy"}}))
    harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
    local hook = fixture.hook_boundary(opened.session, attempt)
    return opened.session, function(state: string, pending: boolean?)
        hook("Status", nil, nil, {agent_state = state, tool_confirmation_pending = pending == true})
    end
end

local function define_tests()
    test.describe("Delivery to an idle window", function()
        -- typed_until_now lists the texts typed so far: the barrier arrives
        -- after every earlier report of the probe.
        local function typed_until_now(typed: process.Listener, session: unknown): {string}
            local _, barrier_error = funcs.call("bee.tests.threads.sessions:type_probe", {session = session, text = "barrier"})
            assert(not barrier_error, tostring(barrier_error))
            local texts: {string} = {}
            while true do
                local report = assert(received(typed), "type observation closed before barrier")
                if report.text == "barrier" then return texts end
                texts[#texts + 1] = tostring(report.text)
            end
        end
        test.it("types a waiting message into a reopened or resumed Claude window once that agent reports its session start, with no turn of the person's", function()
            for _, source in ipairs({"startup", "resume", "clear"}) do
                local journal = harness.session_owner(WORKSPACE)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
                local attempt = "idle-" .. source
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
                with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                    local hook = fixture.hook_boundary(opened.session, attempt)
                    local sent = owner_call("send", {session = opened.session, input = "for the idle agent", operation_key = harness.key()})
                    local waiting = harness.value(journal:call("session_describe", {session = opened.session}))
                    test.eq(waiting.activity, "idle", "a message no agent has taken is no work of the agent")
                    test.eq(waiting.queued, 1)
                    hook("SessionStart", nil, nil, {source = source})
                    local texts = typed_until_now(typed, opened.session)
                    test.eq(#texts, 1, "the session start proves the agent is at its prompt: " .. source)
                    test.eq(texts[1], owner_text(reserved_turn(journal, opened.session), "for the idle agent", "sessions-owner"))
                    hook("SessionStart", nil, nil, {source = source})
                    test.eq(#typed_until_now(typed, opened.session), 0, "a repeated session start types nothing again")
                    hook("UserPromptSubmit", texts[1])
                    hook("Stop", nil, "Done.")
                    test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "settled")
                    test.eq(#typed_until_now(typed, opened.session), 0)
                end)
            end
        end)
        test.it("types a message sent after a Claude agent started, and again only once the agent of a restarted node reports its own start", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "first-window", operation_key = harness.key()}))
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                local first = fixture.hook_boundary(opened.session, "first-window")
                first("SessionStart", nil, nil, {source = "startup"})
                owner_call("send", {session = opened.session, input = "first message", operation_key = harness.key()})
                local texts = typed_until_now(typed, opened.session)
                test.eq(#texts, 1, "a new agent at its prompt takes the first message")
                first("UserPromptSubmit", texts[1])
                first("Stop", nil, "First.")
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "after-restart", operation_key = harness.key()}))
                local second = owner_call("send", {session = opened.session, input = "second message", operation_key = harness.key()})
                test.eq(#typed_until_now(typed, opened.session), 0, "the earlier agent's start proves nothing about this one")
                test.eq(harness.value(journal:call("work_describe", {work = second.work})).phase, "queued")
                fixture.hook_boundary(opened.session, "after-restart")("SessionStart", nil, nil, {source = "resume"})
                local resumed = typed_until_now(typed, opened.session)
                test.eq(#resumed, 1)
                test.contains(resumed[1], "second message")
            end)
        end)
        test.it("holds a message through a session start after a failed turn, and types nothing for a start that proves no prompt", function()
            local journal = harness.session_owner(WORKSPACE)
            local function window(provider: string, attempt: string): unknown
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = provider}}))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
                return opened.session
            end
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                -- A compaction may run inside a turn, Codex starts its session
                -- with its first prompt and Agy reports no source.
                for _, case in ipairs({{provider = "claude", payload = {source = "compact"}}, {provider = "codex", payload = {source = "resume"}},
                    {provider = "agy", payload = {}}}) do
                    local session = window(case.provider, "unproven-" .. case.provider)
                    local sent = owner_call("send", {session = session, input = "waits", operation_key = harness.key()})
                    fixture.hook_boundary(session, "unproven-" .. case.provider)("SessionStart", nil, nil, case.payload)
                    test.eq(#typed_until_now(typed, session), 0, case.provider)
                    test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "queued")
                end
                local session = window("claude", "failed-then-cleared")
                local hook = fixture.hook_boundary(session, "failed-then-cleared")
                hook("UserPromptSubmit", "warmup")
                hook("StopFailure")
                local sent = owner_call("send", {session = session, input = "held", operation_key = harness.key()})
                hook("SessionStart", nil, nil, {source = "clear"})
                test.eq(#typed_until_now(typed, session), 0, "the screen after a failed turn may ask the person something")
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "queued")
            end)
        end)
    end)
    test.describe("An Agy window's status", function()
        local function typed_until_now(typed: process.Listener, session: unknown): {string}
            local _, barrier_error = funcs.call("bee.tests.threads.sessions:type_probe", {session = session, text = "barrier"})
            assert(not barrier_error, tostring(barrier_error))
            local texts: {string} = {}
            while true do
                local report = assert(received(typed), "type observation closed before barrier")
                if report.text == "barrier" then return texts end
                texts[#texts + 1] = tostring(report.text)
            end
        end
        test.it("types a waiting message once the agent reports idle at start, and types nothing for repeated reports", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-idle")
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                local sent = owner_call("send", {session = session, input = "for agy", operation_key = harness.key()})
                status("authenticating")
                test.eq(#typed_until_now(typed, session), 0)
                status("idle")
                local texts = typed_until_now(typed, session)
                test.eq(#texts, 1)
                test.eq(texts[1], owner_text(reserved_turn(journal, session), "for agy", "sessions-owner"))
                status("idle")
                status("idle")
                test.eq(#typed_until_now(typed, session), 0)
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "reserved")
            end)
        end)
        test.it("types nothing while the folder trust dialog is up and reads waiting for the person", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-trust")
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                owner_call("send", {session = session, input = "after trust", operation_key = harness.key()})
                status("authenticating")
                test.is_nil(waits_for(session), "a start that passes is no wait")
                status("initializing")
                test.eq(waits_for(session), "person")
                test.eq(#typed_until_now(typed, session), 0)
                status("idle")
                test.is_nil(waits_for(session))
                test.eq(#typed_until_now(typed, session), 1)
            end)
        end)
        test.it("reads waiting for the person at a permission dialog until the agent reports otherwise or its attempt ends", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-permission")
            status("working")
            test.is_nil(waits_for(session))
            status("tool_use", true)
            test.eq(waits_for(session), "person")
            status("working")
            test.is_nil(waits_for(session))
            status("tool_use", true)
            harness.value(journal:call("session_attach", {session = session, attempt_id = "agy-permission-next", operation_key = harness.key()}))
            test.is_nil(waits_for(session), "the next attempt inherits no dialog")
        end)
        test.it("types nothing into a dialog although an earlier turn proved the terminal", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-dialog-after-turn")
            local hook = fixture.hook_boundary(session, "agy-dialog-after-turn")
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                hook("UserPromptSubmit", "warmup")
                hook("Stop", nil, "ready")
                status("tool_use", true)
                local sent = owner_call("send", {session = session, input = "not into the dialog", operation_key = harness.key()})
                test.eq(#typed_until_now(typed, session), 0)
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "queued")
                status("idle")
                test.eq(#typed_until_now(typed, session), 1)
            end)
        end)
        test.it("counts an idle report after typing only once the agent has reported something else", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-after-enter")
            status("idle")
            with_type_probe("type_fail_probe", function(typed: process.Listener)
                owner_call("send", {session = session, input = "refused by the terminal", operation_key = harness.key()})
                assert(received(typed))
            end)
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                local sent = owner_call("send", {session = session, input = "next", operation_key = harness.key()})
                status("idle")
                test.eq(#typed_until_now(typed, session), 0, "idle still reads for a moment after Enter")
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "queued")
                status("working")
                test.eq(#typed_until_now(typed, session), 0)
                status("idle")
                test.eq(#typed_until_now(typed, session), 1)
            end)
        end)
        test.it("holds a message after a failed turn through idle reports", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-failed")
            local hook = fixture.hook_boundary(session, "agy-failed")
            with_window_probes(function(_resumed: process.Listener, typed: process.Listener, _: process.Listener)
                hook("UserPromptSubmit", "warmup")
                hook("StopFailure")
                local sent = owner_call("send", {session = session, input = "held", operation_key = harness.key()})
                status("working")
                status("idle")
                test.eq(#typed_until_now(typed, session), 0)
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "queued")
            end)
        end)
        test.it("writes its session once for a burst of reports that change nothing", function()
            local journal = harness.session_owner(WORKSPACE)
            local session, status = agy_window(journal, "agy-burst")
            local barrier = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "agy"}}))
            local stream = assert(cdc.stream("bee:changes", {tables = {"bee_sessions"}, ops = {"update"}}))
            local changes = assert(stream:channel())
            local barriers = 0
            local function writes(): integer
                barriers = barriers + 1
                harness.value(journal:call("session_attach", {session = barrier.session, attempt_id = "barrier-" .. tostring(barriers), operation_key = harness.key()}))
                local count = 0
                while true do
                    local change, open = changes:receive()
                    assert(open, "the change stream closed")
                    local after = assert(bounds.object((assert(bounds.object(change))).after))
                    if after.session_ref == barrier.session then return count end
                    if after.session_ref == session then count = count + 1 end
                end
            end
            -- The stream may still deliver the attachment of the window: the
            -- count of reports starts after a barrier.
            writes()
            status("authenticating")
            status("authenticating")
            test.eq(writes(), 0, "a report that projects nothing writes nothing")
            for _ = 1, 4 do status("initializing") end
            test.eq(writes(), 1)
            for _ = 1, 4 do status("idle") end
            test.eq(writes(), 1)
            status("working")
            status("tool_use")
            status("reviewing")
            test.eq(writes(), 1)
            stream:close()
        end)
    end)
end

return test.run_cases(define_tests)

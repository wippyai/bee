-- SPDX-License-Identifier: MIT
-- A message for a window whose agent has ended no turn is typed once the
-- driver's session start proves the agent is at its prompt.
local test = require("test")
local harness = require("harness")
local funcs = require("funcs")
local bounds = require("bounds")
local process = require("process")
local fixture = require("fixture")
local WORKSPACE = fixture.WORKSPACE
local owner_text = fixture.owner_text
local reserved_turn = fixture.reserved_turn
local with_window_probes = fixture.with_window_probes
local received = fixture.received
local owner_call = fixture.owner_call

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
end

return test.run_cases(define_tests)

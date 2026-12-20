-- MIT. Interactive delivery enters through the authenticated Session boundary.
local test = require("test")
local harness = require("harness")
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local resolution = require("resolution")
local registry = require("registry")
local process = require("process")
local channel = require("channel")
local json = require("json")
local session_tools = require("session_tools")
local protocol = require("protocol")
local hash = require("hash")
local WORKSPACE = string.rep("a", 32)
-- owner_text is the text Sessions types into the agent for a queued message:
-- the sender line naming its turn, then the message.
local function owner_text(turn: unknown, input: string, sender: string): string
    return "[Bee message #" .. assert(hash.sha256(tostring(turn))):sub(1, 12) .. " from " .. sender .. "]\n" .. input
end
-- reserved_turn is the turn the session's terminal is typed or started with.
local function reserved_turn(journal: harness.Client, session: unknown): unknown
    local described = harness.value(journal:call("session_describe", {session = session}))
    return (assert(bounds.object(described.active_turn))).turn
end

-- with_window_probes runs body with the window resume and type facades
-- replaced by probes that report to this test, then restores them.
local function with_window_probes(body: (resumed: process.Listener, typed: process.Listener, activity: process.Listener) -> ())
    local originals = {assert(registry.get("bee.harness.binding:present_restore")), assert(registry.get("bee.harness.binding:present_type")),
        assert(registry.get("bee.harness.binding:present_activity"))}
    local swap = assert(registry.snapshot()):changes()
    for probe, facade in pairs({resume_probe = "present_restore", type_probe = "present_type", activity_probe = "present_activity"}) do
        local entry = assert(registry.get("bee.tests.threads.sessions:" .. probe))
        entry.id = "bee.harness.binding:" .. facade
        swap:update(entry)
    end
    assert(swap:apply())
    local resumed = assert(process.listen("bee.test.resumed", {message = true}))
    local typed = assert(process.listen("bee.test.typed", {message = true}))
    local activity = assert(process.listen("bee.test.activity", {message = true}))
    assert(process.registry.register("bee.test.resume_probe"))
    local ok, failure = pcall(body, resumed, typed, activity)
    process.registry.unregister("bee.test.resume_probe", process.registry.LOCAL)
    process.unlisten(resumed)
    process.unlisten(typed)
    process.unlisten(activity)
    local restore = assert(registry.snapshot()):changes()
    for _, original in ipairs(originals) do restore:update(original) end
    assert(restore:apply())
    if not ok then error(tostring(failure)) end
end
-- received waits for one probe report.
local function received(listener: process.Listener): {[string]: unknown}?
    local event = channel.select({listener:case_receive()})
    if not event.ok then return nil end
    return assert(bounds.object(event.value:payload():data()))
end
local function owner_caller(): funcs.Executor
    local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
    return funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
        assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
end
local function owner_call(method: string, input: {[string]: unknown}): {[string]: unknown}
    local raw, err = owner_caller():call("bee.threads.sessions.binding:" .. method, input)
    if err then error(tostring(err)) end
    local reply = assert(bounds.object(raw))
    if reply.ok ~= true then error(method .. ": " .. tostring((assert(bounds.object(reply.error))).message)) end
    return assert(bounds.object(reply.value))
end
local function unfinished_window(journal: harness.Client, attempt: string): ({[string]: unknown}, {[string]: unknown}, {[string]: unknown})
    local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
        definition = "interactive-fixture", placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_exited"}}}))
    harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
    local work = harness.value(journal:call("work_send", {session = opened.session, input = "unfinished", operation_key = harness.key()}))
    local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
    harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = turn.input_digest,
        checkpoint = {attempt_id = attempt}, operation_key = harness.key()}))
    return opened, work, turn
end

local function define_tests()
    test.describe("Sessions owner control boundary", function()
        test.it("restores the admitted placement owner only after journal cancellation authorization", function()
            local journal = harness.principal("bee.application:" .. WORKSPACE .. ":execution-owner", {"bee.threads.security:sessions_owner"}, WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {
                owner_id = "bee.application:" .. WORKSPACE .. ":execution-owner", workspace_id = WORKSPACE,
                placement_methods = {reconcile = "bee.tests.threads.sessions:cancellation_owner_running", stop = "bee.tests.threads.sessions:cancellation_owner_stop"}}}))
            local work = harness.value(journal:call("work_send", {session = opened.session, input = "running", operation_key = harness.key()}))
            local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local pulled = harness.value(journal:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
            harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest,
                checkpoint = {attempt_id = "owner-fixture"}, operation_key = harness.key()}))
            local actor = assert(security.new_actor("person", {workspace_id = WORKSPACE}))
            local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
                assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))})
            local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:cancel", {work = work.work, operation_key = harness.key()})
            if err then error(tostring(err)) end
            test.is_true(assert(bounds.object(raw)).ok)
            local current = harness.value(journal:call("work_describe", {work = work.work}))
            test.is_nil(current.uncertainty)
            test.is_true(current.cancelling)
        end)
        test.it("accepts cancel, close and filtered list fields through the real owner", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {}}))
            local work = harness.value(journal:call("work_send", {session = opened.session, input = "queued", operation_key = harness.key()}))
            local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
            local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
                assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))})
            local function call(method: string, request: unknown): {[string]: unknown}
                local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:" .. method, request)
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if not reply.ok then error(tostring(reply.error and reply.error.message)) end
                return assert(bounds.object(reply.value))
            end
            local cancelled = call("cancel", {work = work.work, reason = "regression", expected_incarnation = 1, operation_key = harness.key()})
            test.eq(cancelled.effect, "cancel")
            test.eq(harness.value(journal:call("work_describe", {work = work.work})).result.state, "cancelled")
            local page = call("list", {filter = {workspace = WORKSPACE, activity = "idle"}})
            local found = false
            for _, row in ipairs(page.items) do if row.session == opened.session then found = true end end
            test.is_true(found)
            local schema = {type = "object", properties = {items = {type = "array", items = {type = "object", properties = {
                effective_limits = {type = "object"}}}}}}
            local valid, validation_error = json.validate_string(assert(json.encode(schema)), assert(json.encode(page)))
            if not valid then error(tostring(validation_error)) end
            local joined = call("join", {works = {work.work}, policy = "all_settled", operation_key = harness.key()})
            test.eq(joined.tag, "ready")
            test.eq(call("close", {session = opened.session, expected_incarnation = 1, operation_key = harness.key()}).effect, "close")
            test.eq(harness.value(journal:call("session_describe", {session = opened.session})).state, "closed")
        end)
    end)
    test.describe("Interactive Sessions", function()
        test.it("accepts a typed message through the gateway subject boundary and settles it with the agent's reply", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            local attempt = "attempt:" .. string.rep("a", 64)
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
            local work = harness.value(journal:call("work_send", {session = opened.session, input = "peer boundary message", operation_key = harness.key()}))
            local reserved = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local function hook(event: string, payload: {[string]: unknown}): {[string]: unknown}
                local raw, err = funcs.new():with_scope(security.new_scope({})):with_actor(assert(security.new_actor("gateway"))):call(
                    "bee.tests.threads.sessions:hook_boundary_probe", {binding = {binding_id = "binding-1", subject = opened.session,
                        action_id = "action:" .. string.rep("a", 64), attempt_id = attempt, thread_id = "thread:" .. string.rep("a", 64),
                        workspace_id = WORKSPACE, origin_view = {view_id = string.rep("a", 64), instance_id = string.rep("a", 64)}},
                        outcome = {event = event, event_id = harness.key()}, payload = payload})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if not reply.ok then error(tostring(reply.error)) end
                return reply
            end
            local accepted = hook("UserPromptSubmit", {prompt = owner_text(reserved.turn, "peer boundary message", "sessions-owner")})
            test.is_nil((assert(bounds.object(accepted.value))).hookSpecificOutput)
            test.eq(harness.value(journal:call("work_describe", {work = work.work})).phase, "accepted")
            hook("Stop", {last_assistant_message = "The boundary reply."})
            local settled = harness.value(journal:call("work_describe", {work = work.work}))
            test.eq(settled.phase, "settled")
            test.eq((assert(bounds.object((assert(bounds.object(settled.result))).value))).text, "The boundary reply.")
            for _, observation in ipairs({
                {name = "session_await", method = "await", input = {subject = work.work, timeout_ms = 0}},
                {name = "session_get", method = "get", input = {work = work.work}},
                {name = "session_join", method = "join", input = {works = {work.work}, policy = "all_settled", operation_key = harness.key(), timeout_ms = 0}}
            }) do
                local reply = owner_call(observation.method, observation.input)
                test.is_true(assert(json.encode(reply)):find('"usage":{}', 1, true) ~= nil, observation.name .. " usage must encode as an object")
                local valid, failure = json.validate_string(assert(json.encode(session_tools.OUTPUT_SCHEMAS[observation.name])), assert(json.encode({ok = true, value = reply})))
                test.is_true(valid, tostring(failure))
            end
        end)
        test.it("refuses work for a window session whose driver declares no turn-end hook and queues it for one that does", function()
            local journal = harness.session_owner(WORKSPACE)
            local function send(definition: string, provider: string): ({[string]: unknown}?, string?)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(),
                    route = {delivery = "hook", provider = provider, definition = definition}}))
                local raw, err = owner_caller():call("bee.threads.sessions.binding:send", {session = opened.session, input = "work", operation_key = harness.key()})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if reply.ok == true then return assert(bounds.object(reply.value)), nil end
                return nil, tostring((assert(bounds.object(reply.error))).message)
            end
            local receipt, refusal = send("bee.driver.pi.profiles:default_window", "pi")
            test.is_nil(receipt)
            test.contains(tostring(refusal), "This Pi session")
            test.contains(tostring(refusal), "can't receive work; choose an agent that can (")
            test.contains(tostring(refusal), "Claude")
            test.is_nil((tostring(refusal):find("Pi,", 1, true)))
            local queued = harness.value(journal:call("session_create", {operation_key = harness.key(),
                route = {delivery = "hook", provider = "pi", definition = "bee.driver.pi.profiles:default_window"}}))
            local work = harness.value(journal:call("work_send", {session = queued.session, input = "work", operation_key = harness.key()}))
            local raw, err = owner_caller():call("bee.threads.sessions.binding:await", {subject = work.work, timeout_ms = 0})
            if err then error(tostring(err)) end
            local awaited = assert(bounds.object(raw))
            test.eq(awaited.ok, false)
            test.contains(tostring((assert(bounds.object(awaited.error))).message), "can't receive work")
            local accepted, claude_refusal = send("bee.driver.claude.profiles:default_window", "claude")
            test.not_nil(accepted, tostring(claude_refusal))
            local listed = assert(bounds.object(owner_caller():call("bee.threads.sessions.binding:list", {})))
            local can: {[string]: boolean} = {}
            for _, raw_item in ipairs(assert(bounds.array(assert(bounds.object(listed.value)).items, 64))) do
                local item = assert(bounds.object(raw_item))
                if item.definition then can[tostring(item.definition)] = item.can_receive_work == true end
            end
            test.eq(can["bee.driver.pi.profiles:default_window"], false)
            test.eq(can["bee.driver.claude.profiles:default_window"], true)
        end)
        test.it("resumes the terminal of a session whose typed message waits after a restart", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "before-restart", operation_key = harness.key()}))
            harness.value(journal:call("work_send", {session = opened.session, input = "typed before the restart", operation_key = harness.key()}))
            harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local original = assert(registry.get("bee.harness.binding:present_restore"))
            local probe = assert(registry.get("bee.tests.threads.sessions:resume_probe"))
            probe.id = "bee.harness.binding:present_restore"
            local swap = assert(registry.snapshot()):changes()
            swap:update(probe)
            assert(swap:apply())
            local resumed = assert(process.listen("bee.test.resumed", {message = true}))
            assert(process.registry.register("bee.test.resume_probe"))
            local ok, failure = pcall(function()
                local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
                local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
                    assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))})
                local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:send",
                    {session = opened.session, input = "sent after the restart", operation_key = harness.key()})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if reply.ok ~= true then error("send: " .. tostring((assert(bounds.object(reply.error))).message)) end
                test.eq(assert(received(resumed), "resume observation closed").session, opened.session)
            end)
            process.registry.unregister("bee.test.resume_probe", process.registry.LOCAL)
            process.unlisten(resumed)
            local restore = assert(registry.snapshot()):changes()
            restore:update(original)
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end)
        test.it("keeps a message that waits for a gone terminal when the resumed terminal attaches", function()
            local definition = "bee.driver.claude.profiles:default_window"
            local resolved = resolution.resolve(definition, "window", WORKSPACE)
            local plan = assert(resolved)
            local thread = harness.thread(harness.principal("sessions-owner", harness.ALL, WORKSPACE), "resumed terminal")
            local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
            local caller = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
                assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
            local open_key = harness.key()
            local function attach(attempt: string): {[string]: unknown}
                local raw, err = caller:call("bee.threads.sessions.binding:attach", {definition = definition, thread_id = thread,
                    plan_digest = plan.plan_digest, attempt_id = attempt, origin_request_id = "origin-resumed", operation_key = open_key})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                test.is_true(reply.ok == true, tostring(reply.error and assert(bounds.object(reply.error)).message))
                return assert(bounds.object(reply.value))
            end
            local session = attach("attempt:before-restart").session
            local journal = harness.session_owner(WORKSPACE)
            local work = harness.value(journal:call("work_send", {session = session, input = "typed before the restart", operation_key = harness.key()}))
            local reserved = harness.value(journal:call("turn_reserve", {session = session, operation_key = harness.key()}))
            attach("attempt:after-restart")
            local stored = harness.value(journal:call("session_describe", {session = session}))
            local active = assert(bounds.object(stored.active_turn))
            test.eq(active.turn, reserved.turn)
            test.eq(active.phase, "reserved")
            test.is_nil(harness.value(journal:call("work_describe", {work = work.work})).uncertainty)
        end)
        test.it("lists sessions in pages that fit one reply value, each session exactly once", function()
            local workspace = string.rep("c", 32)
            local journal = harness.session_owner(workspace)
            local created: {[string]: boolean} = {}
            local reply = string.rep("r", 4096)
            for _ = 1, 20 do
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
                local work = harness.value(journal:call("work_send", {session = opened.session, input = "a long answer", operation_key = harness.key()}))
                local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
                local pulled = harness.value(journal:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
                harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest,
                    checkpoint = {attempt_id = "list-page"}, operation_key = harness.key()}))
                harness.value(journal:call("work_settle", {turn = turn.turn, claim = turn.claim, operation_key = harness.key(),
                    result = {state = "succeeded", schema = "bee:Text@1", value = {text = reply}}}))
                test.eq(harness.value(journal:call("work_describe", {work = work.work})).phase, "settled")
                created[tostring(opened.session)] = true
            end
            local actor = assert(security.new_actor("sessions-owner", {workspace_id = workspace}))
            local caller = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.threads.security:sessions_owner"))}))
            local seen: {[string]: boolean} = {}
            local listed, pages = 0, 0
            local cursor: unknown = nil
            repeat
                local raw, err = caller:call("bee.threads.sessions.binding:list", {filter = {workspace = workspace}, cursor = cursor})
                if err then error(tostring(err)) end
                local reply_value = assert(bounds.object(raw))
                test.is_true(reply_value.ok == true, tostring(reply_value.error and assert(bounds.object(reply_value.error)).message))
                local page = assert(bounds.object(reply_value.value))
                test.is_true(#assert(json.encode(page)) <= 65536)
                for _, item in ipairs(assert(bounds.array(page.items))) do
                    local session = tostring(assert(bounds.object(item)).session)
                    test.is_nil(seen[session])
                    seen[session] = true
                    if created[session] then listed = listed + 1 end
                end
                pages = pages + 1
                cursor = page.next
            until cursor == nil
            test.eq(listed, 20)
            test.is_true(pages > 1)
        end)
        test.it("keeps a message for a terminal whose agent has finished no turn queued, and types it once that agent ends its first turn", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "starting-terminal", operation_key = harness.key()}))
            local session_ref = assert(bounds.id(opened.session))
            with_window_probes(function(resumed: process.Listener, typed: process.Listener, activity: process.Listener)
                local sent = owner_call("send", {session = opened.session, input = "wait for the agent", operation_key = harness.key()})
                test.eq(assert(received(resumed)).session, opened.session)
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "queued")
                local actor = assert(security.new_actor(session_ref, {workspace_id = WORKSPACE}))
                local boundary = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))}))
                local function hook(event: string, input: string?, answer: string?)
                    local raw, err = boundary:call("bee.threads.sessions.binding:hook_boundary", {session = opened.session, event = event,
                        operation_key = harness.key(), attempt_id = "starting-terminal", input = input, answer = answer})
                    if err then error(tostring(err)) end
                    local reply = assert(bounds.object(raw))
                    if reply.ok ~= true then error(event .. ": " .. tostring((assert(bounds.object(reply.error))).message)) end
                end
                hook("UserPromptSubmit", "what the person typed first")
                hook("Stop", nil, "The first answer.")
                local delivered = assert(received(typed), "the queued message was not typed after the first turn")
                test.eq(delivered.text, owner_text(reserved_turn(journal, opened.session), "wait for the agent", "sessions-owner"))
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "reserved")
                hook("UserPromptSubmit", delivered.text)
                hook("Stop", nil, "The waited answer.")
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "settled")
                local reports: {string} = {}
                local _, barrier_error = funcs.call("bee.tests.threads.sessions:activity_probe", {session = opened.session, state = "barrier"})
                assert(not barrier_error, tostring(barrier_error))
                while true do
                    local report = assert(received(activity), "activity observation closed before barrier")
                    test.eq(report.session, opened.session)
                    if report.state == "barrier" then break end
                    reports[#reports + 1] = tostring(report.state)
                end
                test.eq(table.concat(reports, ","), "idle")
            end)
        end)
        test.it("carries a message of the session input bound in full through its queue, the terminal it is typed into and the agent's prompt hook", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "large-terminal", operation_key = harness.key()}))
            local session_ref = assert(bounds.id(opened.session))
            local row = '\t{"level":"info","msg":"a \\"quoted\\" log line"}\n'
            local large = string.rep(row, protocol.MAX_INPUT_BYTES // #row)
            large = large .. string.rep("x", protocol.MAX_INPUT_BYTES - #large)
            with_window_probes(function(resumed: process.Listener, typed: process.Listener, _: process.Listener)
                local sent = owner_call("send", {session = opened.session, input = large, operation_key = harness.key()})
                test.eq(assert(received(resumed)).session, opened.session)
                local actor = assert(security.new_actor(session_ref, {workspace_id = WORKSPACE}))
                local boundary = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))}))
                local function hook(event: string, input: string?, answer: string?)
                    local raw, err = boundary:call("bee.threads.sessions.binding:hook_boundary", {session = opened.session, event = event,
                        operation_key = harness.key(), attempt_id = "large-terminal", input = input, answer = answer})
                    if err then error(tostring(err)) end
                    local reply = assert(bounds.object(raw))
                    if reply.ok ~= true then error(event .. ": " .. tostring((assert(bounds.object(reply.error))).message)) end
                end
                hook("UserPromptSubmit", "first")
                hook("Stop", nil, "The first answer.")
                local delivered = assert(received(typed), "the large message was not typed")
                test.eq(delivered.text, owner_text(reserved_turn(journal, opened.session), large, "sessions-owner"))
                -- Claude submits a long paste wrapped as pasted content.
                hook("UserPromptSubmit", '\n\n<pasted_content id="a602">\n' .. delivered.text .. '\n</pasted_content id="a602">\n')
                hook("Stop", nil, "Read it all.")
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "settled")
            end)
        end)
        test.it("gives a starting terminal the message waiting for it as its prompt, the same message each time it asks", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude", definition = "interactive-fixture"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "fresh-terminal", operation_key = harness.key()}))
            local actor = assert(security.new_actor("window", {workspace_id = WORKSPACE}))
            local window = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
            local function launch_prompt(): {[string]: unknown}
                local raw, err = window:call("bee.threads.sessions.binding:launch_prompt", {session = opened.session})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if reply.ok ~= true then error("launch_prompt: " .. tostring((assert(bounds.object(reply.error))).message)) end
                return assert(bounds.object(reply.value))
            end
            test.is_nil(launch_prompt().prompt)
            local work = harness.value(journal:call("work_send", {session = opened.session, input = "start with this", operation_key = harness.key()}))
            local first = launch_prompt()
            test.eq(first.prompt, owner_text(reserved_turn(journal, opened.session), "start with this", "sessions-owner"))
            test.eq(harness.value(journal:call("work_describe", {work = work.work})).phase, "reserved")
            test.eq(launch_prompt().prompt, first.prompt)
        end)
        test.it("lets a window stop its agent only when no turn runs, nothing waits and the agent runs no work of its own", function()
            local journal = harness.principal("bee.application:" .. WORKSPACE .. ":idle-owner", {"bee.threads.security:sessions_owner"}, WORKSPACE)
            local actor = assert(security.new_actor("window", {workspace_id = WORKSPACE}))
            local window = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
            local function idle_check(session: unknown): boolean
                local raw, err = window:call("bee.threads.sessions.binding:idle_check", {session = session})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if reply.ok ~= true then error("idle_check: " .. tostring((assert(bounds.object(reply.error))).message)) end
                return (assert(bounds.object(reply.value))).stop == true
            end
            local function window_session(activity: string?): unknown
                local methods: {[string]: unknown} = {}
                if activity then methods.activity = "bee.tests.threads.sessions:interactive_" .. activity end
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                    definition = "interactive-fixture", placement_methods = methods, owner_id = "bee.application:" .. WORKSPACE .. ":idle-owner",
                    workspace_id = WORKSPACE}}))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "idle-terminal", operation_key = harness.key()}))
                return opened.session
            end
            local quiet = window_session("quiet")
            test.is_true(idle_check(quiet))
            harness.value(journal:call("work_send", {session = quiet, input = "a waiting message", operation_key = harness.key()}))
            test.is_false(idle_check(quiet))
            local reserved = harness.value(journal:call("turn_reserve", {session = quiet, operation_key = harness.key()}))
            test.not_nil(reserved.turn)
            test.is_false(idle_check(quiet))
            local input = harness.value(journal:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
            harness.value(journal:call("turn_accept", {turn = reserved.turn, claim = reserved.claim, input_digest = input.input_digest,
                checkpoint = {attempt_id = "idle-terminal"}, operation_key = harness.key()}))
            test.is_false(idle_check(quiet))
            test.is_false(idle_check(window_session("background")))
            test.is_false(idle_check(window_session(nil)))
        end)
        test.it("rejects an open key already used for another operation", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            local used = harness.key()
            harness.value(journal:call("work_send", {session = opened.session, input = "taken", operation_key = used}))
            local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
            local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
                assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))})
            local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:open", {spec = {
                definition = "bee.driver.claude.profiles:default_window"}, operation_key = used})
            if err then error(tostring(err)) end
            local reply = assert(bounds.object(raw))
            test.is_false(reply.ok)
            test.eq(reply.error.code, "CONFLICT")
        end)
        test.it("validates first-input overrides identically on open and run before admission", function()
            for _, method in ipairs({"open", "run"}) do
                local raw, err = owner_caller():call("bee.threads.sessions.binding:" .. method, {
                    spec = {definition = "bee.driver.claude.profiles:default_window", overrides = {input = string.rep("x", 16385)}},
                    operation_key = harness.key()})
                assert(not err, tostring(err))
                local reply = assert(bounds.object(raw))
                test.eq(reply.ok, false)
                test.eq(assert(bounds.object(reply.error)).code, "INVALID")
                test.contains(tostring(assert(bounds.object(reply.error)).message), "input must be bounded")
            end
        end)
        test.it("refuses an open that names a presentation, budgets, supervision or placement before launch admission", function()
            for _, extra in ipairs({{presentation = "window"}, {budgets = {turn = {tokens = 10}}}, {supervision = {quiet_period_ms = 1000}},
                {placement = {kind = "native", home = "private"}}}) do
                local spec: {[string]: unknown} = {definition = "bee.driver.claude.profiles:default_window"}
                for name, value in pairs(extra) do spec[name] = value end
                local raw, err = funcs.call("bee.threads.sessions.binding:open", {spec = spec, operation_key = harness.key()})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                test.is_false(reply.ok)
                test.eq(reply.error.code, "INVALID")
            end
        end)
        test.it("keeps idle window close pending until placement proves exit", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {
                delivery = "hook", provider = "claude", placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_running", stop = "bee.tests.threads.sessions:interactive_running"}}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "idle-live", operation_key = harness.key()}))
            local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
            local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")), assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))})
            local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:close", {session = opened.session, operation_key = harness.key()})
            if err then error(tostring(err)) end
            test.is_true(assert(bounds.object(raw)).ok)
            test.eq(harness.value(journal:call("session_describe", {session = opened.session})).state, "closing")
        end)
        test.it("closes an exited window with queued, reserved or accepted work without invoking an executor", function()
            for _, phase in ipairs({"queued", "reserved", "accepted"}) do
                local journal = harness.session_owner(WORKSPACE)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {
                    delivery = "hook", provider = "claude", placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_exited"}}}))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "interactive-lifecycle", operation_key = harness.key()}))
                local work = harness.value(journal:call("work_send", {session = opened.session, input = "queued", operation_key = harness.key()}))
                if phase ~= "queued" then
                    local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
                    if phase == "accepted" then
                        local pulled = harness.value(journal:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
                        harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest,
                            checkpoint = {attempt_id = "interactive-lifecycle"}, operation_key = harness.key()}))
                    end
                end
                local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
                local scope = security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")), assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))})
                local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:close", {session = opened.session, operation_key = harness.key()})
                if err then error(tostring(err)) end
                test.is_true(assert(bounds.object(raw)).ok)
                test.eq(harness.value(journal:call("session_describe", {session = opened.session})).state, "closed")
                test.eq(harness.value(journal:call("work_describe", {work = work.work})).result.state, "cancelled")
            end
        end)

        test.it("journals a native prompt as the current turn without repeating it as peer context", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "native-prompt", operation_key = harness.key()}))
            local session = assert(bounds.id(opened.session))
            local actor = assert(security.new_actor(session, {workspace_id = WORKSPACE}))
            local scope = security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))})
            local operation = harness.key()
            local function submit(): {[string]: unknown}
                local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:hook_boundary",
                    {session = session, event = "UserPromptSubmit", operation_key = operation, attempt_id = "native-prompt", input = "Run a shell command"})
                if err then error(tostring(err)) end
                return assert(bounds.object(raw))
            end
            local reply = submit()
            test.eq(reply.ok, true)
            test.eq(assert(bounds.object(reply.value)).additional_context, nil)
            local stored = harness.value(journal:call("session_describe", {session = session}))
            local active = assert(bounds.object(stored.active_turn))
            local pulled = harness.value(journal:call("turn_pull", {turn = active.turn, claim = active.claim}))
            test.eq(pulled.input, "Run a shell command")
            test.eq(submit().ok, true)
            local repeated = harness.value(journal:call("session_describe", {session = session}))
            test.eq(assert(bounds.object(repeated.active_turn)).turn, active.turn)
        end)
        test.it("suspends only a proved exited attachment and preserves unfinished Work as uncertain", function()
            for _, state in ipairs({"running", "exited"}) do
                local journal = harness.session_owner(WORKSPACE)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                    definition = "interactive-fixture", placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_" .. state}}}))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "interactive-lifecycle", operation_key = harness.key()}))
                local work = harness.value(journal:call("work_send", {session = opened.session, input = "unfinished", operation_key = harness.key()}))
                local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
                local pulled = harness.value(journal:call("turn_pull", {turn = turn.turn, claim = turn.claim}))
                harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = pulled.input_digest,
                    checkpoint = {attempt_id = "interactive-lifecycle"}, operation_key = harness.key()}))
                local actor = assert(security.new_actor("sessions-owner", {workspace_id = WORKSPACE}))
                local policies = {assert(security.policy("bee.threads.security:sessions_owner")), assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}
                local raw, err = funcs.new():with_actor(actor):with_scope(security.new_scope(policies)):call("bee.threads.sessions.binding:detach",
                    {session = opened.session, attempt_id = "interactive-lifecycle", operation_key = harness.key()})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                test.eq(reply.ok, state == "exited")
                local current = harness.value(journal:call("session_describe", {session = opened.session}))
                test.eq(current.state, state == "exited" and "suspended" or "active")
                local pending = harness.value(journal:call("work_describe", {work = work.work}))
                if state == "exited" then test.not_nil(pending.uncertainty) else test.is_nil(pending.uncertainty) end
            end
        end)
        test.it("delivers the message after an uncertain turn as the resumed agent's launch prompt", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened, interrupted = unfinished_window(journal, "interrupted-window")
            owner_call("detach", {session = opened.session, attempt_id = "interrupted-window", operation_key = harness.key()})
            test.eq(owner_call("await", {subject = interrupted.work, timeout_ms = 0}).tag, "uncertain")
            with_window_probes(function(resumed: process.Listener, _: process.Listener, _: process.Listener)
                local sent = owner_call("send", {session = opened.session, input = "continue with this", operation_key = harness.key()})
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "resumed-window", operation_key = harness.key()}))
                local launch = owner_call("launch_prompt", {session = opened.session})
                test.contains(launch.prompt, "continue with this")
                test.eq(assert(received(resumed)).session, opened.session)
                test.eq(launch.prompt, owner_text(reserved_turn(journal, opened.session), "continue with this", "sessions-owner"))
                test.eq(harness.value(journal:call("work_describe", {work = sent.work})).phase, "reserved")
                test.eq(harness.value(journal:call("work_describe", {work = interrupted.work})).phase, "settled")
                test.eq(harness.value(journal:call("session_describe", {session = opened.session})).activity, "working")
            end)
        end)
        test.it("settles an already uncertain turn on cancel once its owning attempt is proved exited", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened, work, turn = unfinished_window(journal, "exited-before-cancel")
            harness.value(journal:call("work_uncertain", {turn = turn.turn, claim = turn.claim, operation_key = harness.key(),
                evidence = {summary = "the old runtime did not prove a turn result", artifacts = {}}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "new-window", operation_key = harness.key()}))
            owner_call("cancel", {work = work.work, operation_key = harness.key()})
            local current = harness.value(journal:call("session_describe", {session = opened.session}))
            test.is_nil(current.active_turn)
            test.eq(current.state, "active")
            local settled = harness.value(journal:call("work_describe", {work = work.work}))
            test.eq(settled.phase, "settled")
            test.not_nil(settled.uncertainty)
        end)
        test.it("reports a suspended window's restore facts only to a host-granted caller", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                definition = "interactive-fixture", plan_digest = "plan-1", origin_request_id = "origin-1", operation_key = "window-open-1",
                saved_profile_id = "profile-1", saved_profile_revision = 2,
                placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_exited"}}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "attempt:origin-1", operation_key = harness.key()}))
            local actor = assert(security.new_actor("window-viewer", {workspace_id = WORKSPACE}))
            local granted = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
            local function restore(executor: funcs.Executor, session: unknown): {[string]: unknown}
                local raw, err = executor:call("bee.threads.sessions.binding:restore", {session = session})
                if err then error(tostring(err)) end
                return assert(bounds.object(raw))
            end
            local facts = restore(granted, opened.session)
            test.is_true(facts.ok == true, tostring(facts.error and assert(bounds.object(facts.error)).message))
            local value = assert(bounds.object(facts.value))
            local described = harness.value(journal:call("session_describe", {session = opened.session}))
            test.eq(value.session, opened.session)
            test.eq(value.definition_ref, "interactive-fixture")
            test.eq(value.plan_digest, "plan-1")
            test.eq(value.origin_request_id, "origin-1")
            test.eq(value.operation_key, "window-open-1")
            test.eq(value.previous_attempt_id, "attempt:origin-1")
            test.eq(value.thread_id, described.thread_ref)
            test.eq(value.saved_profile_id, "profile-1")
            test.eq(value.saved_profile_revision, 2)
            test.eq(value.owner_id, "sessions-owner", "the window reopens as the principal that owns its session")

            local denied = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:await_test_caller"))}))
            test.eq(assert(bounds.object(restore(denied, opened.session).error)).code, "DENIED")

            local headless = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {definition = "interactive-fixture"}}))
            test.eq(assert(bounds.object(restore(granted, headless.session).error)).code, "INVALID")
            local unrecorded = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                definition = "interactive-fixture", plan_digest = "plan-1"}}))
            harness.value(journal:call("session_attach", {session = unrecorded.session, attempt_id = "attempt:unrecorded", operation_key = harness.key()}))
            test.eq(assert(bounds.object(restore(granted, unrecorded.session).error)).code, "UNAVAILABLE")
        end)
        test.it("reports a session recorded with a v2 profile in the current profile schema", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                definition = "interactive-fixture", effective_profile = {schema_revision = "bee.agent-profile@2", name = "Recorded",
                    definition_ref = "interactive-fixture", driver_binding_ref = "bee.drivers.claude.binding:binding", provider = {}, bee = {mcp = {}},
                    presentation = "window", budgets = {turn = {tokens = 10}}, supervision = {quiet_period_ms = 1000}}}}))
            local described = owner_call("get", {session = opened.session})
            local snapshot = assert(bounds.object(described.value))
            local profile = assert(bounds.object(snapshot.effective_profile))
            test.eq(profile.schema_revision, "bee.agent-profile@3")
            test.eq(profile.name, "Recorded")
            test.is_nil(profile.presentation)
            test.is_nil(profile.budgets)
            test.is_nil(profile.supervision)
        end)
        test.it("accepts only the message typed for the reserved turn, returns the agent's reply and settles a message no terminal can take", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "interactive-one", operation_key = harness.key()}))
            local session_ref = assert(bounds.id(opened.session))
            local peer = harness.principal("bs:node:" .. WORKSPACE .. ":peer", {"bee.threads.security:sessions_owner"}, WORKSPACE)
            local first = harness.value(peer:call("work_send", {session = opened.session, input = "reply to this peer", operation_key = harness.key()}))
            local reserved = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            local policies = {assert(security.policy("bee.gateway.security:session_boundary_policy"))}
            local function boundary(actor_id: string, event: string, operation_key: string, attempt: string?, input: string?, answer: string?): {[string]: unknown}
                local actor = assert(security.new_actor(actor_id, {workspace_id = WORKSPACE}))
                local raw, err = funcs.new():with_actor(actor):with_scope(security.new_scope(policies)):call("bee.threads.sessions.binding:hook_boundary",
                    {session = opened.session, event = event, operation_key = operation_key, attempt_id = attempt or "interactive-one", input = input, answer = answer})
                if err then error(tostring(err)) end
                return assert(bounds.object(raw))
            end
            local typed = owner_text(reserved.turn, "reply to this peer", peer.id)
            test.is_false(boundary("forged", "UserPromptSubmit", harness.key(), nil, typed).ok)
            test.is_false(boundary(session_ref, "UserPromptSubmit", harness.key(), "stale-window", typed).ok)
            test.is_false(boundary(session_ref, "UserPromptSubmit", harness.key(), nil, nil, "an answer belongs to Stop").ok)
            local ignored = boundary(session_ref, "UserPromptSubmit", harness.key(), nil, "something the person typed")
            if not ignored.ok then error("ignored prompt: " .. tostring(ignored.error and (assert(bounds.object(ignored.error))).message)) end
            test.eq(harness.value(journal:call("work_describe", {work = first.work})).phase, "reserved")
            local accepted = boundary(session_ref, "UserPromptSubmit", harness.key(), nil, typed)
            if not accepted.ok then error("typed prompt: " .. tostring(accepted.error and (assert(bounds.object(accepted.error))).message)) end
            test.is_nil((assert(bounds.object(accepted.value))).additional_context)
            test.eq(harness.value(journal:call("work_describe", {work = first.work})).phase, "accepted")
            local second = harness.value(peer:call("work_send", {session = opened.session, input = "next message", operation_key = harness.key()}))
            test.eq(harness.value(journal:call("work_describe", {work = second.work})).phase, "queued")
            local stopped = boundary(session_ref, "Stop", harness.key(), nil, nil, "Here is my reply to the peer.")
            if not stopped.ok then error("stop: " .. tostring(stopped.error and (assert(bounds.object(stopped.error))).message)) end
            local settled = harness.value(journal:call("work_describe", {work = first.work}))
            test.eq(settled.phase, "settled")
            local result = assert(bounds.object(settled.result))
            test.eq(result.state, "succeeded")
            test.eq((assert(bounds.object(result.value))).text, "Here is my reply to the peer.")
            local undelivered = harness.value(journal:call("work_describe", {work = second.work}))
            test.eq(undelivered.phase, "settled")
            local failure = assert(bounds.object((assert(bounds.object(undelivered.result))).error))
            test.eq(failure.code, "UNDELIVERED")
        end)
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

            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude"}}))
            local sender_session = harness.value(journal:call("session_create", {operation_key = harness.key(), title = "Helper Agent", route = {delivery = "hook", provider = "claude"}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "send-refactor-attempt", operation_key = harness.key()}))
            local session_ref = assert(bounds.id(opened.session))
            -- Prime attempt_turn_ended so immediate send reserves + pulls + types.
            local actor = assert(security.new_actor(session_ref, {workspace_id = WORKSPACE}))
            local boundary = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))}))
            local function hook(event: string, input: string?, answer: string?)
                local raw, err = boundary:call("bee.threads.sessions.binding:hook_boundary", {session = opened.session, event = event,
                    operation_key = harness.key(), attempt_id = "send-refactor-attempt", input = input, answer = answer})
                if err then error(tostring(err)) end
                local reply = assert(bounds.object(raw))
                if reply.ok ~= true then error(event .. ": " .. tostring((assert(bounds.object(reply.error))).message)) end
            end
            hook("UserPromptSubmit", "warmup")
            hook("Stop", nil, "ready")

            local function with_type_probe(probe_name: string, body: (typed: process.Listener) -> ())
                local original = assert(registry.get("bee.harness.binding:present_type"))
                local entry = assert(registry.get("bee.tests.threads.sessions:" .. probe_name))
                entry.id = "bee.harness.binding:present_type"
                local swap = assert(registry.snapshot()):changes()
                swap:update(entry)
                assert(swap:apply())
                local typed = assert(process.listen("bee.test.typed", {message = true}))
                assert(process.registry.register("bee.test.resume_probe"))
                local ok, failure = pcall(body, typed)
                process.registry.unregister("bee.test.resume_probe", process.registry.LOCAL)
                process.unlisten(typed)
                local restore = assert(registry.snapshot()):changes()
                restore:update(original)
                assert(restore:apply())
                if not ok then error(tostring(failure)) end
            end

            -- 1. No DB write lock held during present_type; cross-session sender title resolved in-tx.
            local send_key = harness.key()
            local sender_caller = funcs.new():with_actor(assert(security.new_actor(assert(bounds.id(sender_session.session)), {workspace_id = WORKSPACE})))
                :with_scope(security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
                    assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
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
    end)
end
return test.run_cases(define_tests)

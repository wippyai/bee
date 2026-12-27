-- MIT. The production carrier process: real IO, no hooks. Its argument names
-- the attempt; the process reads what it runs, opens or resumes it, pumps
-- output into thread records, settles, closes, and returns the settlement.
local process = require("process")
local channel = require("channel")
local time = require("time")
local transport = require("transport")
local machine = require("machine")
local part_gateway = require("part_gateway")
local part_hints = require("part_hints")
local placement_protocol = require("placement_protocol")
local eventbus = require("events")
local commits = require("commits")
local bounds = require("bounds")
local seam = require("seam")
local gateway_hooks = require("gateway_hooks")
type Mode = "open" | "resume"
local REOPEN_FIRST_MS = 1000
local REOPEN_LAST_MS = 30000
local TOPIC_INPUT = "bee.carrier.input"
-- run drives one attempt; the test harness passes hooks, production none.
-- controller is the only process whose input requests are honoured.
local function drive(attempt_id: string, mode: Mode, controller: string?, after: ((string) -> ())?): {[string]: unknown}
    local io = transport.io(function(step: string)
        seam.call("bee.harness.service.carrier.step", {step = step, controller = controller})
        if after then after(step) end
    end)
    -- Subscriptions come first: the runner announces itself and may emit
    -- output the moment placement starts it.
    local function listen(topic: string): channel.Channel<process.Message>
        return assert(process.listen(topic, {message = true}))
    end
    local states, outputs, exits, acks = listen(placement_protocol.TOPIC_STARTED), listen(placement_protocol.TOPIC_OUTPUT), listen(placement_protocol.TOPIC_EXIT), listen(placement_protocol.TOPIC_ACK)
    local attached, statuses = listen(placement_protocol.TOPIC_ATTACHED), listen(placement_protocol.TOPIC_WRITE_STATUS)
    local inputs, permission_hooks, extension_hooks = listen(TOPIC_INPUT), listen("bee.carrier.permission.hook"), listen("bee.carrier.extension.hook")
    local runner_topics = {states, outputs, exits, acks, attached, statuses}
    local topics = {states, outputs, exits, acks, attached, statuses, inputs, permission_hooks, extension_hooks}
    local events = assert(process.events())
    -- A step that fails ends this carrier; the next one starts from the
    -- stored checkpoint.
    local function check(what: string, ok: boolean, err: string?)
        if not ok then error(what .. ": " .. tostring(err)) end
    end
    local spec, spec_error = machine.load(io, attempt_id)
    if not spec then error("load: " .. tostring(spec_error)) end
    local session: machine.Session?
    local open_error: string?
    if mode == "resume" then session, open_error = machine.resume(io, spec) else session, open_error = machine.open(io, spec) end
    if not session then error(mode .. ": " .. tostring(open_error)) end
    if session.runner then assert(process.monitor(session.runner)) end
    if mode == "resume" then check("reconcile writes", machine.reconcile_writes(io, session)) end
    local function advance(poll: boolean) check("permission", machine.advance_permissions(io, session, poll)) end
    advance(false)
    -- The owner is read again at the earliest instant a requested permission
    -- expires, and while no hint subscription is open, at a doubling delay
    -- until one is.
    local reopen_ms = REOPEN_FIRST_MS
    local function exchange_due(): integer?
        local at: integer? = nil
        for _, permission in ipairs(session.checkpoint.permissions) do
            local deadline = permission.deadline_ms
            if permission.phase == "requested" and deadline and (not at or deadline < at) then at = deadline end
        end
        if not session.checkpoint.hint_subscription then
            local reopen = io.now_ms() + reopen_ms
            if not at or reopen < at then at = reopen end
        end
        return at
    end
    -- Wakeup hints: a commit on the thread, announced by the Threads
    -- service, pages the approval-transition subscription. The carrier hears
    -- commits before it first pages, so a transition committed after any
    -- page wakes it.
    local hints = spec.exchange and assert(eventbus.subscribe(commits.system(spec.thread_id), commits.KIND)) or nil
    -- One coalesced refresh: page the hints, read the owner when a hint or
    -- the tick asks for it, then acknowledge the page.
    local function refresh(poll: boolean)
        local hinted, hints_error = part_hints.take_hints(io, session)
        check("hints", hints_error == nil, hints_error)
        if hinted or poll then advance(true) end
        check("hints", part_hints.acknowledge_hints(io, session))
        if poll and not session.checkpoint.hint_subscription and spec.exchange then part_hints.open_hints(io, session) end
    end
    if spec.exchange then
        local hints_error = part_hints.open_hints(io, session)
        check("hints", hints_error == nil, hints_error)
        refresh(true)
    end
    -- Hook intake: the gateway signals each hook it queues for this binding,
    -- and the queue is drained at start and on every signal; nothing it
    -- holds decides anything.
    local hook_signals = part_gateway.takes_hooks(session) and assert(eventbus.subscribe(gateway_hooks.signal(assert(session.checkpoint.gateway_binding)), gateway_hooks.QUEUED)) or nil
    local hook_queue = hook_signals and hook_signals:channel() or nil
    if hook_signals and io.after then io.after("hooks_subscribed") end
    local function drain_hooks()
        local _, hooks_error = part_gateway.drain_hooks(io, session)
        check("hooks", hooks_error == nil, hooks_error)
    end
    drain_hooks()
    -- Held permission hooks: the carrier answers each pending hook once, when
    -- its exchange writes the response or the attempt ends.
    type Held = {to: string, topic: string, event_id: string}
    local held: {Held} = {}
    local function answer_held()
        local waiting: {Held} = {}
        for _, hook in ipairs(held) do
            local line, err = part_gateway.permission_hook_response(io, session, hook.event_id)
            if line or err then
                process.send(hook.to, hook.topic, {ok = line ~= nil, value = line and {permission_response = line} or nil, error = err})
            else waiting[#waiting + 1] = hook end
        end
        held = waiting
    end
    local drain_elapsed = session.runner == nil
    local settlement: unknown = nil
    local queued: {{write_id: string, data: string}} = {}
    local function flush_queued()
        if not session.runner or session.placement_state == "starting" then return end
        local pending = queued
        queued = {}
        for _, item in ipairs(pending) do check("write", machine.write(io, session, item.write_id, item.data)) end
    end
    -- The declared session end runs once the outcome is decided and before
    -- the settlement records end the attempt: close stdin where the launch
    -- declared it, the cooperative stop as the fallback, the runner's kill
    -- after its grace. Any other live child is stopped after settlement.
    local ended = false
    local close_grace: Channel<time.Time>? = nil
    local function end_session(record: boolean)
        if ended then return end
        ended = true
        local ending, end_error = machine.end_session(io, session, record)
        check("end session", end_error == nil, end_error)
        if ending == "closed" and not session.exit then
            close_grace = time.after(tostring(spec.timeouts.stop_grace_ms) .. "ms")
        end
    end
    local function take_state(value: unknown)
        local hint = placement_protocol.decode_state_hint(value)
        if hint and hint.attempt_id == spec.attempt_id and hint.generation == session.epoch then
            check("startup state", machine.on_startup(io, session))
            flush_queued()
        end
    end
    local function take_output(sender: string, value: unknown)
        if session.placement_state == "starting" then check("startup state before output", machine.on_startup(io, session)) end
        local data = placement_protocol.decode_output(value)
        if data then check("output", machine.on_output(io, session, sender, data)) end
    end
    local function take_exit(sender: string, value: unknown)
        local data = placement_protocol.decode_exit(value)
        if data then machine.on_exit(io, session, sender, data) end
    end
    local function take_ack(sender: string, value: unknown)
        local data = placement_protocol.decode_input_ack(value)
        if data then check("write ack", machine.on_write_ack(io, session, sender, data)) end
    end
    local function take_attached(sender: string, value: unknown)
        local data = placement_protocol.decode_state_hint(value)
        if not data or not machine.on_attached(session, sender, data) then return end
        check("reconcile writes", machine.reconcile_writes(io, session))
        flush_queued()
        advance(false)
    end
    local function take_status(sender: string, value: unknown)
        local data = placement_protocol.decode_write_status(value)
        if data then check("write status", machine.on_write_status(io, session, sender, data)) end
    end
    -- reply_topic is where a hook's caller waits for its answer.
    local function reply_topic(value: unknown, kind: string): string?
        local data = bounds.object(value)
        local topic = data and bounds.text(data.reply_topic, 128)
        return topic and topic:match("^bee%.carrier%." .. kind .. "%.reply/[a-zA-Z0-9%-]+$")
    end
    local function take_permission_hook(sender: string, value: unknown)
        local data, topic = bounds.object(value), reply_topic(value, "permission")
        if not data or not topic then return end
        local answer, err = part_gateway.permission_hook(io, session, data)
        local event_id = bounds.id(data.event_id)
        if answer and answer.pending == true and event_id then held[#held + 1] = {to = sender, topic = topic, event_id = event_id}
        else process.send(sender, topic, {ok = answer ~= nil, value = answer and {permission_response = answer.permission_response} or nil, error = err}) end
    end
    local function take_extension_hook(sender: string, value: unknown)
        local topic = reply_topic(value, "extension")
        if not topic then return end
        local answer, err = part_gateway.extension_hook(io, session, value)
        process.send(sender, topic, {ok = answer ~= nil, value = answer, error = err})
    end
    local function take_input(sender: string, value: unknown)
        local data = bounds.object(value)
        if controller and sender == controller and data and type(data.write_id) == "string" and type(data.data) == "string" then
            queued[#queued + 1] = {write_id = data.write_id, data = data.data}
            flush_queued()
        end
    end
    while true do
        local cases = {events:case_receive()}
        for _, topic in ipairs(topics) do cases[#cases + 1] = topic:case_receive() end
        if close_grace then cases[#cases + 1] = close_grace:case_receive() end
        local wake: time.Timer? = nil
        local wake_channel: channel.Channel<time.Time>? = nil
        if hints then
            local due = exchange_due()
            if due then
                wake = assert(time.timer(tostring(math.max(1, due - io.now_ms())) .. "ms"))
                wake_channel = wake:channel()
                cases[#cases + 1] = wake_channel:case_receive()
            end
            cases[#cases + 1] = hints:channel():case_receive()
        end
        if hook_queue then cases[#cases + 1] = hook_queue:case_receive() end
        -- A supervised EXIT seals delivery; consume its queued messages before settlement.
        local selected
        if session.runner_ended or session.settled or (session.exit and not session.runner) then
            local remaining = {default = true}
            for _, topic in ipairs(runner_topics) do remaining[#remaining + 1] = topic:case_receive() end
            selected = channel.select(remaining)
            if selected.default then
                if session.placement_state == "starting" then
                    -- The startup owner publishes the refusal after it observes
                    -- runner EXIT. Await that state event before classifying it.
                    selected = channel.select(cases)
                else drain_elapsed = true end
            end
        else
            selected = channel.select(cases)
        end
        if wake then wake:stop() end
        if not selected.ok and not selected.default then break end
        local woken = "event"
        if wake_channel and selected.channel == wake_channel then woken = "deadline"
        elseif hints and selected.channel == hints:channel() then woken = "hint"
        elseif hook_queue and selected.channel == hook_queue then woken = "hook" end
        seam.call("bee.harness.service.carrier.wake", {controller = controller, reason = woken})
        if close_grace and selected.channel == close_grace then
            close_grace = nil
            local queued_exit = channel.select({exits:case_receive(), default = true})
            if not queued_exit.default and queued_exit.ok then take_exit(tostring(queued_exit.value:from()), queued_exit.value:payload():data()) end
            if not session.exit then
                local _, stop_error = machine.stop_session(io, session)
                check("stdin-close grace elapsed before exit", stop_error == nil, stop_error)
            end
        elseif woken == "deadline" then
            refresh(true)
            reopen_ms = session.checkpoint.hint_subscription and REOPEN_FIRST_MS or math.min(reopen_ms * 2, REOPEN_LAST_MS)
        elseif hints and woken == "hint" then
            -- Commits announced meanwhile are covered by this one page.
            local queued_commit = channel.select({hints:channel():case_receive(), default = true})
            while queued_commit.ok and not queued_commit.default do queued_commit = channel.select({hints:channel():case_receive(), default = true}) end
            refresh(false)
        elseif selected.channel == events then
            if selected.value.kind == process.event.CANCEL then break end
            if selected.value.kind == process.event.EXIT then machine.on_runner_exit(session, tostring(selected.value.from)) end
        elseif woken == "event" and not selected.default then
            local sender, value = tostring(selected.value:from()), selected.value:payload():data()
            if selected.channel == states then take_state(value)
            elseif selected.channel == outputs then take_output(sender, value)
            elseif selected.channel == exits then take_exit(sender, value)
            elseif selected.channel == acks then take_ack(sender, value)
            elseif selected.channel == attached then take_attached(sender, value)
            elseif selected.channel == statuses then take_status(sender, value)
            elseif selected.channel == inputs then take_input(sender, value)
            elseif selected.channel == permission_hooks then take_permission_hook(sender, value)
            elseif selected.channel == extension_hooks then take_extension_hook(sender, value) end
        end
        if woken ~= "deadline" and woken ~= "hint" then advance(false) end
        drain_hooks()
        answer_held()
        if not ended and not session.terminal then
            for _, permission in ipairs(session.checkpoint.permissions) do
                if permission.phase == "closed" then end_session(false); break end
            end
        end
        if spec.launch.session_end == "stdin_close" and not session.exit and session.runner and not ended and machine.ready_to_settle(session, drain_elapsed) then
            -- Every exchange is closed on record before input closes.
            local closed_all, close_error = machine.close_exchanges(io, session, drain_elapsed)
            check("close exchanges", close_error == nil, close_error)
            if closed_all then end_session(true) end
        end
        if session.runner ~= nil and not drain_elapsed and (not machine.drained(session) or not session.exit) then
            if not ended and machine.ready_to_settle(session, drain_elapsed) then end_session(false) end
        else
            local decision, settle_error = machine.settle(io, session, drain_elapsed)
            check("settle", settle_error == nil, settle_error)
            settlement = decision
            if decision then break end
        end
    end
    if settlement then end_session(false) end
    for _, hook in ipairs(held) do
        process.send(hook.to, hook.topic, {ok = false, error = "the attempt ended before the permission was answered"})
    end
    if session.runner then process.unmonitor(session.runner) end
    for _, topic in ipairs(topics) do process.unlisten(topic) end
    if hook_signals then hook_signals:close() end
    if hints then
        part_hints.close_hints(io, session)
        hints:close()
    end
    local attempt = machine.close(io, session)
    return {settlement = settlement, placement = attempt, epoch = session.epoch, revision = session.revision}
end
local function main(attempt_id: string, mode: string, controller: string?): {[string]: unknown}
    local chosen: Mode = "open"
    if mode == "resume" then chosen = "resume" end
    local name = transport.CARRIER .. attempt_id
    local registered, register_error = process.registry.register(name)
    if not registered then error("register carrier: " .. tostring(register_error)) end
    local ok, result = pcall(drive, attempt_id, chosen, controller, nil)
    local _, unregister_error = process.registry.unregister(name)
    if not ok then error(result) end
    if unregister_error then error("unregister carrier: " .. tostring(unregister_error)) end
    return result
end
return {main = main, run = drive}

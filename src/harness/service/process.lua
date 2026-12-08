-- MIT. The production carrier process: real IO, no hooks. Arguments name
-- the attempt and its request; the process plans, opens or resumes, pumps
-- output into thread records, settles, closes, and returns the settlement.
local process = require("process")
local channel = require("channel")
local time = require("time")
local funcs = require("funcs")
local uuid = require("uuid")
local machine = require("machine")
local part_gateway = require("part_gateway")
local placement_protocol = require("placement_protocol")
local eventbus = require("events")
local commits = require("commits")
local bounds = require("bounds")
local seam = require("seam")
local gateway_hooks = require("gateway_hooks")
type Mode = "open" | "resume"
local REOPEN_FIRST_MS = 1000
local REOPEN_LAST_MS = 30000
local function io_for(after: ((string) -> ())?, controller: string?): machine.IO
    return {
        call = function(target: string, request: unknown): (unknown, string?)
            local result, err = funcs.call(target, request)
            if err then return nil, tostring(err) end
            return result, nil
        end,
        send = function(pid: string, topic: string, payload: unknown)
            process.send(pid, topic, payload)
        end,
        self_pid = function(): string return process.pid() end,
        now_ms = function(): integer return math.floor(time.now():unix_nano() / 1000000) end,
        key = function(): string
            local id, err = uuid.v7()
            if err or not id then error("uuid: " .. tostring(err)) end
            return id
        end,
        after = function(step: string)
            seam.call("bee.harness.service.carrier.step", {step = step, controller = controller})
            if after then after(step) end
        end,
    }
end
local TOPIC_INPUT = "bee.carrier.input"
-- run drives one attempt; the test harness passes hooks, production none.
-- controller is the only process whose input requests are honoured.
local function drive(request: machine.Request, mode: Mode, controller: string?, after: ((string) -> ())?): {[string]: unknown}
    local io = io_for(after, controller)
    -- Subscriptions come first: the runner announces itself and may emit
    -- output the moment placement starts it.
    local outputs = assert(process.listen(placement_protocol.TOPIC_OUTPUT, {message = true}))
    local exits = assert(process.listen(placement_protocol.TOPIC_EXIT, {message = true}))
    local states = assert(process.listen(placement_protocol.TOPIC_STARTED, {message = true}))
    local acks = assert(process.listen(placement_protocol.TOPIC_ACK, {message = true}))
    local inputs = assert(process.listen(TOPIC_INPUT, {message = true}))
    local permission_hooks = assert(process.listen("bee.carrier.permission.hook", {message = true}))
    local extension_hooks = assert(process.listen("bee.carrier.extension.hook", {message = true}))
    local attached = assert(process.listen(placement_protocol.TOPIC_ATTACHED, {message = true}))
    local statuses = assert(process.listen(placement_protocol.TOPIC_WRITE_STATUS, {message = true}))
    local events = assert(process.events())
    local plan, plan_error = machine.plan(io, request)
    if not plan then error("plan: " .. tostring(plan_error)) end
    local session: machine.Session?
    local open_error: string?
    if mode == "resume" then session, open_error = machine.resume(io, plan) else session, open_error = machine.open(io, plan) end
    if not session then error(mode .. ": " .. tostring(open_error)) end
    if session.runner then assert(process.monitor(session.runner)) end
    if mode == "resume" then
        local reconciled, reconcile_error = machine.reconcile_writes(io, session)
        if not reconciled then error("reconcile writes: " .. tostring(reconcile_error)) end
    end
    local function advance(poll: boolean)
        local ok, err = machine.advance_permissions(io, session, poll)
        if not ok then error("permission: " .. tostring(err)) end
    end
    advance(false)
    local function now_ms(): integer return math.floor(time.now():unix_nano() / 1000000) end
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
            local reopen = now_ms() + reopen_ms
            if not at or reopen < at then at = reopen end
        end
        return at
    end
    -- Wakeup hints: a commit on the thread, announced by the Threads
    -- service, pages the approval-transition subscription. The carrier hears
    -- commits before it first pages, so a transition committed after any
    -- page wakes it.
    local hints = plan.exchange and assert(eventbus.subscribe(commits.system(request.thread_id), commits.KIND)) or nil
    -- One coalesced refresh: page the hints, read the owner when a hint or
    -- the tick asks for it, then acknowledge the page.
    local function refresh(poll: boolean)
        local hinted, hints_error = machine.take_hints(io, session)
        if hints_error then error("hints: " .. hints_error) end
        if hinted or poll then advance(true) end
        local _, acknowledgment_error = machine.acknowledge_hints(io, session)
        if acknowledgment_error then error("hints: " .. acknowledgment_error) end
        if poll and not session.checkpoint.hint_subscription and plan.exchange then machine.open_hints(io, session) end
    end
    if plan.exchange then
        local hints_error = machine.open_hints(io, session)
        if hints_error then error("hints: " .. tostring(hints_error)) end
        refresh(true)
    end
    -- Hook intake: the gateway signals each hook it queues for this binding,
    -- and the queue is drained at start and on every signal; nothing it
    -- holds decides anything.
    local hooking = plan.gateway ~= nil and #(plan.gateway).hooks > 0 and session.checkpoint.gateway_binding ~= nil
    local hook_signals = hooking and assert(eventbus.subscribe(gateway_hooks.signal(assert(session.checkpoint.gateway_binding)), gateway_hooks.QUEUED)) or nil
    local hook_queue = hook_signals and hook_signals:channel() or nil
    if hook_signals and io.after then io.after("hooks_subscribed") end
    local function drain_hooks()
        if not hooking then return end
        local drained = part_gateway.DRAIN_BOUND
        while drained >= part_gateway.DRAIN_BOUND do
            local hooks_error: string?
            drained, hooks_error = part_gateway.drain_hooks(io, session)
            if hooks_error then error("hooks: " .. tostring(hooks_error)) end
        end
    end
    drain_hooks()
    -- Held permission hooks: the carrier answers each pending hook once, when
    -- its exchange writes the response or the attempt ends.
    local held: {{to: string, topic: string, event_id: string}} = {}
    local function answer_held()
        local waiting: {{to: string, topic: string, event_id: string}} = {}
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
        for _, item in ipairs(pending) do
            local ok, err = machine.write(io, session, item.write_id, item.data)
            if not ok then error("write: " .. tostring(err)) end
        end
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
        if end_error then error("end session: " .. tostring(end_error)) end
        if ending == "closed" and not session.exit then
            close_grace = time.after(tostring(plan.policy.stop_grace_ms) .. "ms")
        end
    end
    while true do
        local cases = {states:case_receive(), outputs:case_receive(), exits:case_receive(), acks:case_receive(), inputs:case_receive(), attached:case_receive(), statuses:case_receive(), events:case_receive(), permission_hooks:case_receive(), extension_hooks:case_receive()}
        if close_grace then cases[#cases + 1] = close_grace:case_receive() end
        local wake: time.Timer? = nil
        local wake_channel: channel.Channel<time.Time>? = nil
        if hints then
            local due = exchange_due()
            if due then
                wake = assert(time.timer(tostring(math.max(1, due - now_ms())) .. "ms"))
                wake_channel = wake:channel()
                cases[#cases + 1] = wake_channel:case_receive()
            end
            cases[#cases + 1] = hints:channel():case_receive()
        end
        if hook_queue then cases[#cases + 1] = hook_queue:case_receive() end
        -- A supervised EXIT seals delivery; consume its queued messages before settlement.
        local selected
        if session.runner_ended or session.settled or (session.exit and not session.runner) then
            selected = channel.select({states:case_receive(), outputs:case_receive(), exits:case_receive(), acks:case_receive(),
                attached:case_receive(), statuses:case_receive(), default = true})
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
        if selected.channel == states then
            local message = selected.value
            local hint = placement_protocol.decode_state_hint(message:payload():data())
            if hint and hint.attempt_id == request.attempt_id and hint.generation == session.epoch then
                local ok, err = machine.on_startup(io, session)
                if not ok then error("startup state: " .. tostring(err)) end
                flush_queued()
            end
        elseif selected.channel == outputs then
            if session.placement_state == "starting" then
                local ok, err = machine.on_startup(io, session)
                if not ok then error("startup state before output: " .. tostring(err)) end
            end
            local message = selected.value
            local data = placement_protocol.decode_output(message:payload():data())
            if data then
                local ok, err = machine.on_output(io, session, tostring(message:from()), data)
                if not ok then error("output: " .. tostring(err)) end
            end
        elseif selected.channel == exits then
            local message = selected.value
            local data = placement_protocol.decode_exit(message:payload():data())
            if data then
                machine.on_exit(io, session, tostring(message:from()), data)
            end
        elseif selected.channel == acks then
            local message = selected.value
            local data = placement_protocol.decode_input_ack(message:payload():data())
            if data then
                local ok, err = machine.on_write_ack(io, session, tostring(message:from()), data)
                if not ok then error("write ack: " .. tostring(err)) end
            end
        elseif selected.channel == attached then
            local message = selected.value
            local data = message:payload():data()
            if machine.on_attached(session, tostring(message:from()), data) then
                local ok, err = machine.reconcile_writes(io, session)
                if not ok then error("reconcile writes: " .. tostring(err)) end
                flush_queued()
                advance(false)
            end
        elseif selected.channel == statuses then
            local message = selected.value
            local data = placement_protocol.decode_write_status(message:payload():data())
            if data then
                local ok, err = machine.on_write_status(io, session, tostring(message:from()), data)
                if not ok then error("write status: " .. tostring(err)) end
            end
        elseif selected.channel == permission_hooks then
            local message = selected.value
            local data = bounds.object(message:payload():data())
            local topic = data and bounds.text(data.reply_topic, 128)
            if topic and topic:match("^bee%.carrier%.permission%.reply/[a-zA-Z0-9%-]+$") then
                local answer, err = part_gateway.permission_hook(io, session, data)
                local event_id = data and bounds.id(data.event_id)
                if answer and answer.pending == true and event_id then
                    held[#held + 1] = {to = tostring(message:from()), topic = topic, event_id = event_id}
                else
                    process.send(tostring(message:from()), topic, {ok = answer ~= nil,
                        value = answer and {permission_response = answer.permission_response} or nil, error = err})
                end
            end
        elseif selected.channel == extension_hooks then
            local message = selected.value
            local data = bounds.object(message:payload():data())
            local topic = data and bounds.text(data.reply_topic, 128)
            if topic and topic:match("^bee%.carrier%.extension%.reply/[a-zA-Z0-9%-]+$") then
                local answer, err = part_gateway.extension_hook(io, session, data)
                process.send(tostring(message:from()), topic, {ok = answer ~= nil, value = answer, error = err})
            end
        elseif selected.channel == inputs then
            local message = selected.value
            local data = message:payload():data()
            if controller and tostring(message:from()) == controller and type(data) == "table" and type(data.write_id) == "string" and type(data.data) == "string" then
                queued[#queued + 1] = {write_id = data.write_id, data = data.data}
                flush_queued()
            end
        elseif close_grace and selected.channel == close_grace then
            close_grace = nil
            local queued_exit = channel.select({exits:case_receive(), default = true})
            if not queued_exit.default and queued_exit.ok then
                local message = queued_exit.value
                local data = placement_protocol.decode_exit(message:payload():data())
                if data then machine.on_exit(io, session, tostring(message:from()), data) end
            end
            if not session.exit then
                local _, stop_error = machine.stop_session(io, session)
                if stop_error then error("stdin-close grace elapsed before exit: " .. tostring(stop_error)) end
            end
        elseif wake_channel and selected.channel == wake_channel then
            refresh(true)
            reopen_ms = session.checkpoint.hint_subscription and REOPEN_FIRST_MS or math.min(reopen_ms * 2, REOPEN_LAST_MS)
        elseif hints and selected.channel == hints:channel() then
            -- Commits announced meanwhile are covered by this one page.
            local queued_commit = channel.select({hints:channel():case_receive(), default = true})
            while queued_commit.ok and not queued_commit.default do queued_commit = channel.select({hints:channel():case_receive(), default = true}) end
            refresh(false)
        elseif selected.channel == events then
            if selected.value.kind == process.event.CANCEL then break end
            if selected.value.kind == process.event.EXIT then machine.on_runner_exit(session, tostring(selected.value.from)) end
        end
        if not (wake_channel and selected.channel == wake_channel) and not (hints and selected.channel == hints:channel()) then advance(false) end
        drain_hooks()
        answer_held()
        if not ended and not session.terminal then
            for _, permission in ipairs(session.checkpoint.permissions) do
                if permission.phase == "closed" then end_session(false); break end
            end
        end
        if plan.launch.session_end == "stdin_close" and not session.exit and session.runner and not ended and machine.ready_to_settle(session, drain_elapsed) then
            -- Every exchange is closed on record before input closes.
            local closed_all, close_error = machine.close_exchanges(io, session, drain_elapsed)
            if close_error then error("close exchanges: " .. tostring(close_error)) end
            if closed_all then end_session(true) end
        end
        local decision: unknown = nil
        local settle_error: string? = nil
        local output_pending = session.runner ~= nil and not drain_elapsed
            and (not machine.drained(session) or not session.exit)
        if output_pending then
            if not ended and machine.ready_to_settle(session, drain_elapsed) then end_session(false) end
        else
            decision, settle_error = machine.settle(io, session, drain_elapsed)
        end
        if settle_error then error("settle: " .. tostring(settle_error)) end
        if decision then
            settlement = decision
            break
        end
    end
    if settlement then end_session(false) end
    for _, hook in ipairs(held) do
        process.send(hook.to, hook.topic, {ok = false, error = "the attempt ended before the permission was answered"})
    end
    if session.runner then process.unmonitor(session.runner) end
    process.unlisten(outputs)
    process.unlisten(exits)
    process.unlisten(acks)
    process.unlisten(inputs)
    process.unlisten(permission_hooks)
    process.unlisten(extension_hooks)
    process.unlisten(attached)
    process.unlisten(statuses)
    if hook_signals then hook_signals:close() end
    if hints then
        machine.close_hints(io, session)
        hints:close()
    end
    process.unlisten(states)
    local attempt = machine.close(io, session)
    return {settlement = settlement, placement = attempt, epoch = session.epoch, revision = session.revision}
end
local function run(request: machine.Request, mode: Mode, controller: string?, after: ((string) -> ())?): {[string]: unknown}
    return drive(request, mode, controller, after)
end
local function main(request: machine.Request, mode: string, controller: string?): {[string]: unknown}
    local chosen: Mode = "open"
    if mode == "resume" then chosen = "resume" end
    local name = machine.CARRIER_REGISTRY_PREFIX .. request.attempt_id
    local registered, register_error = process.registry.register(name)
    if not registered then error("register carrier: " .. tostring(register_error)) end
    local ok, result = pcall(run, request, chosen, controller, nil)
    local _, unregister_error = process.registry.unregister(name)
    if not ok then error(result) end
    if unregister_error then error("unregister carrier: " .. tostring(unregister_error)) end
    return result
end
return {main = main, run = run}

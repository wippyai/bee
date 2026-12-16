-- MIT. An ordinary installed app that tries the node owner's operations with
-- nothing but the messaging every app holds: it resolves this node's Hive
-- supervisor by its local name, sends it the operation the test asks for and
-- reports the reply. On a viewport it is handed, it reads the rows and either
-- sends a key or plays a script of keys, each after the screen shows its
-- text, and reports what the runtime allowed. Asked to spawn, it starts
-- another process of its own entry on the host named and reports whether
-- that was allowed; asked to dispatch, it calls the Hive dispatch function
-- itself; asked to forward, it hands the node owner an operation as if the
-- supervisor had; asked to demand, it sends the supervisor a demand signal
-- and reports any reply. A request naming its own reply topic waits on that
-- topic.
local process = require("process")
local channel = require("channel")
local tty = require("tty")
local time = require("time")
local funcs = require("funcs")

local CALL = "bee.hive.call"
local REPLY = "bee.tests.hostile.reply"

type Step = {wait: string, key_type: string, key: string?}
type Request = {op: string, args: {[string]: unknown}, key: string?, script: {Step}?, reply_topic: string?}

local function hive(op: string, args: {[string]: unknown}, replies: channel.Channel<process.Message>, topic: string): {[string]: unknown}
    local supervisor = process.registry.lookup("bee.hive.supervisor", process.registry.LOCAL)
    if not supervisor then return {sent = false, error = "no supervisor"} end
    local sent, send_error = process.send(tostring(supervisor), CALL, {op = op, args = args, reply_topic = topic, ttl = 5000000000})
    if not sent then return {sent = false, error = tostring(send_error)} end
    local selected = channel.select({replies:case_receive(), time.after("2s"):case_receive()})
    if selected.channel ~= replies then return {sent = true, ok = false, error = "no reply"} end
    local message = selected.value :: process.Message
    local data: unknown = message:payload():data()
    if type(data) ~= "table" then return {sent = true, error = "malformed reply"} end
    return {sent = true, ok = data.ok == true, value = data.value, error = data.error}
end

local function use_viewport(ref: string, key: string?, script: {Step}?): {[string]: unknown}
    local view, attach_error = tty.attach(ref)
    if not view then return {attached = false, error = tostring(attach_error)} end
    local report: {[string]: unknown} = {attached = true}
    local snapshot = view:snapshot()
    report.rows = snapshot and table.concat(snapshot.rows, "\n") or nil
    if key then
        local sent, send_error = view:send({type = "key", action = "press", key_type = "runes", key = key})
        report.input = sent == true
        report.input_error = send_error and tostring(send_error) or nil
    end
    if script then
        assert(view:resize(120, 40))
        local updates = assert(view:updates())
        local played = 0
        for _, step in ipairs(script) do
            local deadline = time.after("10s")
            local shown = false
            while not shown do
                local current = view:snapshot()
                shown = current ~= nil and tty.text.plain(table.concat(current.rows, "\n")):find(step.wait, 1, true) ~= nil
                if not shown then
                    local selected = channel.select({updates:case_receive(), deadline:case_receive()})
                    if selected.channel == deadline then break end
                end
            end
            if not shown then report.stalled = step.wait; break end
            assert(view:send({type = "key", action = "press", key_type = step.key_type, key = step.key or ""}))
            played = played + 1
        end
        report.played = played
        local last = view:snapshot()
        report.rows = last and tty.text.plain(table.concat(last.rows, "\n")) or nil
    end
    view:close()
    return report
end

local function main()
    local requests = assert(process.listen("bee.tests.hostile.run", {message = true}))
    local replies = assert(process.listen(REPLY, {message = true}))
    local lifecycle = assert(process.events())
    local surface: tty.Surface? = nil
    if tty.start() then
        surface = assert(tty.surface({}))
        surface:present({"hostile"})
    end
    while true do
        local selected = channel.select({requests:case_receive(), lifecycle:case_receive()})
        if not selected.ok then break end
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
        else
            local message = selected.value :: process.Message
            local request = message:payload():data() :: Request
            local report: {[string]: unknown}
            if request.op == "spawn" then
                local host = type(request.args.host) == "string" and request.args.host or "bee:workers"
                local pid, spawn_error = process.spawn("bee.tests.node:hostile_app", host)
                report = {sent = true, ok = pid ~= nil, value = {pid = pid and tostring(pid) or nil}, error = spawn_error and tostring(spawn_error) or nil}
            elseif request.op == "forward" then
                local owner = process.registry.lookup("bee.node", process.registry.LOCAL)
                local sent = owner and process.send(tostring(owner), "bee.hive.forward", {op = "list", args = {}, caller = tostring(process.pid()),
                    reply_topic = REPLY, expires = 0})
                if not sent then report = {sent = false, error = "owner unreachable"}
                else
                    local selected = channel.select({replies:case_receive(), time.after("2s"):case_receive()})
                    report = {sent = true, ok = selected.channel == replies, error = selected.channel ~= replies and "no reply" or nil}
                end
            elseif request.op == "demand" then
                local supervisor = process.registry.lookup("bee.hive.supervisor", process.registry.LOCAL)
                local signal = request.args
                local value = type(signal.value) == "table" and signal.value or {}
                if type(value.hive) == "table" then
                    value.hive.caller = tostring(process.pid())
                    value.hive.reply_topic = REPLY
                end
                local sent = supervisor and process.send(tostring(supervisor), "bee.process.demand", signal)
                if not sent then report = {sent = false, error = "supervisor unreachable"}
                else
                    local selected = channel.select({replies:case_receive(), time.after("2s"):case_receive()})
                    local data: unknown = selected.channel == replies and (selected.value :: process.Message):payload():data() or nil
                    report = {sent = true, ok = selected.channel == replies, value = data,
                        error = selected.channel ~= replies and "no reply" or nil}
                end
            elseif request.op == "dispatch" then
                local raw, call_error = funcs.call("bee.hive.binding:dispatch", request.args)
                local result = type(raw) == "table" and raw or {}
                report = {sent = true, ok = call_error == nil and result.ok == true, value = raw,
                    error = call_error and tostring(call_error) or (result.error and tostring(result.error)) or nil}
            elseif request.reply_topic then
                local own = assert(process.listen(request.reply_topic, {message = true}))
                report = hive(request.op, request.args, own, request.reply_topic)
                process.unlisten(own)
            else
                report = hive(request.op, request.args, replies, REPLY)
            end
            local value = report.value
            if request.op == "node.attach" and report.ok and type(value) == "table" and type(value.ref) == "string" then
                report.viewport = use_viewport(value.ref, request.key, request.script)
            end
            process.send(tostring(message:from()), "bee.tests.hostile.report", report)
        end
    end
    if surface then
        surface:close()
        tty.stop()
    end
end

return {main = main}

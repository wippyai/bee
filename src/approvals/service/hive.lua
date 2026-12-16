-- MIT. This node's approvals route: the approvals operations and watches
-- another node's supervisor relays, served as that node's peer.
local worker = require("worker")
local process = require("process")
local channel = require("channel")
local system = require("system")
local env = require("env")
local logger = require("logger")
local events = require("events")
local bounds = require("bounds")
local protocol = require("protocol")
local peer = require("peer")

local NAME = "bee.approvals"
local ATTENTION = "bee.attention"

local idle = worker.idle

local function main()
    if env.get("bee:role") == "client" then return idle() end
    local node = assert(system.node.id())
    local registered, register_error = process.registry.register(NAME)
    if not registered then error("register approvals service: " .. tostring(register_error)) end
    local requests = assert(process.listen(protocol.FORWARD, {message = true}))
    local lifecycle = assert(process.events())
    local attention = assert(events.subscribe(ATTENTION))
    local announced_changes = attention:channel()
    local watchers = peer.watchers(node)
    local announced, announce_error = protocol.ready(NAME)
    if not announced then logger:warn("Hive supervisor not told the approvals service is ready", {error = announce_error}) end
    logger:info("Approvals hive ready", {node = node})
    while true do
        local selected = channel.select({lifecycle:case_receive(), requests:case_receive(), announced_changes:case_receive()})
        if selected.channel == lifecycle then
            if not selected.ok or selected.value.kind == process.event.CANCEL then attention:close(); return end
            if selected.value.kind == process.event.EXIT or selected.value.kind == process.event.MONITOR_DOWN then watchers.forget(tostring(selected.value.from)) end
        elseif selected.channel == announced_changes then
            if not selected.ok then return end
            local workspace = bounds.id(selected.value.path)
            if workspace then watchers.changed(workspace) end
        elseif selected.channel == requests then
            if not selected.ok then return end
            local message = selected.value
            local request = protocol.forwarded(tostring(message:from()), message:payload():data())
            if request and request.op == "watch" then
                local handled, outcome = pcall(watchers.watch, request)
                if not handled then outcome = protocol.fail("watch failed: " .. tostring(outcome)) end
                process.send(request.caller, request.reply_topic, outcome)
            elseif request then
                local handled, outcome = pcall(peer.serve, request)
                if not handled then
                    logger:error("Approvals forwarded operation failed", {error = tostring(outcome)})
                    outcome = protocol.fail("forward failed: " .. tostring(outcome))
                end
                process.send(request.caller, request.reply_topic, outcome)
            end
        end
    end
end

return {main = main}

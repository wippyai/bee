-- SPDX-License-Identifier: MIT
local process = require("process")
local channel = require("channel")
local time = require("time")
local cdc = require("cdc")
local events = require("events")
local env = require("env")
local system = require("system")
local node_client = require("node_client")
local protocol = require("protocol")
local bounds = require("bounds")
local external = require("external")
local demand = require("demand")
local task = require("task")
local effects = require("effects")
local seam = require("seam")
local logger = require("logger")
local NAME = "bee.gateway.external"
-- The approval owner announces every committed change of a request here.
local ATTENTION = "bee.attention"
type Waiting = {request: protocol.Forwarded, client: string}
local function main()
    if env.get("bee:role") == "client" then return end
    assert(process.registry.register(NAME))
    local requests = assert(process.listen(protocol.FORWARD, {message = true}))
    local lifecycle = assert(process.events())
    local function follow()
        local opened = assert(cdc.stream("bee:changes", {tables = {"bee_gateway_bindings"}, ops = {"update"}}))
        return opened, assert(opened:channel())
    end
    local stream, changes = follow()
    local attention = assert(events.subscribe(ATTENTION))
    local waiting: {Waiting} = {}
    local callers: {[string]: boolean} = {}
    local demanded = assert(process.listen(demand.WAKE, {message = true}))
    local function drain(kind: "installation" | "publication"): boolean
        if seam.call("bee.gateway.service.external.drain_disabled", {kind = kind}) == true then return true end
        return effects.drain(kind)
    end
    local installation = task.new("gateway installation", function(): boolean return drain("installation") end)
    local publication = task.new("gateway publication", function(): boolean return drain("publication") end)
    local generation = 0
    demand.ready(NAME)
    local announced, announce_error = protocol.ready(NAME)
    if not announced then logger:warn("Hive supervisor not told the external pairing service is ready", {error = announce_error}) end
    local function finish(item: Waiting): boolean
        if protocol.expired(item.request.expires) then
            process.send(item.request.caller, item.request.reply_topic, protocol.fail("Pairing wait expires; connect again"))
            return true
        end
        local reply = external.complete(item.client, item.request.caller)
        local value = bounds.object(reply.value)
        if reply.ok and value and (value.status == "pending" or value.status == "approved") then return false end
        process.send(item.request.caller, item.request.reply_topic, protocol.ok(reply))
        return true
    end
    local function handle(request: protocol.Forwarded)
        if request.op == "connect" then
            local workspaces, workspace_error = node_client.call(assert(system.node.id()), "workspaces", {})
            local requested = bounds.id(request.args.workspace_id)
            local target: node_client.Workspace? = nil
            if workspaces and requested then
                for _, item in ipairs(node_client.workspaces(workspaces.workspaces)) do
                    if item.id == requested then target = item; break end
                end
            end
            local reply: external.Reply
            if not target then
                reply = {ok = false, value = nil, error = {code = "DENIED", message = workspace_error or "Pairing requires an exact workspace registered on this node"}}
            else
                reply = external.request({name = request.args.name, workspace_id = target.id, caller = request.caller,
                    workspace_path = target.path ~= "" and target.path or nil})
            end
            process.send(request.caller, request.reply_topic, protocol.ok(reply))
        elseif request.op == "wait" then
            local id = bounds.id(request.args.client_id)
            if not id or #waiting >= 32 then
                process.send(request.caller, request.reply_topic, protocol.fail("Pairing wait is invalid or full"))
            else
                local item = {request = request, client = id}
                if not finish(item) then
                    if callers[request.caller] or process.monitor(request.caller) then
                        callers[request.caller] = true
                        waiting[#waiting + 1] = item
                    end
                end
            end
        else
            process.send(request.caller, request.reply_topic, protocol.fail("Unknown MCP pairing operation"))
        end
    end
    while true do
        task.advance(installation)
        task.advance(publication)
        if #waiting == 0 and task.quiet(installation) and task.quiet(publication) then demand.quiet(NAME, generation) end
        local cases = {lifecycle:case_receive(), requests:case_receive(), changes:case_receive(), attention:channel():case_receive(), demanded:case_receive(),
            installation.completed:case_receive(), publication.completed:case_receive()}
        local install_retry = task.deadline(installation)
        local publish_retry = task.deadline(publication)
        if install_retry then cases[#cases + 1] = install_retry:case_receive() end
        if publish_retry then cases[#cases + 1] = publish_retry:case_receive() end
        local earliest: integer? = nil
        for _, item in ipairs(waiting) do
            if item.request.expires ~= 0 and (not earliest or item.request.expires < earliest) then earliest = item.request.expires end
        end
        if earliest then
            local deadline = time.after(tostring(math.max(1, math.floor((earliest - time.now():unix_nano()) / 1000000))) .. "ms")
            cases[#cases + 1] = deadline:case_receive()
        end
        local selected = channel.select(cases)
        -- A stream ends when more changes pile up than it holds. It opens
        -- again before what it left is read below.
        if selected.channel == changes and (not selected.ok or type(selected.value) ~= "table") then
            stream:close(); stream, changes = follow()
        elseif selected.channel == attention:channel() and not selected.ok then
            attention:close(); attention = assert(events.subscribe(ATTENTION))
        elseif not selected.ok then return end
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then return end
            if selected.value.kind == process.event.EXIT or selected.value.kind == process.event.MONITOR_DOWN then
                local remaining: {Waiting} = {}
                for _, item in ipairs(waiting) do
                    if item.request.caller ~= tostring(selected.value.from) then remaining[#remaining + 1] = item end
                end
                waiting = remaining
                callers[tostring(selected.value.from)] = nil
            end
        elseif selected.channel == installation.completed then task.finish(installation, selected.value == true)
        elseif selected.channel == publication.completed then task.finish(publication, selected.value == true)
        elseif selected.channel == demanded then
            local message = selected.value
            local supervisor = process.registry.lookup(demand.SUPERVISOR, process.registry.LOCAL)
            local envelope = bounds.object(message:payload():data())
            if supervisor and tostring(message:from()) == tostring(supervisor) and envelope and type(envelope.generation) == "number" then
                generation = math.floor(envelope.generation)
                task.wake(installation); task.wake(publication)
                for _, raw in ipairs(bounds.array(envelope.requests, 64) or {}) do
                    local request = bounds.object(raw)
                    local forwarded = request and protocol.forwarded(tostring(supervisor), request.hive)
                    if forwarded then handle(forwarded) end
                end
            end
        elseif selected.channel == requests then
            local message = selected.value
            local request = protocol.forwarded(tostring(message:from()), message:payload():data())
            if request then handle(request) end
        else
            local remaining: {Waiting} = {}
            local pending: {[string]: boolean} = {}
            for _, item in ipairs(waiting) do
                if not finish(item) then remaining[#remaining + 1] = item; pending[item.request.caller] = true end
            end
            for caller in pairs(callers) do if not pending[caller] then process.unmonitor(caller) end end
            callers, waiting = pending, remaining
        end
    end
end
return {main = main}

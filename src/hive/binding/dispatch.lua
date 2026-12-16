-- MIT. The one way an operation reaches a Hive supervisor. It runs in the
-- caller's security context: the caller must hold the action the operation's
-- route declares for it, on the target node, or the operation is refused here
-- and never reaches the supervisor. This node's supervisor accepts local operations
-- only from this function and relays an operation for another node to that
-- node's supervisor. caller is the PID the reply and any events go to.
local process = require("process")
local security = require("security")
local funcs = require("funcs")
local bounds = require("bounds")
local protocol = require("protocol")

type Result = {ok: boolean, error: string?}

local ROUTE = "bee.hive.binding:route"

local function refuse(message: string): Result
    return {ok = false, error = message}
end

local function dispatch(raw: unknown): Result
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"node", "op", "args", "caller", "reply_topic", "ttl", "deadline_ns"}) then
        return refuse("Hive operation is malformed")
    end
    local node, op, caller = bounds.id(request.node), bounds.line(request.op, 96), bounds.line(request.caller, 256)
    local topic, args = bounds.line(request.reply_topic, 160), bounds.object(request.args)
    local ttl, deadline = math.tointeger(request.ttl), math.tointeger(request.deadline_ns)
    if not node or not op or not caller or not topic or not args or not ttl or not deadline or not protocol.node_of(caller) then
        return refuse("Hive operation is malformed")
    end
    local raw, route_error = funcs.call(ROUTE, {op = op})
    if route_error then return refuse("route of " .. op .. ": " .. tostring(route_error)) end
    local guarded = bounds.object(raw)
    local action = guarded and bounds.line(guarded.action, 128)
    if not action then return refuse(guarded and tostring(guarded.error) or "route of " .. op .. " is malformed") end
    if not security.can(action, node) then return refuse("not permitted: " .. op) end
    local supervisor, lookup_error = process.registry.lookup(protocol.SUPERVISOR, process.registry.LOCAL)
    if not supervisor then return refuse("this node's supervisor is not running: " .. tostring(lookup_error)) end
    local sent, send_error = process.send(tostring(supervisor), protocol.CALL, {node = node, op = op, args = args, caller = caller,
        reply_topic = topic, ttl = ttl, deadline_ns = deadline})
    if not sent then return refuse("send to the supervisor: " .. tostring(send_error)) end
    return {ok = true, error = nil}
end

return {dispatch = dispatch}

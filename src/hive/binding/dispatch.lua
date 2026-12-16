-- MIT. The one way an operation reaches a Hive supervisor. It runs in the
-- caller's security context: the caller must hold bee.hive.call.<op>, the
-- action that guards the operation, on the target node, or the operation is
-- refused here
-- and never reaches a supervisor. It sends the operation to the target node's
-- supervisor, which accepts operations only from this function, and returns
-- that supervisor's PID, the sender of the reply. caller is the PID on this
-- node the reply and any events go to.
local process = require("process")
local security = require("security")
local system = require("system")
local bounds = require("bounds")
local protocol = require("protocol")

type Result = {ok: boolean, supervisor: string?, error: string?}

local function refuse(message: string): Result
    return {ok = false, supervisor = nil, error = message}
end

local function dispatch(raw: unknown): Result
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"node", "op", "args", "caller", "reply_topic", "ttl", "deadline_ns"}) then
        return refuse("Hive operation is malformed")
    end
    local node, op, caller = bounds.id(request.node), bounds.line(request.op, 96), bounds.line(request.caller, 256)
    local topic, args = bounds.line(request.reply_topic, 160), bounds.object(request.args)
    local ttl, deadline = math.tointeger(request.ttl), math.tointeger(request.deadline_ns)
    if not node or not op or not caller or not topic or not args or not ttl or not deadline then
        return refuse("Hive operation is malformed")
    end
    if protocol.node_of(caller) ~= system.node.id() then return refuse("the caller of a Hive operation runs on this node") end
    if not security.can("bee.hive.call." .. op, node) then return refuse("not permitted: " .. op) end
    local supervisor, lookup_error = protocol.supervisor(node, tostring(ttl) .. "ns")
    if not supervisor then return refuse(tostring(lookup_error)) end
    local sent, send_error = process.send(supervisor, protocol.CALL, {node = node, op = op, args = args, caller = caller,
        reply_topic = topic, ttl = ttl, deadline_ns = deadline})
    if not sent then return refuse("send to the supervisor of " .. node .. ": " .. tostring(send_error)) end
    return {ok = true, supervisor = supervisor, error = nil}
end

return {dispatch = dispatch}

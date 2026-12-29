-- MIT. The Hive call protocol: one supervisor per node under a mesh name;
-- dispatch checks the caller's action and sends to the target, which replies on
-- the caller's topic.
--
-- Trust: the node runtime stamps senders and the mesh leaves sender nodes unbound
-- to connections, so invited runtimes are trusted and their apps are not.
local process = require("process")
local channel = require("channel")
local funcs = require("funcs")
local time = require("time")
local uuid = require("uuid")
local system = require("system")
local logger = require("logger")
local bounds = require("bounds")
local canonical = require("canonical")

type Request = {node: string, op: string, args: {[string]: unknown}, caller: string, reply_topic: string, ttl: integer, deadline_ns: integer}
type Reply = {ok: boolean, value: {[string]: unknown}?, error: string?}

local M = {}
M.MAX_BYTES = 262144
M.CALL = "bee.hive.call"
M.SUPERVISOR = "bee.hive.supervisor"
-- Topic handing a routed operation and caller to a local service.
M.FORWARD = "bee.hive.forward"
-- Registry type routing op prefixes, such as node.list to bee.node.
M.ROUTE = "bee.hive.route"
-- Topic a routed service uses to say it serves.
M.READY = "bee.hive.ready"

-- The function operations reach supervisors through.
M.DISPATCH = "bee.hive.binding:dispatch"

-- caller receives replies and events; peer is the sending node when remote.
type Forwarded = {op: string, args: {[string]: unknown}, caller: string, reply_topic: string, expires: integer, peer: string?}

function M.deadline(now: integer, ttl: number, source: unknown): (integer?, string?)
    local duration = math.tointeger(ttl)
    local relative = duration and math.tointeger(now + duration)
    if not duration or duration <= 0 or not relative or relative < now then return nil, "invalid Hive TTL" end
    if source == nil then return relative, nil end
    local deadline = type(source) == "number" and math.tointeger(source) or nil
    if not deadline or deadline <= 0 then return nil, "invalid Hive source deadline" end
    return math.min(relative, deadline), nil
end

function M.supervisor_name(node: string): string
    return M.SUPERVISOR .. "/" .. node
end

function M.ok(value: {[string]: unknown}): Reply
    return {ok = true, value = value, error = nil}
end

function M.fail(message: string): Reply
    return {ok = false, value = nil, error = message}
end

-- A function host is the registry ID with pool generation, ID#lua.N.
function M.node_of(pid: string): (string?, string?)
    local node, host = pid:match("^{([^@|{}]+)@([^|{}]+)|[^{}]*}$")
    return node, host
end

-- Only dispatch functions are admitted; returns the node one speaks for.
function M.admitted(from: string, local_node: string): (boolean, string?)
    local node, host = M.node_of(from)
    if not node or not host or host:match("^(.+)#lua%.%d+$") ~= M.DISPATCH then return false, nil end
    if node == local_node then return true, nil end
    return true, node
end

function M.clustered(): boolean
    local members = system.cluster.members()
    return members ~= nil
end

-- Node-local names are read in LOCAL scope, ahead of hive registries.
local function local_supervisor(): (string?, string?)
    local pid, lookup_error = process.registry.lookup(M.SUPERVISOR, process.registry.LOCAL)
    if not pid then return nil, "this node's supervisor is not running: " .. tostring(lookup_error) end
    return tostring(pid), nil
end

-- In a hive waits for the mesh name; otherwise the local name.
function M.supervisor(node: string, timeout: string): (string?, string?)
    if not M.clustered() then
        if node == system.node.id() then return local_supervisor() end
        return nil, "this node is not part of a hive"
    end
    local pid, lookup_error = process.registry.lookup(M.supervisor_name(node), process.registry.EVENTUAL, {timeout = timeout})
    if not pid then return nil, "no supervisor on node " .. node .. ": " .. tostring(lookup_error) end
    return tostring(pid), nil
end

-- Supervisor announced to or last accepted from, resolved again after a restart.
local known: string? = nil

-- Announces name is served and returns the supervisor PID.
function M.ready(name: string): (string?, string?)
    local pid, lookup_error = local_supervisor()
    if not pid then return nil, lookup_error end
    local sent, send_error = process.send(pid, M.READY, {name = name})
    if not sent then return nil, tostring(send_error) end
    known = pid
    return pid, nil
end

function M.forward(pid: string, request: Forwarded): (boolean, string?)
    local sent, send_error = process.send(pid, M.FORWARD, request)
    if not sent then return false, tostring(send_error) end
    return true, nil
end

-- Refuses and logs other senders and malformed operations.
function M.forwarded(from: string, data: unknown): Forwarded?
    if from ~= known then
        local current = local_supervisor()
        if current ~= from then
            logger:warn("Hive service refused an operation its supervisor did not hand over", {from = from})
            return nil
        end
        known = current
    end
    if type(data) ~= "table" or type(data.op) ~= "string" or type(data.caller) ~= "string"
        or type(data.reply_topic) ~= "string" or type(data.args) ~= "table" or type(data.expires) ~= "number"
        or (data.peer ~= nil and type(data.peer) ~= "string") then
        logger:error("Hive service refused a malformed operation from its supervisor", {from = from})
        return nil
    end
    return {op = data.op, args = data.args, caller = data.caller, reply_topic = data.reply_topic, expires = math.floor(data.expires),
        peer = data.peer}
end

function M.supervisor_pid(): string?
    return known
end

function M.decode_reply(raw: unknown, from: string, expected: string?): (Reply?, string?)
    if expected and from ~= expected then return nil, "untrusted Hive reply sender" end
    local data = bounds.object(raw)
    if not data or bounds.fields(data, {"ok", "value", "error"}) or type(data.ok) ~= "boolean"
        or not canonical.encode(data, M.MAX_BYTES) then return nil, "malformed or oversized Hive reply" end
    if data.ok then
        local value = bounds.object(data.value)
        if not value or data.error ~= nil then return nil, "malformed successful Hive reply" end
        return {ok = true, value = value, error = nil}, nil
    end
    local message = bounds.text(data.error, 4096)
    if not message or data.value ~= nil then return nil, "malformed failed Hive reply" end
    return {ok = false, value = nil, error = message}, nil
end

function M.expired(expires: integer): boolean
    return expires <= time.now():unix_nano()
end

function M.call(node: string, op: string, args: {[string]: unknown}, timeout: string, verified: boolean?): (Reply?, string?)
    local wait, duration_error = time.parse_duration(timeout)
    if not wait or wait:nanoseconds() <= 0 then return nil, "invalid Hive deadline: " .. tostring(duration_error) end
    local remaining = math.floor(wait:nanoseconds())
    local expires = time.now():unix_nano() + remaining
    local reply_topic = "bee.hive.reply." .. tostring(uuid.v7())
    local replies = assert(process.listen(reply_topic, {message = true}))
    local request: Request = {node = node, op = op, args = args, caller = tostring(process.pid()), reply_topic = reply_topic,
        ttl = remaining, deadline_ns = math.floor(expires)}
    local raw, send_error = funcs.call(M.DISPATCH, request)
    local sent = bounds.object(raw)
    if send_error or not sent or sent.ok ~= true then
        process.unlisten(replies)
        return nil, tostring(send_error or (sent and sent.error) or "Hive dispatch failed")
    end
    local pid = tostring(sent.supervisor)
    remaining = math.floor(math.max(1, expires - time.now():unix_nano()))
    local deadline = assert(time.after(tostring(remaining) .. "ns"))
    while true do
        local selected = channel.select({replies:case_receive(), deadline:case_receive()})
        if not selected.ok or selected.channel == deadline then
            process.unlisten(deadline)
            process.unlisten(replies)
            return nil, "no reply from " .. node .. " within " .. timeout .. (verified and "; outcome unknown" or "")
        end
        local from = tostring(selected.value:from())
        if not verified or from == pid then
            local reply, err = M.decode_reply(selected.value:payload():data(), from, verified and pid or nil)
            process.unlisten(deadline)
            process.unlisten(replies)
            return reply, err
        end
    end
end

return M

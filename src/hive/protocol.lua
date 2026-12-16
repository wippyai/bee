-- MIT. The Hive call protocol: every node runs one supervisor registered under
-- a mesh-wide name. A caller hands an operation to the dispatch function,
-- which checks the caller holds the action that guards it and passes it to
-- this node's supervisor; the supervisor serves it here or relays it to the
-- target node's supervisor. The caller waits for the reply on a topic of its
-- own.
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
-- FORWARD is the topic the supervisor uses to hand a routed operation to a
-- node-local service, with the authenticated caller.
M.FORWARD = "bee.hive.forward"
-- ROUTE is the registry type of entries that route operations: an entry whose
-- prefix is node, whose name is bee.node and whose actions map list to
-- bee.node.list sends op node.list as list to the process registered under
-- bee.node on the called node, for a caller holding bee.node.list on it.
M.ROUTE = "bee.hive.route"
-- READY is the topic a routed service uses to tell its node's supervisor it
-- serves requests; requests that arrived while it was not running wait for it.
M.READY = "bee.hive.ready"

-- DISPATCH is the function every operation reaches a supervisor through; the
-- runtime names the sender of its messages by its registry ID.
M.DISPATCH = "bee.hive.binding:dispatch"

-- A forwarded operation names the caller's PID, where the reply and any
-- events go, and peer, the node whose supervisor relayed it; peer is absent
-- for an operation this node's dispatch admitted.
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

-- node_of is the node and host a PID names. The mesh authenticates the node
-- of a remote sender's PID; the runtime names a function invocation's host by
-- the function's registry ID and its pool generation, ID#lua.N.
function M.node_of(pid: string): (string?, string?)
    local node, host = pid:match("^{([^@|{}]+)@([^|{}]+)|[^{}]*}$")
    return node, host
end

-- admitted decides whether the supervisor of local_node accepts an operation
-- sent by from: an operation this node's dispatch function sent, or one the
-- supervisor registered for another node in the hive relayed. registered
-- resolves the PID holding a node's mesh-wide supervisor name. It returns
-- whether from is admitted and, for a relay, the node it speaks for.
function M.admitted(from: string, local_node: string, registered: (string) -> string?): (boolean, string?)
    local node, host = M.node_of(from)
    if not node or not host then return false, nil end
    if node == local_node then return host:match("^(.+)#lua%.%d+$") == M.DISPATCH, nil end
    if registered(node) ~= from then return false, nil end
    return true, node
end

-- clustered reports whether this node is part of a mesh.
function M.clustered(): boolean
    local members = system.cluster.members()
    return members ~= nil
end

-- local_supervisor resolves this node's supervisor through its node-local
-- name. Node-local names are read in the LOCAL scope only: an unscoped lookup
-- consults the hive-wide registries first.
local function local_supervisor(): (string?, string?)
    local pid, lookup_error = process.registry.lookup(M.SUPERVISOR, process.registry.LOCAL)
    if not pid then return nil, "this node's supervisor is not running: " .. tostring(lookup_error) end
    return tostring(pid), nil
end

-- supervisor resolves the supervisor of node. In a hive it waits up to
-- timeout for node's mesh-wide name, which a supervisor publishes once it
-- serves, so a caller started with its node waits for this node's supervisor
-- as it waits for another's; outside a hive only this node's local name
-- resolves.
local function supervisor(node: string, timeout: string): (string?, string?)
    if not M.clustered() then
        if node == system.node.id() then return local_supervisor() end
        return nil, "this node is not part of a hive"
    end
    local pid, lookup_error = process.registry.lookup(M.supervisor_name(node), process.registry.EVENTUAL, {timeout = timeout})
    if not pid then return nil, "no supervisor on node " .. node .. ": " .. tostring(lookup_error) end
    return tostring(pid), nil
end

-- known is the supervisor this process announced itself to or last accepted
-- an operation from; forwarded resolves the supervisor again only when an
-- operation arrives from another process, which happens after the supervisor
-- restarted.
local known: string? = nil

-- ready tells this node's supervisor that the calling process, registered
-- under name, serves requests, and returns that supervisor's PID.
function M.ready(name: string): (string?, string?)
    local pid, lookup_error = local_supervisor()
    if not pid then return nil, lookup_error end
    local sent, send_error = process.send(pid, M.READY, {name = name})
    if not sent then return nil, tostring(send_error) end
    known = pid
    return pid, nil
end

-- forward hands an operation to the node-local service process pid.
function M.forward(pid: string, request: Forwarded): (boolean, string?)
    local sent, send_error = process.send(pid, M.FORWARD, request)
    if not sent then return false, tostring(send_error) end
    return true, nil
end

-- forwarded decodes an operation handed over by this node's supervisor and
-- refuses, with a log record, any other sender and a malformed operation.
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

-- supervisor_pid is the supervisor this process last announced itself to or
-- accepted an operation from.
function M.supervisor_pid(): string?
    return known
end

-- decode_reply reads a reply sent by from. With expected, it accepts only a
-- reply expected sent and a refusal this node's supervisor sent.
function M.decode_reply(raw: unknown, from: string, expected: string?, supervisor: string?): (Reply?, string?)
    local data = bounds.object(raw)
    if expected and from ~= expected and not (from == supervisor and data and data.ok == false) then
        return nil, "untrusted Hive reply sender"
    end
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
    local expires = time.now():unix_nano() + wait:nanoseconds()
    local pid, resolve_error = supervisor(node, timeout)
    if not pid then return nil, resolve_error end
    local relay, relay_error = pid, nil
    if node ~= system.node.id() then relay, relay_error = supervisor(assert(system.node.id()), timeout) end
    if not relay then return nil, relay_error end
    local remaining = math.floor(expires - time.now():unix_nano())
    if remaining <= 0 then return nil, "Hive deadline reached before dispatch" end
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
        local reply, err = M.decode_reply(selected.value:payload():data(), from, verified and pid or nil, relay)
        if not verified or from == pid or reply then
            process.unlisten(deadline)
            process.unlisten(replies)
            return reply, err
        end
    end
end

return M

-- MIT. The threads operations another node's supervisor relays: each runs
-- as that node's peer actor, under a scope that reaches only these
-- operations, and the thread's own membership decides what the peer may do.
-- No local caller reaches them.
local funcs = require("funcs")
local security = require("security")
local protocol = require("protocol")

local M = {}

local PEER_ACTOR = "bee.threads.peer."
local PEER_POLICY = "bee.threads.security:peer"
local OPERATION = "bee.threads.binding:"
local OPERATIONS: {[string]: boolean} = {send = true, send_status = true, notify = true, watch = true, inbox_send = true,
    inbox_reply = true, inbox_resolve = true, inbox_describe = true}

-- serve runs a relayed operation as its peer and returns the owner's reply.
function M.serve(request: protocol.Forwarded): protocol.Reply
    if not OPERATIONS[request.op] then return protocol.fail("unknown threads operation " .. request.op) end
    local peer = request.peer
    if not peer then return protocol.fail("threads operations serve peer nodes only") end
    local args: {[string]: unknown} = {}
    for name, value in pairs(request.args) do args[name] = value end
    if args.caller_node_id ~= nil and args.caller_node_id ~= peer then
        return protocol.fail("caller_node_id does not match the authenticated caller node")
    end
    args.caller_node_id = peer
    local policy, policy_error = security.policy(PEER_POLICY)
    if not policy then return protocol.fail("peer policy unavailable: " .. tostring(policy_error)) end
    local caller = funcs.new():with_actor(security.new_actor(PEER_ACTOR .. peer, {node = peer}))
        :with_scope(security.new_scope({policy}))
    local reply, call_error = caller:call(OPERATION .. request.op, args)
    if call_error or type(reply) ~= "table" then
        return protocol.fail("thread owner outcome is unknown; read durable status before retrying")
    end
    return protocol.ok(reply)
end

return M

-- MIT. The replica receipt another node's supervisor relays: it runs as that
-- node's peer actor, which receives only immutable replicas its own node
-- owns. No local caller reaches it.
local funcs = require("funcs")
local security = require("security")
local eventbus = require("events")
local protocol = require("protocol")

local M = {}

local OPERATION = "bee.sync.binding:replica_receive"
local PEER_POLICY = "bee.sync.security:replica_peer"

-- receive runs a relayed replica receipt as its peer; a finished replica
-- announces its feed changed.
function M.receive(request: protocol.Forwarded): protocol.Reply
    if request.op ~= "receive" then return protocol.fail("unknown sync operation " .. request.op) end
    local peer = request.peer
    if not peer then return protocol.fail("replica receipt serves peer nodes only") end
    local policy, policy_error = security.policy(PEER_POLICY)
    if not policy then return protocol.fail("replica receipt policy unavailable: " .. tostring(policy_error)) end
    local caller = funcs.new():with_actor(security.new_actor("bee.sync.peer." .. peer, {node = peer}))
        :with_scope(security.new_scope({policy}))
    local reply, call_error = caller:call(OPERATION, request.args)
    if call_error or type(reply) ~= "table" then
        return protocol.fail("replica owner outcome is unknown; read durable status before retrying")
    end
    local arguments = request.args
    if reply.ok == true and type(arguments) == "table" and arguments.action == "finish" and type(arguments.feed) == "string" then
        eventbus.send("bee.sync", "feed.changed", arguments.feed, {source_owner = arguments.source_owner, version_key = arguments.version_key})
    end
    return protocol.ok(reply)
end

return M

-- MIT. The approvals operations another node's supervisor relays: each runs
-- as that node's peer actor, under the peer policies, and the approver lists
-- decide what the peer may read and decide. No local caller reaches them.
local process = require("process")
local funcs = require("funcs")
local security = require("security")
local protocol = require("protocol")
local part_model = require("part_model")
local bounds = require("bounds")

local M = {}

-- CHANGED is the topic a watching inbox hears when an approval of the
-- workspace it watches changes on this owner; the message names only the
-- workspace, and the watcher reads what changed through the feed.
M.CHANGED = "bee.approvals.changed"
local MAX_WATCHERS = 64
type Watcher = {pid: string, workspace_id: string}
type Watchers = {watch: (protocol.Forwarded) -> protocol.Reply, forget: (string) -> (), changed: (string) -> ()}

local PEER_POLICIES = {"bee.security.approvals:approval_hive_peer", "bee.security.approvals:approval_hive_peer_decide"}
local OPERATIONS: {[string]: string} = {
    feed_snapshot = "bee.approvals.binding:feed_snapshot",
    feed_read_after = "bee.approvals.binding:feed_read_after",
    read = "bee.approvals.binding:read",
    decide = "bee.approvals.binding:decide",
    decide_batch = "bee.approvals.binding:decide_batch",
    withdraw = "bee.approvals.binding:withdraw",
    grant_window = "bee.approvals.binding:grant_window",
}

-- actor is the actor and scope of the node whose supervisor relayed request;
-- approvals operations serve other nodes only.
function M.actor(request: protocol.Forwarded): (security.Actor?, security.Scope?, string?)
    local name = request.peer
    if not name then return nil, nil, "approvals operations serve peer nodes only" end
    local scope: {security.Policy} = {}
    for _, policy_name in ipairs(PEER_POLICIES) do
        local policy, policy_error = security.policy(policy_name)
        if not policy then return nil, nil, "peer policy unavailable: " .. tostring(policy_error) end
        scope[#scope + 1] = policy
    end
    return security.new_actor(part_model.PEER .. name, {node = name}), security.new_scope(scope), nil
end

-- serve runs a relayed operation as its peer and returns the owner's reply.
function M.serve(request: protocol.Forwarded): protocol.Reply
    local target = OPERATIONS[request.op]
    if not target then return protocol.fail("unknown approvals operation " .. request.op) end
    local actor, scope, peer_error = M.actor(request)
    if not actor or not scope then return protocol.fail(tostring(peer_error)) end
    local caller = funcs.new():with_actor(actor):with_scope(scope)
    local reply, call_error = caller:call(target, request.args)
    if call_error or type(reply) ~= "table" then
        return protocol.fail("approval owner outcome is unknown; read durable state before retrying")
    end
    return protocol.ok(reply)
end

-- watchers are the peer inboxes watching workspaces on node: each hears
-- every change of a workspace whose requests its peer may read and decide,
-- for as long as its process lives.
function M.watchers(node: string): Watchers
    local held: {[string]: Watcher} = {}
    local count = 0
    local function watch(request: protocol.Forwarded): protocol.Reply
        local workspace = bounds.id(request.args.workspace_id)
        if not workspace then return protocol.fail("watch names a workspace") end
        local actor, scope, peer_error = M.actor(request)
        if not actor or not scope then return protocol.fail(tostring(peer_error)) end
        if scope:evaluate(actor, part_model.DECIDE, workspace) ~= "allow" then return protocol.fail("peer may not read this workspace inbox") end
        local key = request.caller .. "\n" .. workspace
        if not held[key] then
            if count >= MAX_WATCHERS then return protocol.fail("approval watchers are full") end
            local monitored, monitor_error = process.monitor(request.caller)
            if not monitored then return protocol.fail("watcher cannot be monitored: " .. tostring(monitor_error)) end
            held[key] = {pid = request.caller, workspace_id = workspace}
            count = count + 1
        end
        return protocol.ok({owner = process.pid(), workspace_id = workspace})
    end
    local function forget(pid: string)
        for key, watcher in pairs(held) do
            if watcher.pid == pid then held[key] = nil; count = count - 1 end
        end
        process.unmonitor(pid)
    end
    local function changed(workspace: string)
        for _, watcher in pairs(held) do
            if watcher.workspace_id == workspace then process.send(watcher.pid, M.CHANGED, {node = node, workspace_id = workspace}) end
        end
    end
    return {watch = watch, forget = forget, changed = changed}
end

return M

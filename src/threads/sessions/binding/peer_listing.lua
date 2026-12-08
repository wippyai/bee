-- MIT. The listing of the other bees' Sessions the node keeps: what each peer
-- exposes for sessions, read from its discovery reply, and the messages that
-- ask the node's holder for it.
local process = require("process")
local channel = require("channel")
local uuid = require("uuid")
local bounds = require("bounds")
local M = {}
M.NAME = "bee.sessions.peer_directory"
M.READ = "bee.sessions.peer_directory.read"
M.CHANGED = "bee.sessions.peer_directory.changed"
M.SESSIONS = "bee.sessions.peer_directory.sessions"
M.EVENTS = "bee.sessions.peers"
M.APP = "bee.harness.app:app"
type Entry = {node: string, workspace_id: string, scope: string}
type Reply = {ok: boolean, value: {[string]: unknown}?, error: string?}

-- remote_name is the name the holder of node answers to across the hive.
function M.remote_name(node: string): string
    return M.NAME .. "/" .. node
end

-- entry reduces the discovery reply of node to what its sessions expose, or
-- nil when the peer exposes no session listing.
function M.entry(node: string, reply: Reply?): Entry?
    local value = reply and reply.ok and bounds.object(reply.value)
    local tools = value and bounds.dense_list(value.tools, 64, "peer tools")
    local workspace: string? = nil
    local listed, messaging, opening = false, false, false
    for _, raw in ipairs(tools or {}) do
        local tool = bounds.object(raw)
        if tool and tool.definition_id == M.APP and tool.service == "sessions" then
            workspace = bounds.id(tool.workspace_id)
            listed = listed or tool.operation == "list"
            messaging = messaging or tool.operation == "send"
            opening = opening or tool.operation == "open"
        end
    end
    if not (listed and workspace) then return nil end
    return {node = node, workspace_id = workspace, scope = opening and "open" or messaging and "message" or "list"}
end

-- read asks this node's holder for the peers' entries; the holder answers once
-- the reads in flight finish. A node without a holder has no peers listed.
function M.read(): ({Entry}?, string?)
    local holder = process.registry.lookup(M.NAME, process.registry.LOCAL)
    if not holder then return {}, nil end
    local topic = "bee.sessions.peer_directory.reply." .. tostring(uuid.v7())
    local replies = assert(process.listen(topic, {message = true}))
    local events = assert(process.events())
    local monitored, monitor_error = process.monitor(holder)
    if not monitored then process.unlisten(replies); return nil, tostring(monitor_error) end
    local found: {Entry}? = nil
    local failure: string? = nil
    local sent, send_error = process.send(holder, M.READ, {reply_topic = topic})
    if not sent then failure = tostring(send_error) end
    while not failure and not found do
        local selected = channel.select({replies:case_receive(), events:case_receive()})
        if not selected.ok then
            failure = "peer directory read closed"
        elseif selected.channel == replies then
            local items = bounds.object(selected.value:payload():data())
            local listed: {Entry} = {}
            for _, raw in ipairs(items and bounds.dense_list(items.items, 16, "peer bees") or {}) do
                local item = bounds.object(raw)
                local node, workspace, scope = item and bounds.id(item.node), item and bounds.id(item.workspace_id), item and bounds.id(item.scope)
                if node and workspace and scope then listed[#listed + 1] = {node = node, workspace_id = workspace, scope = scope} end
            end
            found = listed
        else
            local event = selected.value
            if event.kind == process.event.CANCEL then
                failure = "peer directory read cancelled"
            elseif (event.kind == process.event.EXIT or event.kind == process.event.MONITOR_DOWN) and tostring(event.from) == tostring(holder) then
                failure = "peer directory exited before its reply"
            end
        end
    end
    process.unmonitor(holder)
    process.unlisten(replies)
    return found, failure
end

return M

local channel = require("channel")
local bounds = require("bounds")
local agents = require("agents")
local sessions_protocol = require("sessions_protocol")
local M = {}
type IO = {
    directory: (string?, string?, boolean) -> ({sessions_protocol.SessionSnapshot}?, string?),
    peers: () -> (unknown, unknown),
    workspace: (string) -> agents.Workspace?,
}
type Names = {[string]: agents.Workspace}
-- names reads the workspaces the local rows live in, with the caller's own.
local function names_of(io: IO, workspace_id: string, own: agents.Workspace?, rows: {sessions_protocol.SessionSnapshot}): Names
    local names: Names = {}
    if own then names[workspace_id] = own end
    for _, row in ipairs(rows) do
        local id = agents.home(row.session)
        if id and not row.node and not names[id] then names[id] = io.workspace(id) end
    end
    return names
end
local function ordered(rows: {sessions_protocol.SessionSnapshot}): {sessions_protocol.SessionSnapshot}
    local sorted: {sessions_protocol.SessionSnapshot} = {}
    for _, row in ipairs(rows) do sorted[#sorted + 1] = row end
    table.sort(sorted, function(a: sessions_protocol.SessionSnapshot, b: sessions_protocol.SessionSnapshot): boolean
        if a.node ~= b.node then return (a.node or "") < (b.node or "") end
        return a.execution.evidence_at > b.execution.evidence_at
    end)
    return sorted
end
-- load reads the sessions of this bee and of every peer bee. When on_rows is
-- given, it receives the rows read so far and their workspaces as soon as
-- this bee's rows are read and again as each peer bee's rows arrive, while
-- the other peer bees are still being read. When kept is given, the peer
-- bees are not read: their rows are the kept ones.
function M.load(io: IO, workspace_id: string, workspace_filter: string?, closed_requested: boolean,
    on_rows: (({sessions_protocol.SessionSnapshot}, Names) -> ())?, kept: {sessions_protocol.SessionSnapshot}?): ({sessions_protocol.SessionSnapshot}, Names, string?)
    local completed = channel.new(3)
    local local_rows: {sessions_protocol.SessionSnapshot}? = nil
    local load_error: string? = nil
    local peer_raw: unknown = nil
    local peer_error: unknown = nil
    local own: agents.Workspace? = nil
    coroutine.spawn(function()
        local_rows, load_error = io.directory(nil, workspace_filter, closed_requested)
        completed:send("local")
    end)
    coroutine.spawn(function()
        if not kept then peer_raw, peer_error = io.peers() end
        completed:send("peers")
    end)
    coroutine.spawn(function()
        own = io.workspace(workspace_id)
        completed:send("own")
    end)
    local arrived: {[string]: boolean} = {}
    local local_names: Names? = nil
    for _ = 1, 3 do
        arrived[completed:receive()] = true
        if on_rows and not local_names and arrived["local"] and arrived["own"] then
            local shown: {sessions_protocol.SessionSnapshot} = {}
            for _, row in ipairs(local_rows or {}) do shown[#shown + 1] = row end
            local_names = names_of(io, workspace_id, own, shown)
            on_rows(shown, local_names)
        end
    end
    local peer_reply = bounds.object(peer_raw)
    local peer_value = peer_reply and bounds.object(peer_reply.value)
    local peers = peer_value and bounds.dense_list(peer_value.items, 16, "peer bees")
    if peer_error then load_error = tostring(peer_error) end
    local rows = local_rows or {}
    for _, row in ipairs(kept or {}) do rows[#rows + 1] = row end
    local reads: {{node: string, scope: string, rows: {sessions_protocol.SessionSnapshot}?, error: string?}} = {}
    for _, raw in ipairs(peers or {}) do
        local peer = bounds.object(raw)
        local node, scope = peer and bounds.id(peer.node), peer and bounds.id(peer.scope)
        if node and scope then reads[#reads + 1] = {node = node, scope = scope} end
    end
    local read_done = channel.new(math.max(1, #reads))
    for index, read in ipairs(reads) do
        coroutine.spawn(function()
            read.rows, read.error = io.directory(read.node, nil, closed_requested)
            read_done:send(index)
        end)
    end
    for received = 1, #reads do
        local read = reads[read_done:receive()]
        if read.rows then
            for _, row in ipairs(read.rows) do row.node, row.peer_scope = read.node, read.scope; rows[#rows + 1] = row end
        else load_error = read.error end
        if on_rows and received < #reads then on_rows(ordered(rows), local_names or names_of(io, workspace_id, own, rows)) end
    end
    local names = local_names or names_of(io, workspace_id, own, rows)
    return ordered(rows), names, load_error
end
return M

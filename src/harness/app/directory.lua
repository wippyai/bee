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
type Snapshot = sessions_protocol.SessionSnapshot
type Names = {[string]: agents.Workspace}
-- by_bee orders sessions by the bee they run on, the latest first.
local function by_bee(rows: {Snapshot}): {Snapshot}
    local sorted: {Snapshot} = {}
    for index, row in ipairs(rows) do sorted[index] = row end
    table.sort(sorted, function(a: Snapshot, b: Snapshot): boolean
        if a.node ~= b.node then return (a.node or "") < (b.node or "") end
        return a.execution.evidence_at > b.execution.evidence_at
    end)
    return sorted
end
-- load reads the sessions of this bee and of every peer bee, and the
-- workspaces this bee's sessions live in. on_rows receives the rows read so
-- far once this bee's are read and again as each peer bee's arrive, while
-- others are still being read. When kept is given, the peer bees are not
-- read: their rows are the kept ones.
function M.load(io: IO, workspace_id: string, workspace_filter: string?, closed_requested: boolean,
    on_rows: (({Snapshot}, Names) -> ())?, kept: {Snapshot}?): ({Snapshot}, Names, string?)
    local rows: {Snapshot} = {}
    for index, row in ipairs(kept or {}) do rows[index] = row end
    local names: Names = {}
    local failure: string? = nil
    local own: agents.Workspace? = nil
    local peers: {unknown} = {}
    local arrivals = channel.new(19)
    local pending = 0
    local function start(name: string, work: () -> ())
        pending = pending + 1
        coroutine.spawn(function() work(); arrivals:send(name) end)
    end
    local function read(node: string?, scope: string?)
        local found, err = io.directory(node, not node and workspace_filter or nil, closed_requested)
        failure = err or failure
        for _, row in ipairs(found or {}) do
            row.node, row.peer_scope = node, scope
            rows[#rows + 1] = row
        end
    end
    start("sessions", function() read(nil, nil) end)
    start("own", function() own = io.workspace(workspace_id) end)
    start("peers", function()
        if kept then return end
        local raw, err = io.peers()
        local reply = bounds.object(raw)
        local value = reply and bounds.object(reply.value)
        peers = value and bounds.dense_list(value.items, 16, "peer bees") or {}
        if err then failure = tostring(err) end
    end)
    local arrived: {[string]: boolean} = {}
    local named, asked = false, false
    while pending > 0 do
        local name = arrivals:receive()
        pending, arrived[name] = pending - 1, true
        local found = name:sub(1, 5) == "peer:"
        if arrived.sessions and arrived.own and not named then
            named, found = true, true
            names[workspace_id] = own
            for _, row in ipairs(rows) do
                local id = agents.home(row.session)
                if id and not row.node and not names[id] then names[id] = io.workspace(id) end
            end
        end
        if named and arrived.peers and not asked then
            asked = true
            for _, raw in ipairs(peers) do
                local peer = bounds.object(raw)
                local node, scope = peer and bounds.id(peer.node), peer and bounds.id(peer.scope)
                if node and scope then start("peer:" .. node, function() read(node, scope) end) end
            end
        end
        if found and pending > 0 and on_rows then on_rows(by_bee(rows), names) end
    end
    return by_bee(rows), names, failure
end
return M

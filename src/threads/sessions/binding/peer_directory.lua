-- MIT. The node's holder of the other bees' Sessions listings. It reads a
-- peer's listing when it starts, when the peer joins the hive and when the
-- peer's holder says its exposure changed, and it says the same to the other
-- bees' holders when this node's registry or grants change. It also announces
-- every change of this node's sessions, to the windows here and to the other
-- bees' holders, which pass it to their windows. Windows read the held
-- listing and read a session when told it changed; nothing asks a peer on a
-- timer.
local process = require("process")
local channel = require("channel")
local cdc = require("cdc")
local env = require("env")
local events = require("events")
local system = require("system")
local protocol = require("protocol")
local machines = require("machines")
local bounds = require("bounds")
local listing = require("listing")
local worker = require("worker")
local seam = require("seam")

local CHANGES = "bee:changes"

type Reader = {from: string, topic: string}

local GRANTS = {"bee_approval_grants"}
local SESSIONS = {"bee_sessions", "bee_session_work", "bee_session_turns", "bee_session_waits", "bee_thread_records"}

local function follow(tables: {string})
    return assert(cdc.stream(CHANGES, {tables = tables}))
end

local function main()
    if env.get("bee:role") == "client" then return worker.idle() end
    local local_node = assert(system.node.id())
    local lifecycle = assert(process.events())
    local reads = assert(process.listen(listing.READ, {message = true}))
    local notices = assert(process.listen(listing.CHANGED, {message = true}))
    local join_subscription = assert(events.subscribe("cluster", "node.joined"))
    local joins = join_subscription:channel()
    local leave_subscription = assert(events.subscribe("cluster", "node.left"))
    local leaves = leave_subscription:channel()
    local commit_subscription = assert(events.subscribe("registry", "registry.commit"))
    local commits = commit_subscription:channel()
    local stream = follow(GRANTS)
    local grants = assert(stream:channel())
    local session_stream = follow(SESSIONS)
    local session_changes = assert(session_stream:channel())
    local sessions_notices = assert(process.listen(listing.SESSIONS, {message = true}))
    local finished = channel.new(64)
    assert(process.registry.register(listing.NAME))
    if protocol.clustered() then
        assert(process.registry.register(listing.remote_name(local_node), process.pid(), process.registry.EVENTUAL))
    end

    local held: {[string]: listing.Entry} = {}
    local running: {[string]: boolean} = {}
    local again: {[string]: boolean} = {}
    local readers: {Reader} = {}
    local changed = false

    local function reading(): boolean
        for _ in pairs(running) do return true end
        return false
    end
    local function items(): {listing.Entry}
        local found: {listing.Entry} = {}
        for _, entry in pairs(held) do found[#found + 1] = entry end
        table.sort(found, function(a: listing.Entry, b: listing.Entry): boolean return a.node < b.node end)
        return found
    end
    -- read reads the listing of node; a request that arrives while its read is
    -- in flight is read again once, as the reply may predate the change.
    local function read(node: string)
        if running[node] then again[node] = true; return end
        running[node] = true
        coroutine.spawn(function()
            repeat
                again[node] = false
                local reply = seam.call("bee.sessions.peer_directory.discover", {node = node}) or protocol.call(node, "application.discover", {}, "5s", true)
                held[node] = listing.entry(node, reply)
            until not again[node]
            running[node] = nil
            finished:send(node)
        end)
    end
    local function peers(): {string}
        local found: {string} = {}
        for _, node in ipairs(machines.nodes()) do
            if node ~= local_node then found[#found + 1] = node end
        end
        return found
    end
    local function tell(topic: string)
        for _, node in ipairs(peers()) do
            local pid = process.registry.lookup(listing.remote_name(node), process.registry.EVENTUAL)
            if pid then process.send(pid, topic, {}) end
        end
    end
    local function release()
        local waiting = readers
        readers = {}
        for _, reader in ipairs(waiting) do process.send(reader.from, reader.topic, {items = items()}) end
    end

    for _, node in ipairs(peers()) do read(node) end
    tell(listing.CHANGED)
    while true do
        local selected = channel.select({lifecycle:case_receive(), reads:case_receive(), notices:case_receive(), joins:case_receive(),
            leaves:case_receive(), commits:case_receive(), grants:case_receive(), finished:case_receive(),
            session_changes:case_receive(), sessions_notices:case_receive()})
        local source = selected.channel
        if not selected.ok then
            -- A stream ends when more commits pile up than it holds; what
            -- they changed is told as one change.
            if source == grants then
                stream:close()
                stream = follow(GRANTS)
                grants = assert(stream:channel())
            elseif source == session_changes then
                session_stream:close()
                session_stream = follow(SESSIONS)
                session_changes = assert(session_stream:channel())
                source = session_changes
            else break end
        end
        if source == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
        elseif source == reads then
            local request = bounds.object(selected.value:payload():data())
            local topic = request and bounds.line(request.reply_topic, 160)
            if topic then
                local from = tostring(selected.value:from())
                if reading() then readers[#readers + 1] = {from = from, topic = topic}
                else process.send(from, topic, {items = items()}) end
            end
        elseif source == notices then
            local node = protocol.node_of(tostring(selected.value:from()))
            if node and node ~= local_node then read(node) end
        elseif source == joins then
            local node = bounds.id(selected.value.path)
            if node and node ~= local_node then read(node) end
        elseif source == leaves then
            local node = bounds.id(selected.value.path)
            if node and held[node] then
                held[node] = nil
                events.send(listing.EVENTS, "changed", node)
            end
        elseif source == finished then
            events.send(listing.EVENTS, "changed", tostring(selected.value))
            if not reading() then release() end
        elseif source == session_changes then
            events.send(listing.EVENTS, "local", local_node)
            tell(listing.SESSIONS)
        elseif source == sessions_notices then
            local node = protocol.node_of(tostring(selected.value:from()))
            if node and node ~= local_node then events.send(listing.EVENTS, "peer", node) end
        else
            changed = true
        end
        if changed then
            changed = false
            tell(listing.CHANGED)
        end
    end
    join_subscription:close()
    leave_subscription:close()
    commit_subscription:close()
    stream:close()
    session_stream:close()
    lifecycle:close()
end

return {main = main}

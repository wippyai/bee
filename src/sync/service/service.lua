-- MIT. The Sync service: receives replicas and distributes exported feeds.
--
-- Receipt: only from the Hive supervisor with the caller's PID; the caller's node
-- becomes the actor and may deliver its own replicas into an inert cache.
--
-- Distribution: a worker per destination runs on a feed commit, hive join or
-- leave, export or route change and start, waits for the receiver's hive name and
-- announces DISTRIBUTED with the cursor.
-- the destination reached.
local worker = require("worker")
local process = require("process")
local channel = require("channel")
local system = require("system")
local env = require("env")
local logger = require("logger")
local machines = require("machines")
local eventbus = require("events")
local cdc = require("cdc")
local protocol = require("protocol")
local distributor = require("distributor")
local replica_protocol = require("replica_protocol")
local seam = require("seam")
local peer = require("peer")

type Worker = {destination: distributor.Destination, name: string, wake: channel.Channel, stopped: boolean}

local CHANGES = "bee:changes"
local DISTRIBUTED = "distributed"
-- One bounded wait for a receiver's name.
local WAIT_SLICE = "60s"

local function changes()
    local stream, err = cdc.stream(CHANGES, {tables = {"bee_sync_events"}, ops = {"insert"}})
    if not stream then error("capture sync feed changes: " .. tostring(err)) end
    return stream
end

local function load(): ({[string]: distributor.Export}?, string?)
    local listed, err = distributor.exports()
    if not listed then return nil, err end
    local exports: {[string]: distributor.Export} = {}
    for _, export in ipairs(listed) do exports[export.feed] = export end
    return exports, nil
end

-- A client's service idles.
local idle = worker.idle

local function main()
    if env.get("bee:role") == "client" then return idle() end
    local node = assert(system.node.id())
    local name = replica_protocol.RECEIVER
    local registered, register_error = process.registry.register(name)
    if not registered then error("register sync receiver: " .. tostring(register_error)) end
    if protocol.clustered() then
        local published, publish_error = process.registry.register(name .. "/" .. node, process.pid(), process.registry.EVENTUAL)
        if not published then error("publish sync receiver: " .. tostring(publish_error)) end
    end
    local requests = assert(process.listen(protocol.FORWARD, {message = true}))
    local lifecycle = assert(process.events())
    local committed_stream = changes()
    local committed = assert(committed_stream:channel())
    local joins = assert(eventbus.subscribe("cluster", "node.joined")):channel()
    local departures = assert(eventbus.subscribe("cluster", "node.left")):channel()
    local registry_changes = assert(eventbus.subscribe("registry", "registry.commit")):channel()
    local inspections = seam.call("bee.sync.service.inspections") :: channel.Channel<process.Message>?
    local exports = assert(load())
    local workers: {[string]: Worker} = {}

    -- False when the worker stops first.
    local function reachable(worker: Worker): boolean
        if worker.destination.node == node then return true end
        local name = worker.name .. "/" .. worker.destination.node
        while not worker.stopped do
            if process.registry.lookup(name, process.registry.EVENTUAL, {timeout = WAIT_SLICE}) then return true end
        end
        return false
    end

    local function run(worker: Worker)
        local key = distributor.key(worker.destination)
        while true do
            local _, ok = worker.wake:receive()
            if not ok or worker.stopped then seam.call("bee.sync.service.worker", {key = key, state = "stopped"}); return end
            seam.call("bee.sync.service.worker", {key = key, state = "busy"})
            if reachable(worker) then
                for feed, export in pairs(exports) do
                    local result = distributor.distribute(node, worker.destination, export)
                    if result.ok then
                        local value: unknown = result.value
                        eventbus.send("bee.sync", DISTRIBUTED, feed, {node = worker.destination.node,
                            route = worker.destination.route, cursor = type(value) == "table" and value.cursor or nil})
                    else
                        logger:warn("Sync distribution stopped", {feed = feed, node = worker.destination.node,
                            route = worker.destination.route, code = result.code, error = result.message})
                    end
                end
            end
            seam.call("bee.sync.service.worker", {key = key, state = "idle"})
        end
    end

    local function wake(worker: Worker)
        seam.call("bee.sync.service.worker", {key = distributor.key(worker.destination), state = "pending"})
        channel.select({worker.wake:case_send(true), default = true})
    end

    -- Receiver routes of other nodes, and local ones beyond the own store.
    local function destinations(): ({[string]: Worker}?, string?)
        local nodes: {string} = {node}
        if protocol.clustered() then
            for _, member in ipairs(machines.nodes()) do
                if member ~= node then nodes[#nodes + 1] = member end
            end
        end
        local found: {[string]: Worker} = {}
        local receivers, receivers_error = distributor.receivers()
        if not receivers then return nil, receivers_error end
        for _, receiver in ipairs(receivers) do
            for _, target in ipairs(nodes) do
                if target ~= node or receiver.name ~= replica_protocol.RECEIVER then
                    local destination = {node = target, route = receiver.prefix}
                    found[distributor.key(destination)] = {destination = destination, name = receiver.name,
                        wake = channel.new(1), stopped = false}
                end
            end
        end
        return found, nil
    end

    local function refresh(): string?
        local found, found_error = destinations()
        if not found then return found_error end
        for key, worker in pairs(workers) do
            if not found[key] then
                worker.stopped = true
                worker.wake:close()
                workers[key] = nil
            end
        end
        for key, candidate in pairs(found) do
            local worker = workers[key]
            if not worker then
                worker = candidate
                workers[key] = worker
                coroutine.spawn(function() run(worker) end)
            end
            wake(worker)
        end
        return nil
    end

    local refreshed = refresh()
    if refreshed then error("Sync destinations are unavailable: " .. refreshed) end
    local announced, announce_error = protocol.ready(name)
    if not announced then logger:warn("Hive supervisor not told the sync receiver is ready", {error = announce_error}) end
    logger:info("Sync ready", {node = node})
    while true do
        local cases = {lifecycle:case_receive(), requests:case_receive(), committed:case_receive(),
            joins:case_receive(), departures:case_receive(), registry_changes:case_receive()}
        if inspections then cases[#cases + 1] = inspections:case_receive() end
        local selected = channel.select(cases)
        if selected.channel == inspections then
            -- An inspection settles queued registry changes and reports once workers idle.
            while true do
                local change = channel.select({registry_changes:case_receive(), default = true})
                if change.default then break end
                assert(change.ok, "registry observation ended")
            end
            exports = assert(load())
            local failed = refresh()
            if failed then error("Sync destinations are unavailable: " .. failed) end
            seam.call("bee.sync.service.inspected", selected.value)
        elseif selected.channel == lifecycle then
            if not selected.ok or selected.value.kind == process.event.CANCEL then return end
        elseif selected.channel == requests then
            if not selected.ok then return end
            local message = selected.value
            local request = protocol.forwarded(tostring(message:from()), message:payload():data())
            if request then
                local handled, outcome = pcall(peer.receive, request)
                if not handled then
                    logger:error("Sync replica receipt failed", {error = tostring(outcome)})
                    outcome = protocol.fail("receive failed: " .. tostring(outcome))
                end
                process.send(request.caller, request.reply_topic, outcome)
            end
        elseif selected.channel == committed then
            if not selected.ok then
                committed_stream:close()
                committed_stream = changes()
                committed = assert(committed_stream:channel())
                local failed = refresh()
                if failed then logger:warn("Sync kept its destinations after failed discovery", {error = failed}) end
            else
                local after: unknown = selected.value.after
                if type(after) == "table" and after.owner_id == node and type(after.feed) == "string" and exports[after.feed] then
                    for _, worker in pairs(workers) do wake(worker) end
                end
            end
        elseif selected.channel == joins or selected.channel == departures then
            if not selected.ok then return end
            local failed = refresh()
            if failed then logger:warn("Sync kept its destinations after failed discovery", {error = failed}) end
        elseif selected.channel == registry_changes then
            if not selected.ok then return end
            local loaded, load_error = load()
            if loaded then
                exports = loaded
                local failed = refresh()
                if failed then logger:warn("Sync kept its destinations after failed discovery", {error = failed}) end
            else
                logger:warn("Sync kept its exports after failed discovery", {error = load_error})
            end
        end
    end
end

return {main = main}

-- MIT. The node's Hive supervisor: holds the node's mesh-wide supervisor name
-- and accepts operations only from this node's dispatch function, which sent
-- them once the caller held their action, and from the registered supervisors
-- of the hive's other nodes, which speak for their node. It relays an
-- operation for another node to that node's supervisor and hands every other
-- operation to the node-local service its prefix routes to, with the caller's
-- PID and, for a relayed one, the peer node. It reaches each service by the PID the
-- service announced when it became ready (or, for services already running
-- when the supervisor starts, the PID their name resolves to then) and
-- monitors it; a service that exits is forgotten until it announces again.
-- A request for a service that is not running (starting or restarting)
-- waits, up to PARKED per service, until the service tells the supervisor it
-- is ready. A request the caller stopped waiting for is dropped, never
-- delivered. Routes are registry entries of type protocol.ROUTE, which only
-- the host declares. Core upgrades retain the supervisor identity and routed
-- queues after active invocations finish; operations queued by code that
-- admitted none are refused with a reply to retry.
local process = require("process")
local channel = require("channel")
local system = require("system")
local logger = require("logger")
local protocol = require("protocol")
local eventbus = require("events")
local time = require("time")
local receiver = require("receiver")
local bounds = require("bounds")
local remote = require("remote")
local cdc = require("cdc")
local demand = require("demand")
local demand_owner = require("demand_owner")
local route_catalog = require("route_catalog")
local upgrade = require("upgrade")
local seam = require("seam")

type Completion = {request: protocol.Forwarded, reply: protocol.Reply?, complete: boolean}
type Admission = {from: string, data: unknown, peer: string?}

local PARKED = 64

local function main(saved: upgrade.Saved?)
    assert(process.set_options({upgradable = true}))
    local node = assert(system.node.id())
    local registered, register_error = process.registry.register(protocol.SUPERVISOR)
    if not registered and process.registry.lookup(protocol.SUPERVISOR, process.registry.LOCAL) ~= process.pid() then
        error("register supervisor: " .. tostring(register_error))
    end
    if protocol.clustered() then
        local published, publish_error = process.registry.register(protocol.supervisor_name(node), process.pid(), process.registry.EVENTUAL)
        if not published and process.registry.lookup(protocol.supervisor_name(node), process.registry.EVENTUAL) ~= process.pid() then
            error("publish supervisor: " .. tostring(publish_error))
        end
    end
    seam.call("bee.hive.service.supervisor.started")
    logger:info("Hive supervisor ready", {node = node})
    local calls = assert(process.listen(protocol.CALL, {message = true}))
    local readiness = assert(process.listen(protocol.READY, {message = true}))
    local events = assert(process.events())
    local restored = upgrade.restore(saved)
    for _, refused in ipairs(restored.refused) do process.send(refused.caller, refused.reply_topic, protocol.fail(upgrade.RETRY)) end
    local parked = restored.parked
    local applications = restored.applications
    local active = 0
    local upgrading = false
    local completions: channel.Channel<Completion> = channel.new(receiver.MAX_ACTIVE * 2)
    local admissions: channel.Channel<Admission> = channel.new(PARKED)
    local awaiting = 0
    -- services holds the PID serving each routed service name, and names the
    -- service name each monitored PID serves.
    local services: {[string]: string} = saved and saved.services or {}
    local names: {[string]: string} = saved and saved.names or {}
    -- The routes, read again when a registry change commits.
    local registry_subscription = assert(eventbus.subscribe("registry", "registry.commit"))
    local registry_changes = registry_subscription:channel()
    local function routes(): ({[string]: string}?, string?)
        local found, problem, conflicts = route_catalog.routes()
        for _, conflict in ipairs(conflicts) do logger:error(conflict .. "; none of them serves it") end
        return found, problem
    end
    local routing = assert(routes())
    local demanded = assert(demand_owner.discover(restored.demanded))
    local feed_subscription = assert(eventbus.subscribe("bee.sync", "feed.changed"))
    local feeds = feed_subscription:channel()
    local demands = assert(process.listen(demand.TOPIC, {message = true}))
    local supervision = assert(eventbus.subscribe("supervisor", "service.update"))
    local supervised = supervision:channel()

    -- registered is the PID holding node's mesh-wide supervisor name; only
    -- the supervisor policy registers that name.
    local function registered(peer: string): string?
        local pid = process.registry.lookup(protocol.supervisor_name(peer), process.registry.EVENTUAL)
        return pid and tostring(pid) or nil
    end

    local function expired(request: protocol.Forwarded): boolean
        return protocol.expired(request.expires)
    end

    local function application_call(request: protocol.Forwarded)
        if expired(request) then return end
        if upgrading then
            if #applications >= receiver.MAX_QUEUED then process.send(request.caller, request.reply_topic, protocol.fail("application queue is full"))
            else applications[#applications + 1] = request end
            return
        end
        if request.op ~= receiver.CALL then
            if active >= receiver.MAX_ACTIVE then
                if #applications >= receiver.MAX_QUEUED then process.send(request.caller, request.reply_topic, protocol.fail("application queue is full"))
                else applications[#applications + 1] = request end
                return
            end
            active = active + 1
            local output = channel.new(1)
            local origin = request.peer or node
            coroutine.spawn(function()
                local ok, reply
                if request.op == "application.discover" then ok, reply = pcall(remote.discover, request.args, request.caller, origin)
                else ok, reply = pcall(remote.tests, request.args, request.caller, origin, node) end
                output:send(ok and reply or protocol.fail(tostring(reply)))
            end)
            coroutine.spawn(function()
                local deadline = assert(time.after(tostring(math.max(1, math.floor(request.expires - time.now():unix_nano()))) .. "ns"))
                local selected = channel.select({output:case_receive(), deadline:case_receive()})
                process.unlisten(deadline)
                if selected.channel == deadline then
                    completions:send({request = request, reply = protocol.fail("application deadline reached; outcome unknown"), complete = false})
                    output:receive()
                    completions:send({request = request, reply = nil, complete = true})
                else
                    completions:send({request = request, reply = selected.value, complete = true})
                end
            end)
            return
        end
        local invocation, admission_error = receiver.authorize(request.args, request.caller, request.peer or node)
        if not invocation then
            process.send(request.caller, request.reply_topic, protocol.fail(tostring(admission_error)))
            return
        end
        if active >= receiver.MAX_ACTIVE then
            if #applications >= receiver.MAX_QUEUED then
                process.send(request.caller, request.reply_topic, protocol.fail("application queue is full"))
            else
                applications[#applications + 1] = request
            end
            return
        end
        local fresh, replay, claim_error = receiver.claim(invocation)
        if not fresh then
            process.send(request.caller, request.reply_topic, replay or protocol.fail(tostring(claim_error)))
            return
        end
        local future, call_error = receiver.start(invocation)
        if not future then
            process.send(request.caller, request.reply_topic, receiver.save(invocation, protocol.fail(tostring(call_error))))
            return
        end
        local remaining = math.floor(request.expires - time.now():unix_nano())
        local deadline = assert(time.after(tostring(math.max(1, remaining)) .. "ns"))
        active = active + 1
        local response = future:response()
        coroutine.spawn(function()
            local selected = channel.select({response:case_receive(), deadline:case_receive()})
            process.unlisten(deadline)
            if selected.channel == deadline then
                completions:send({request = request, reply = protocol.fail("application deadline reached; outcome unknown"), complete = false})
                response:receive()
                receiver.save(invocation, receiver.finish(invocation, future))
                completions:send({request = request, reply = nil, complete = true})
            else
                completions:send({request = request, reply = receiver.save(invocation, receiver.finish(invocation, future)), complete = true})
            end
        end)
    end

    local function serve(name: string, pid: string)
        local previous = services[name]
        if previous == pid then return end
        if previous then
            names[previous] = nil
            process.unmonitor(previous)
        end
        services[name] = pid
        names[pid] = name
        process.monitor(pid)
    end

    local function forget(pid: string)
        local name = names[pid]
        if not name then return end
        names[pid] = nil
        if services[name] == pid then services[name] = nil end
    end

    -- adopt records the routed services already running, by their node-local
    -- names; it runs when the supervisor starts and when routes change.
    local function adopt()
        for _, name in pairs(routing) do
            if not services[name] then
                local pid = process.registry.lookup(name, process.registry.LOCAL)
                if pid then serve(name, tostring(pid)) end
            end
        end
    end

    local function deliver(name: string, request: protocol.Forwarded)
        if expired(request) then return end
        local pid = services[name]
        if demanded[name] and demand_owner.available(demanded, name) then
            demand_owner.wake(demanded, name, {caller = request.caller, data = nil, hive = request})
            return
        end
        if pid and not demanded[name] then
            if protocol.forward(pid, request) then return end
            -- The service exited before its exit event reached the supervisor.
            forget(pid)
        end
        local waiting: {protocol.Forwarded} = {}
        for _, held in ipairs(parked[name] or {}) do
            if not expired(held) then waiting[#waiting + 1] = held end
        end
        if #waiting >= PARKED then
            process.send(request.caller, request.reply_topic, protocol.fail(name .. " is not running"))
            return
        end
        waiting[#waiting + 1] = request
        parked[name] = waiting
        seam.call("bee.hive.service.supervisor.parked", {name = name})
        demand_owner.wake(demanded, name, nil)
    end

    -- ready records the process that announced it serves name; only the
    -- process holding name on this node may announce it.
    local function ready(from: string, data: unknown)
        if type(data) ~= "table" or type(data.name) ~= "string" then return end
        local holder = process.registry.lookup(data.name, process.registry.LOCAL)
        if not holder or tostring(holder) ~= from then return end
        serve(data.name, from)
        demand_owner.ready(demanded, data.name, from)
        local waiting = parked[data.name]
        parked[data.name] = nil
        for _, request in ipairs(waiting or {}) do deliver(data.name, request) end
        seam.call("bee.hive.service.supervisor.announced", {name = data.name, owner = demanded[data.name], parked = #(parked[data.name] or {})})
    end

    -- operation serves an operation this node's dispatch function or the
    -- supervisor of node peer sent.
    local function operation(from: string, peer: string?, data: unknown)
        if type(data) == "table" and type(data.op) == "string" and type(data.reply_topic) == "string"
            and type(data.caller) == "string" and type(data.node) == "string" and type(data.ttl) == "number" then
            local caller = data.caller
            local args: {[string]: unknown} = {}
            if type(data.args) == "table" then args = data.args end
            local expires, deadline_error = protocol.deadline(math.floor(time.now():unix_nano()), data.ttl, data.deadline_ns)
            if protocol.node_of(caller) ~= (peer or node) then
                logger:warn("Hive supervisor refused an operation naming a caller outside its origin node", {from = from, caller = caller})
            elseif not expires then
                process.send(caller, data.reply_topic, protocol.fail(deadline_error or "invalid Hive deadline"))
            elseif data.node ~= node then
                local target = registered(data.node)
                if peer then
                    process.send(caller, data.reply_topic, protocol.fail("a relayed operation names another node"))
                elseif not target then
                    process.send(caller, data.reply_topic, protocol.fail("no supervisor on node " .. data.node))
                else
                    process.send(target, protocol.CALL, {node = data.node, op = data.op, args = args, caller = caller,
                        reply_topic = data.reply_topic, ttl = data.ttl, deadline_ns = data.deadline_ns})
                end
            elseif data.op == receiver.CALL or data.op == "application.discover" or data.op == "application.tests" then
                local extra = bounds.fields(data, {"node", "op", "args", "caller", "reply_topic", "ttl", "deadline_ns"})
                if extra or data.ttl ~= data.ttl or data.ttl <= 0 or data.ttl > receiver.MAX_TTL then
                    process.send(caller, data.reply_topic, protocol.fail(extra or "application deadline exceeds its bound"))
                else
                    application_call({op = data.op, args = args, caller = caller, reply_topic = data.reply_topic,
                        expires = expires, peer = peer})
                end
            else
                local prefix, op = data.op:match("^([^.]+)%.(.+)$")
                local name = prefix and routing[prefix]
                if not name or not op then
                    process.send(caller, data.reply_topic, protocol.fail("unknown operation " .. data.op))
                else
                    deliver(name, {op = op, args = args, caller = caller, reply_topic = data.reply_topic, expires = expires, peer = peer})
                end
            end
        else
            logger:warn("Hive supervisor refused a malformed operation", {from = from})
        end
    end

    -- await admits an operation from another node whose supervisor name has
    -- not reached this node yet: the registry wakes the wait when the name
    -- arrives, and the operation's own deadline ends it.
    local function await(from: string, sender: string, data: unknown)
        local expires = type(data) == "table" and type(data.ttl) == "number"
            and protocol.deadline(math.floor(time.now():unix_nano()), data.ttl, data.deadline_ns) or nil
        if not expires or awaiting >= PARKED then
            logger:warn("Hive supervisor refused an operation from a node whose supervisor it does not know", {from = from})
            return
        end
        awaiting = awaiting + 1
        coroutine.spawn(function()
            local remaining = tostring(math.max(1, math.floor(expires - time.now():unix_nano()))) .. "ns"
            local pid = process.registry.lookup(protocol.supervisor_name(sender), process.registry.EVENTUAL, {timeout = remaining})
            admissions:send({from = from, data = data, peer = pid and tostring(pid) == from and sender or nil})
        end)
    end

    adopt()
    -- The backlog stream observes the durable demand queues. A change source
    -- that refuses the subscription (starting, replacing or stopping) leaves
    -- the backlog unwatched; the next supervisor update or registry commit
    -- subscribes again and rescans the durable queues.
    local function watch_backlog()
        local stream, problem = cdc.stream("bee:changes", {tables = demand_owner.tables(demanded), ops = {"insert", "update", "delete"}})
        local source: channel.Channel<any>? = nil
        if stream then source, problem = stream:channel() end
        local refused = seam.call("bee.hive.service.supervisor.backlog_refused")
        if refused then source, problem = nil, tostring(refused) end
        if stream and source then return stream, source end
        if stream then stream:close() end
        logger:warn("Hive demand backlog is unwatched until the change source accepts its subscription", {cause = tostring(problem)})
        return nil, nil
    end
    local backlog_stream, backlog = watch_backlog()
    local function rescan_backlog()
        if backlog_stream then backlog_stream:close() end
        seam.hold("bee.hive.service.supervisor.backlog_closed")
        backlog_stream, backlog = watch_backlog()
        demand_owner.recover(demanded, nil)
    end
    demand_owner.recover(demanded, nil)
    while active < receiver.MAX_ACTIVE and #applications > 0 do
        application_call(assert(table.remove(applications, 1)))
    end
    while true do
        if upgrading and active == 0 and awaiting == 0 then
            registry_subscription:close()
            feed_subscription:close()
            supervision:close()
            if backlog_stream then backlog_stream:close() end
            process.upgrade("", {admission = upgrade.ADMISSION, parked = parked,
                applications = applications, services = services, names = names, demanded = demanded})
            return
        end
        local retry = demand_owner.deadline(demanded)
        local cases = {calls:case_receive(), readiness:case_receive(), events:case_receive(),
            registry_changes:case_receive(), feeds:case_receive(), completions:case_receive(), demands:case_receive(), supervised:case_receive(), admissions:case_receive()}
        if backlog then cases[#cases + 1] = backlog:case_receive() end
        if seam.call("bee.hive.service.supervisor.defer_readiness", {demanded = demanded}) == true then table.remove(cases, 2) end
        if retry then cases[#cases + 1] = retry:case_receive() end
        local listening = seam.call("bee.hive.service.supervisor.listen", {backlog = backlog, registry = registry_changes, events = events})
        if listening then
            cases = {}
            for index, source in ipairs(listening :: {channel.Channel<any>}) do cases[index] = source:case_receive() end
        end
        local selected = channel.select(cases)
        if retry then process.unlisten(retry) end
        if not selected.ok and selected.channel ~= backlog then return end
        if retry and selected.channel == retry then
            demand_owner.retry(demanded)
        elseif selected.channel == backlog then
            seam.hold("bee.hive.service.supervisor.backlog_changed")
            if not selected.ok then
                logger:warn("Hive demand backlog stream ended; rescanning durable queues")
                rescan_backlog()
            else
                local change: unknown = selected.value
                if type(change) == "table" and type(change.table) == "string" then
                    demand_owner.recover(demanded, change.table)
                end
            end
        elseif selected.channel == demands then
            local message = selected.value
            local data: unknown = message:payload():data()
            if type(data) == "table" and data.action == "ready" and type(data.name) == "string" and demanded[data.name] then
                ready(tostring(message:from()), data)
            else
                demand_owner.receive(demanded, tostring(message:from()), data)
            end
        elseif selected.channel == supervised then
            demand_owner.update(demanded)
            if not backlog then rescan_backlog() end
        elseif selected.channel == feeds then
            local event = selected.value
            if type(event) == "table" and type(event.path) == "string" then demand_owner.feed(demanded, event.path) end
        elseif selected.channel == registry_changes then
            local discovered, discovery_error = demand_owner.discover(demanded)
            local found, routes_error = routes()
            if discovered and found then
                demanded, routing = discovered, found
                adopt()
                rescan_backlog()
            else
                logger:error("Hive supervisor kept its routes and demand owners after failed registry discovery",
                    {cause = tostring(discovery_error or routes_error)})
            end
        elseif selected.channel == events then
            local event = selected.value
            if event.kind == process.event.CANCEL then return end
            if event.kind == process.event.OUTDATED then upgrading = true end
            if event.kind == process.event.EXIT or event.kind == process.event.MONITOR_DOWN then
                forget(tostring(event.from))
                demand_owner.exit(demanded, tostring(event.from))
            end
        elseif selected.channel == readiness then
            local message = selected.value
            ready(tostring(message:from()), message:payload():data())
        elseif selected.channel == calls then
            local message = selected.value
            local from = tostring(message:from())
            local admitted, peer = protocol.admitted(from, node, registered)
            local sender = protocol.node_of(from)
            if admitted then operation(from, peer, message:payload():data())
            elseif sender and sender ~= node and not registered(sender) then await(from, sender, message:payload():data())
            else
                logger:warn("Hive supervisor refused an operation that neither the dispatch function nor a peer supervisor sent", {from = from})
            end
        elseif selected.channel == admissions then
            local admission = selected.value
            awaiting = awaiting - 1
            if admission.peer then operation(admission.from, admission.peer, admission.data)
            else
                logger:warn("Hive supervisor refused an operation from a process that is not its node's supervisor", {from = admission.from})
            end
        else
            local completed = selected.value
            if completed.reply then
                process.send(completed.request.caller, completed.request.reply_topic, completed.reply)
            end
            if completed.complete then
                active = active - 1
                while not upgrading and active < receiver.MAX_ACTIVE and #applications > 0 do
                    application_call(assert(table.remove(applications, 1)))
                end
            end
        end
    end
end

return {main = main}

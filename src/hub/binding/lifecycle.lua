-- MIT. Hub stops the services a change touches before its definitions change
-- and starts what the approved definitions start. The runtime supervisor owns
-- each transition and its order: it stops dependents first and starts
-- requirements first; Hub asks for the state and follows the updates.
local registry = require("registry")
local events = require("events")
local system = require("system")
local security = require("security")
local lifecycle = require("lifecycle")
local M = {}
local function installed(): ({[string]: lifecycle.Entry}?, string?)
    local snapshot, problem = registry.snapshot()
    local entries, entry_error = lifecycle.entries(snapshot and snapshot:state())
    if not entries then return nil, tostring(problem or entry_error) end
    return lifecycle.index(entries), nil
end
local function definitions(work: lifecycle.Work, candidate: boolean): string?
    local by_id, problem = installed()
    if not by_id then return problem end
    for _, service in ipairs(work.services) do
        local actual, unreadable = lifecycle.measure(by_id, service.id)
        if not actual then return unreadable end
        if actual ~= (candidate and service.candidate or service.before) then
            return "service " .. service.id .. " differs from the captured change"
        end
    end
    return nil
end
local function removal_obligations(): string?
    local snapshot = registry.snapshot()
    local state = snapshot and snapshot:state()
    if not state then return "component removal inventory is unavailable" end
    local withdrawn = lifecycle.withdrawn(state)
    if next(withdrawn) == nil then return nil end
    local hosts, hosts_error = system.hosts.list()
    if not hosts then return tostring(hosts_error or "component process inventory is unavailable") end
    for _, host in ipairs(hosts) do
        local processes, process_error = system.hosts.processes(host.id)
        if not processes then return tostring(process_error or "component process inventory is unavailable") end
        for _, process in ipairs(processes) do
            if withdrawn[process.source] then return "close or drain running component process before removal: " .. process.source end
        end
    end
    return nil
end
function M.allowed(work: lifecycle.Work): string?
    if #work.services == 0 then return nil end
    if security.can("events.send", "supervisor") and security.can("events.subscribe", "supervisor")
        and security.can("system.read", "supervisor") then return nil end
    return "host supervisor lifecycle grants required"
end
type Transition = {action: string, desired: string, settled: (string, string, string?) -> boolean}
local STOP: Transition = {action = "stop", desired = "stopped", settled = function(status: string): boolean
    return status == "stopped" or status == "exited" or status == "unknown"
end}
-- A service that finished its work without an error is as started as one that
-- keeps running.
local START: Transition = {action = "start", desired = "running", settled = function(status: string, desired: string, details: string?): boolean
    return desired == "running" and (status == "running" or (status == "exited" and details == nil))
end}
-- transition asks the supervisor for one state of every service and follows
-- the updates it publishes until all are there or one fails. A service the
-- supervisor does not hold is stopped; one it has yet to take from the
-- registry publishes its first update when it does.
local function transition(ids: {string}, wanted: Transition): string?
    local waiting: {[string]: boolean} = {}
    local function settle()
        for id in pairs(waiting) do
            local state = system.supervisor.state(id)
            if not state then
                if wanted.action == "stop" then waiting[id] = nil end
            elseif wanted.settled(state.status, state.desired, state.details) then waiting[id] = nil end
        end
    end
    for _, id in ipairs(ids) do waiting[id] = true end
    settle()
    if next(waiting) == nil then return nil end
    local subscription, subscribe_error = events.subscribe("supervisor", "service.update")
    if not subscription then return tostring(subscribe_error or "supervisor updates are unavailable") end
    local updates = subscription:channel()
    local function follow(): string?
        for _, id in ipairs(ids) do
            if waiting[id] then
                local sent, send_error = events.send("supervisor", "service." .. wanted.action, id)
                if not sent then return tostring(send_error or "supervisor refused service transition") end
            end
        end
        while true do
            settle()
            local pending = next(waiting)
            if not pending then return nil end
            local update, open = updates:receive()
            if not open then return "supervisor updates ended before " .. pending .. " could " .. wanted.action end
            local id = tostring(update.path)
            local state = waiting[id] and system.supervisor.state(id) or nil
            if state and state.desired == wanted.desired and not wanted.settled(state.status, state.desired, state.details)
                and (state.status == "failed" or state.status == "exited") then
                return "service " .. id .. " did not " .. wanted.action .. ": " .. tostring(state.details or state.status)
            end
        end
    end
    local problem = follow()
    subscription:close()
    return problem
end
-- resume starts again what quiesce stopped, where it is still installed.
function M.resume(work: lifecycle.Work): string?
    local by_id, problem = installed()
    if not by_id then return problem end
    local starting: {string} = {}
    for _, id in ipairs(work.resume) do if by_id[id] then starting[#starting + 1] = id end end
    return transition(starting, START)
end
-- quiesce stops every service the change updates or removes, and records what
-- ran before: the supervisor also stops the services that depend on them.
function M.quiesce(work: lifecycle.Work): string?
    local problem = definitions(work, false) or M.allowed(work)
    if problem then return problem end
    local stopping: {string} = {}
    for _, service in ipairs(work.services) do
        if service.change ~= "install" then stopping[#stopping + 1] = service.id end
    end
    if #stopping > 0 then
        local running, unreadable = system.supervisor.states()
        if not running then return tostring(unreadable or "service states are unavailable") end
        problem = transition(stopping, STOP)
        local recorded: {[string]: boolean} = {}
        for _, id in ipairs(work.resume) do recorded[id] = true end
        for _, earlier in ipairs(running) do
            local now = earlier.desired == "running" and not recorded[earlier.id] and system.supervisor.state(earlier.id) or nil
            if now and now.desired == "stopped" then work.resume[#work.resume + 1] = earlier.id end
        end
    end
    return problem or definitions(work, false) or removal_obligations()
end
-- published checks that the installed definitions are the captured ones and
-- that no removed service is left running.
function M.published(work: lifecycle.Work): string?
    local problem = definitions(work, true) or M.allowed(work)
    if problem then return problem end
    for _, service in ipairs(work.services) do
        local state = service.change == "remove" and system.supervisor.state(service.id) or nil
        if state and not STOP.settled(state.status, state.desired, state.details) then return "removed service remains running: " .. service.id end
    end
    return nil
end
-- start brings up the services the approved definitions start by themselves
-- and those that ran before; a service that does neither stays down.
function M.start(work: lifecycle.Work): string?
    local starting: {string} = {}
    for _, service in ipairs(work.services) do
        if service.starts then starting[#starting + 1] = service.id end
    end
    return transition(starting, START) or M.resume(work)
end
return M

-- SPDX-License-Identifier: MIT
-- Follows the supervisor's updates: keeps a failed service's error for the
-- person and announces that a service failed. It waits on events alone.
local events = require("events")
local system = require("system")
local registry = require("registry")
local process = require("process")
local channel = require("channel")
local logger = require("logger")
local transitions = require("transitions")
local bounds = require("bounds")
local keep = require("keep")

-- label names a service by its declared title, or by its registry id.
local function label(id: string): string
    local entry = registry.get(id)
    local meta = entry and bounds.object(entry.meta)
    return meta and type(meta.title) == "string" and meta.title or id
end

local function hold(state: transitions.State)
    if not keep.keep({kind = "service", id = state.id, stage = state.status, label = label(state.id),
        reason = "the supervisor reports it " .. state.status, cause = state.details or state.status, announced = true}) then
        logger:error("A service's error text was not kept", {service = state.id, status = state.status})
    end
end

-- reported is the state an update or the supervisor's list carries. started is
-- in seconds since the Unix epoch.
local function reported(id: string, value: {[string]: unknown}, started: integer?): transitions.State
    local details = value.details
    return {id = id, status = tostring(value.status), details = details ~= nil and tostring(details) or nil,
        run = tostring(started) .. ":" .. tostring(value.retry_count)}
end

local function main()
    local lifecycle = assert(process.events())
    local subscription = assert(events.subscribe("supervisor", "service.update"))
    local updates = subscription:channel()
    local removal = assert(events.subscribe("supervisor", "service.remove"))
    local removals = removal:channel()
    local seen: transitions.Seen = {}
    local function observe(state: transitions.State)
        local verdict = transitions.observe(seen, state)
        if verdict.record then hold(state) end
        if verdict.announce then
            assert(events.send("bee.attention", "service.failed", state.id, {service = state.id}))
        end
    end
    for _, state in ipairs(assert(system.supervisor.states())) do
        local held = assert(bounds.object(state))
        local started = bounds.count(held.started_at)
        observe(reported(state.id, held, started and started // 1000000000))
    end
    while true do
        local selected = channel.select({updates:case_receive(), removals:case_receive(), lifecycle:case_receive()})
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
        elseif selected.channel == removals then
            if not selected.ok then error("supervisor removals ended") end
            transitions.forget(seen, tostring(selected.value.path))
        else
            if not selected.ok then error("supervisor updates ended") end
            -- The update carries the state it announces; the service may have
            -- moved on since.
            local update = bounds.object(selected.value.data)
            if update then observe(reported(tostring(selected.value.path), update, bounds.count(update.started_at))) end
        end
    end
    subscription:close()
    removal:close()
end

return {main = main}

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

-- label names a service by its registry id and declared title.
local function label(id: string): string
    local entry = registry.get(id)
    local meta = entry and bounds.object(entry.meta)
    local title = meta and type(meta.title) == "string" and meta.title or nil
    return title and (id .. " · " .. title) or id
end

local function hold(state: transitions.State)
    if not keep.keep({kind = "service", id = state.id, stage = state.status, label = label(state.id),
        reason = "the supervisor reports it " .. state.status, cause = state.details or state.status}) then
        logger:error("A service's error text was not kept", {service = state.id, status = state.status})
    end
end

local function main()
    local lifecycle = assert(process.events())
    local subscription = assert(events.subscribe("supervisor", "service.update"))
    local updates = subscription:channel()
    local seen: transitions.Seen = {}
    local function observe(state: transitions.State)
        local verdict = transitions.observe(seen, state)
        if verdict.record then hold(state) end
        if verdict.announce then
            assert(events.send("bee.attention", "service.failed", state.id, {service = state.id}))
        end
    end
    for _, state in ipairs(assert(system.supervisor.states())) do
        observe({id = state.id, status = state.status, details = state.details and tostring(state.details)})
    end
    while true do
        local selected = channel.select({updates:case_receive(), lifecycle:case_receive()})
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
        else
            if not selected.ok then error("supervisor updates ended") end
            local state = system.supervisor.state(tostring(selected.value.path))
            if state then
                observe({id = state.id, status = state.status, details = state.details and tostring(state.details)})
            end
        end
    end
    subscription:close()
end

return {main = main}

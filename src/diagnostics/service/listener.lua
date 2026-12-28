-- SPDX-License-Identifier: MIT
-- Follows the supervisor's updates: keeps a failed service's error for the
-- person and announces that a service failed. It waits on events alone.
local events = require("events")
local system = require("system")
local funcs = require("funcs")
local process = require("process")
local channel = require("channel")
local logger = require("logger")
local transitions = require("transitions")
local bounds = require("bounds")

local function keep(state: transitions.State)
    local reply, call_error = funcs.call("bee.diagnostics:record",
        {kind = "service", id = state.id, stage = state.status, cause = state.details or state.status})
    local kept = bounds.object(reply)
    if call_error or not kept or kept.ok ~= true then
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
        if verdict.record then keep(state) end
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

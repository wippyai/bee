-- SPDX-License-Identifier: MIT
-- Keeps the native sweeper from running while a case settles an attempt
-- itself.
local process = require("process")
local eventbus = require("events")
local resources = require("resources")
local M = {}
-- hold keeps the sweeper from running: its service is stopped
-- and a holder process owns its name, so a demanded start cannot register.
function M.hold(): string
    local events = assert(process.events())
    while true do
        local running = process.registry.lookup(resources.SWEEPER, process.registry.LOCAL)
        if running and process.monitor(tostring(running)) then
            assert(eventbus.send("supervisor", "service.stop", "bee.placement.native.service:sweeper_service"))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == tostring(running) then break end
            end
        end
        local acks = assert(process.listen("bee.test.name.held", {message = true}))
        local holder = tostring(assert(process.spawn("bee.tests.placement.native:name_holder", "bee:workers", resources.SWEEPER, tostring(process.pid()))))
        local message = assert((acks:receive()))
        process.unlisten(acks)
        local held = assert(message:payload():data())
        if held.ok == true then return holder end
    end
end
function M.release(holder: string)
    local events = assert(process.events())
    assert(process.monitor(holder))
    assert(process.cancel(holder, "sweeper name released"))
    while true do
        local event = assert((events:receive()))
        if event.kind == process.event.EXIT and tostring(event.from) == holder then return end
    end
end

return M

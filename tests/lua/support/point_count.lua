-- SPDX-License-Identifier: MIT
local process = require("process")
local M = {}

type Counter = {count: (Counter) -> integer, close: (Counter) -> ()}

function M.open(name: string): Counter
    local events = assert(process.listen(name, {message = true}))
    assert(process.registry.register(name))
    local counter: Counter = {
        count = function(_self: Counter): integer
            assert(process.send(tostring(process.pid()), name, {marker = true}))
            local seen = 0
            while true do
                local message = assert((events:receive()))
                local payload = message:payload():data()
                if type(payload) == "table" and payload.marker == true then return seen end
                seen = seen + 1
            end
        end,
        close = function(_self: Counter)
            process.registry.unregister(name)
            process.unlisten(events)
        end,
    }
    return counter
end

return M

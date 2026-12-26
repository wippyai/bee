-- SPDX-License-Identifier: MIT
local worker = require("worker")
local service = require("service")
local process = require("process")
local bounds = require("bounds")
local resources = require("resources")
-- watch monitors the managed window owners a sweep reports, so an owner
-- that ends wakes the next sweep. It reports whether every owner is watched;
-- one already gone is not, and the sweep runs again to prove its child.
local function watch(swept: service.Reply): boolean
    local value = bounds.object(swept.value)
    for _, owner in ipairs(bounds.ids(value and value.window_owners, true) or {}) do
        local monitored, problem = process.monitor(owner)
        if not monitored and not (problem and problem:kind() == errors.ALREADY_EXISTS) then return false end
    end
    return true
end
-- A sweep reports the delay after which its attempts' leases next need renewing; the
-- worker wakes then, for an exit of a watched owner and when a given grant or
-- credential changes, and otherwise stays asleep.
local function main()
    local renew_in: integer? = nil
    worker.run({name = resources.SWEEPER, demand = true, active = service.pending, exits = true, changes = {"bee_approval_grants", "bee_secret_sources", "bee_secret_values"}, change_ops = {"update", "delete"},
        due = function(): integer? return renew_in end, pass = function(): boolean
            local swept = service.sweep()
            if swept.ok and not watch(swept) then swept = service.sweep() end
            local value = swept.ok and bounds.object(swept.value) or nil
            renew_in = value and bounds.count(value.renew_in_ms) or nil
            return swept.ok and not (value and value.renewal_failed == true)
        end})
end
return {main = main}

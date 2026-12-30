-- SPDX-License-Identifier: MIT
local worker = require("worker")
local service = require("service")
local attempt_feed = require("attempt_feed")
local process = require("process")
local bounds = require("bounds")
local resources = require("resources")
-- Monitors reported owners so their end wakes a sweep; false if one is already
-- gone.
local function watch(swept: service.Reply): boolean
    local value = bounds.object(swept.value)
    for _, owner in ipairs(bounds.ids(value and value.owners, true) or {}) do
        local monitored, problem = process.monitor(owner)
        if not monitored and not (problem and problem:kind() == errors.ALREADY_EXISTS) then return false end
    end
    return true
end
-- Wakes on a watched owner's exit or a grant or credential change. Commits to
-- attempts, whoever writes them, let it report that its backlog emptied.
local function main()
    worker.run({name = resources.SWEEPER, demand = true, active = service.pending, exits = true, changes = attempt_feed.SUPERVISION.tables, change_ops = attempt_feed.SUPERVISION.ops,
        calls = attempt_feed.calls_for_sweep,
        pass = function(): boolean
            local swept = service.sweep()
            if swept.ok and not watch(swept) then swept = service.sweep() end
            return swept.ok
        end})
end
return {main = main}

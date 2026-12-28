-- SPDX-License-Identifier: MIT
-- What the fixture runner service does to the attempts of the runners it
-- watches: a registered watcher hears of it.
local process = require("process")
local reasons = require("reasons")
local M = {}
M.WATCHER = "bee.test.runners.watcher"
function M.runners(): {[string]: string} return {} end
-- The cause is what placement records of the EXIT result, as the product's.
function M.runner_ended(attempt_id: string, runner: string, ended: unknown, cancelled: boolean?)
    local cause = reasons.recorded(attempt_id, "process_end", ended, cancelled)
    local watcher = process.registry.lookup(M.WATCHER, process.registry.LOCAL)
    if watcher then process.send(tostring(watcher), "bee.test.runner.ended", {attempt_id = attempt_id, runner = runner, cause = cause, cancelled = cancelled == true}) end
end
return M

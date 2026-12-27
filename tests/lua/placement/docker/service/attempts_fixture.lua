-- SPDX-License-Identifier: MIT
-- What the fixture runner service does to the attempts of the runners it
-- watches: a registered watcher hears of it.
local process = require("process")
local M = {}
M.WATCHER = "bee.test.runners.watcher"
function M.runners(): {[string]: string} return {} end
function M.runner_ended(attempt_id: string, runner: string, cause: string)
    local watcher = process.registry.lookup(M.WATCHER, process.registry.LOCAL)
    if watcher then process.send(tostring(watcher), "bee.test.runner.ended", {attempt_id = attempt_id, runner = runner, cause = cause}) end
end
return M

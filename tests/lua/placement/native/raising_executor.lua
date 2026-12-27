-- SPDX-License-Identifier: MIT
-- The native executor, raising while it prepares the child.
local executors = require("executor")
local M = {}
M.CRASH = "fixture executor crashed while it prepared"
function M.executor(): executors.Executor
    local broken = {}
    for name, value in pairs(executors) do broken[name] = value end
    broken.prepare = function() error(M.CRASH) end
    return broken :: executors.Executor
end
return M

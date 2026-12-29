-- SPDX-License-Identifier: MIT
-- One reconcile pass, run by suites while the worker service is stopped.
local reconcile = require("reconcile")

local function drain(): boolean
    return reconcile.drain()
end

return {drain = drain}

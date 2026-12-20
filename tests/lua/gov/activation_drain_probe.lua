-- SPDX-License-Identifier: MIT
-- One pass of the reconcile worker, which the suites run themselves while the
-- worker service stays stopped.
local reconcile = require("reconcile")

local function drain(): boolean
    return reconcile.drain()
end

local function pending(): boolean
    return reconcile.backlog()
end

return {drain = drain, pending = pending}

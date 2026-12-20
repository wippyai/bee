-- SPDX-License-Identifier: MIT
-- One pass of the reconcile worker, which the suites run themselves while the
-- worker service stays stopped.
local reconcile = require("reconcile")

local function drain(): {reconcile.Outcome}
    local outcomes, pass_error = reconcile.drain()
    if not outcomes then error(tostring(pass_error)) end
    return outcomes
end

local function pending(): integer
    local n, err = reconcile.backlog()
    if not n then error(tostring(err)) end
    return n
end

return {drain = drain, pending = pending}

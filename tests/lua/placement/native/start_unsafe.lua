-- SPDX-License-Identifier: MIT
local operations = require("operations")
local M = {}
function M.unsafe(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:unsafe_runner")
end
function M.unclaimed(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:crashing_runner")
end
return M

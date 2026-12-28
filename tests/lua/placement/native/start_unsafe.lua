-- SPDX-License-Identifier: MIT
-- A start whose runner has the failing executor, and one whose runner raises
-- before it claims the attempt.
local operations = require("operations")
local M = {}
function M.unsafe(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:unsafe_runner")
end
function M.unclaimed(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:crashing_runner")
end
return M

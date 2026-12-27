-- SPDX-License-Identifier: MIT
-- A start whose runner is the raising one.
local operations = require("operations")
return {run = function(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:raising_runner")
end}

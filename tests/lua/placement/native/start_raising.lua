-- SPDX-License-Identifier: MIT
local operations = require("operations")
return {run = function(request: unknown): operations.Reply
    return operations.start_local(request, "bee.tests.placement.native:raising_runner")
end}

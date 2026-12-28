-- SPDX-License-Identifier: MIT
-- The window constructors with a native executor that refuses the terminal
-- with a cause that carries the sentinels.
local window = require("window")
local unsafe = require("unsafe")
local M = {}
function M.constructors()
    return {["bee.placement.native.binding:binding"] = function(attempt_id: string, options: unknown)
        return window.open_local(attempt_id, options, unsafe.executor())
    end}
end
return M

-- SPDX-License-Identifier: MIT
-- A window whose terminal the failing executor refuses.
local window = require("window")
local unsafe = require("unsafe")
local bounds = require("bounds")
return {run = function(value: unknown): {refused: string}
    local object = assert(bounds.object(value))
    local id = assert(bounds.id(object.attempt_id))
    local _, refused = window.open_local(id, {width = 80, height = 24, term = "xterm"}, unsafe.executor())
    return {refused = tostring(refused)}
end}

-- SPDX-License-Identifier: MIT
-- A window of the failing executor: its terminal is refused, or raises on input.
local window = require("window")
local unsafe = require("unsafe")
local bounds = require("bounds")
return {run = function(value: unknown): {refused: string?, raised: string?}
    local object = assert(bounds.object(value))
    local id = assert(bounds.id(object.attempt_id))
    local opened, refused = window.open_local(id, {width = 80, height = 24, term = "xterm"}, unsafe.executor())
    if not opened then return {refused = tostring(refused)} end
    local sent, raised = pcall(function() opened:send({type = "paste", text = "a"}) end)
    assert(not sent, "the window took the input")
    return {raised = tostring(raised)}
end}

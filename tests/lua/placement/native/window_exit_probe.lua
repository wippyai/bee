-- SPDX-License-Identifier: MIT
local window = require("window")

local function main(attempt: string)
    local terminal = assert(window.open(attempt, {width = 80, height = 24, term = "xterm-256color"}))
    assert(terminal:send({type = "key", key = "", key_type = "enter", action = "press"}))
    local result = assert((terminal:done():receive()))
    assert(terminal:finish(result))
end

return {main = main}

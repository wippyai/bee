-- SPDX-License-Identifier: MIT
local tty = require("tty")
local utf8_text = require("utf8_text")
local M = {}

-- One line without control, invisible or non-text bytes.
function M.line(value: string): string
    local plain = utf8_text.valid(value)
    if plain:find("\27", 1, true) then plain = tty.text.plain(plain) end
    return utf8_text.visible((plain:gsub("\194[\128-\159]", " "):gsub("%c", " ")))
end
return M

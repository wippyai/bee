-- SPDX-License-Identifier: MIT
-- A line of a failure's text as it is kept and drawn.
local tty = require("tty")
local utf8_text = require("utf8_text")
local M = {}

-- line is value as one line without control sequences, control characters,
-- invisible formatting characters or bytes that are no text.
function M.line(value: string): string
    local plain = utf8_text.valid(value)
    if plain:find("\27", 1, true) then plain = tty.text.plain(plain) end
    return utf8_text.visible((plain:gsub("\194[\128-\159]", " "):gsub("%c", " ")))
end
return M

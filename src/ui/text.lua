-- MIT. Foreign display text: control characters replaced, length bounded.
local utf8_text = require("utf8_text")
local M = {}
function M.bound(value: unknown, limit: integer): string
    local raw = value == nil and "" or tostring(value)
    local clean = raw:gsub("[%z\1-\31\127]", " ")
    if #clean <= limit then return clean end
    return utf8_text.cut(clean, limit) .. "…"
end
-- A count with its noun: "1 client", "2 clients".
function M.counted(count: integer, one: string, many: string?): string
    return tostring(count) .. " " .. (count == 1 and one or many or one .. "s")
end
return M

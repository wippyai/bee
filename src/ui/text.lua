-- MIT. Display text from another authority: every control character
-- replaced, the length bounded on a character boundary. Grants nothing.
local utf8_text = require("utf8_text")
local M = {}
function M.bound(value: unknown, limit: integer): string
    local raw = value == nil and "" or tostring(value)
    local clean = raw:gsub("[%z\1-\31\127]", " ")
    if #clean <= limit then return clean end
    return utf8_text.cut(clean, limit) .. "…"
end
return M

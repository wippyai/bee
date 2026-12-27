-- SPDX-License-Identifier: MIT
-- Byte bounds of UTF-8 text.
local M = {}
-- cut is the longest prefix of value within limit bytes that ends on a
-- character boundary.
function M.cut(value: string, limit: integer): string
    if limit <= 0 then return "" end
    if #value <= limit then return value end
    local cut = limit
    while cut > 0 and value:byte(cut + 1) >= 0x80 and value:byte(cut + 1) < 0xC0 do cut = cut - 1 end
    return value:sub(1, cut)
end
return M

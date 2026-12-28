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
-- Characters that draw nothing or change how the text around them reads:
-- bidirectional controls, joiners, fillers, variation selectors and tags.
local INVISIBLE: {{integer}} = {{0x00AD, 0x00AD}, {0x034F, 0x034F}, {0x061C, 0x061C}, {0x115F, 0x1160}, {0x17B4, 0x17B5},
    {0x180B, 0x180F}, {0x200B, 0x200F}, {0x2028, 0x202E}, {0x2060, 0x206F}, {0x3164, 0x3164}, {0xFE00, 0xFE0F},
    {0xFEFF, 0xFEFF}, {0xFFA0, 0xFFA0}, {0xFFF0, 0xFFFB}, {0x1BCA0, 0x1BCA3}, {0x1D173, 0x1D17A}, {0xE0000, 0xE0FFF}}

local function hidden(sequence: string): boolean
    local lead = sequence:byte(1)
    local code = lead >= 0xF0 and lead - 0xF0 or lead >= 0xE0 and lead - 0xE0 or lead - 0xC0
    for index = 2, #sequence do code = code * 64 + sequence:byte(index) - 0x80 end
    for _, range in ipairs(INVISIBLE) do
        if code >= range[1] and code <= range[2] then return true end
    end
    return false
end

-- visible is value without its invisible formatting characters.
function M.visible(value: string): string
    return (value:gsub("[\194-\244][\128-\191]+", function(sequence: string): string
        return hidden(sequence) and "" or sequence
    end))
end
return M

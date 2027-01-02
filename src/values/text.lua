-- SPDX-License-Identifier: MIT
-- UTF-8 byte bounds.
local M = {}
-- Longest prefix within limit ending on a character boundary.
function M.cut(value: string, limit: integer): string
    if limit <= 0 then return "" end
    if #value <= limit then return value end
    local cut = limit
    while cut > 0 and value:byte(cut + 1) >= 0x80 and value:byte(cut + 1) < 0xC0 do cut = cut - 1 end
    return value:sub(1, cut)
end
-- Longest suffix within limit starting on a boundary.
function M.tail(value: string, limit: integer): string
    if limit <= 0 then return "" end
    if #value <= limit then return value end
    local from = #value - limit + 1
    while from <= #value and value:byte(from) >= 0x80 and value:byte(from) < 0xC0 do from = from + 1 end
    return value:sub(from)
end
-- Length of the well-formed non-ASCII character at index.
local function sequence_length(value: string, index: integer): integer?
    local lead = value:byte(index)
    local length: integer, low, high = 0, 0x80, 0xBF
    if lead >= 0xC2 and lead <= 0xDF then length = 2
    elseif lead >= 0xE0 and lead <= 0xEF then
        length = 3
        if lead == 0xE0 then low = 0xA0 elseif lead == 0xED then high = 0x9F end
    elseif lead >= 0xF0 and lead <= 0xF4 then
        length = 4
        if lead == 0xF0 then low = 0x90 elseif lead == 0xF4 then high = 0x8F end
    else
        return nil
    end
    for offset = 1, length - 1 do
        local byte = value:byte(index + offset)
        if not byte or byte < low or byte > high then return nil end
        low, high = 0x80, 0xBF
    end
    return length
end

-- Replaces stray bytes with U+FFFD.
function M.valid(value: string): string
    return (value:gsub("[\128-\255]+", function(run: string): string
        local parts: {string} = {}
        local index = 1
        while index <= #run do
            local length = sequence_length(run, index)
            if length then parts[#parts + 1] = run:sub(index, index + length - 1)
            else parts[#parts + 1] = "\239\191\189" end
            index = index + (length or 1)
        end
        return table.concat(parts)
    end))
end
-- Invisible or direction-changing characters: bidi controls, joiners, fillers,
-- variation selectors and tags.
local INVISIBLE: {{integer}} = {{0x00AD, 0x00AD}, {0x034F, 0x034F}, {0x061C, 0x061C}, {0x115F, 0x1160}, {0x17B4, 0x17B5},
    {0x180B, 0x180F}, {0x200B, 0x200F}, {0x2028, 0x202E}, {0x2060, 0x206F}, {0x3164, 0x3164}, {0xFE00, 0xFE0F},
    {0xFEFF, 0xFEFF}, {0xFFA0, 0xFFA0}, {0xFFF0, 0xFFFB}, {0x1BCA0, 0x1BCA3}, {0x1D173, 0x1D17A}, {0xE0000, 0xE0FFF}}

local function codepoint(sequence: string): integer
    local lead = sequence:byte(1)
    local code = lead >= 0xF0 and lead - 0xF0 or lead >= 0xE0 and lead - 0xE0 or lead - 0xC0
    for index = 2, #sequence do code = code * 64 + sequence:byte(index) - 0x80 end
    return code
end
local function hidden(sequence: string): boolean
    local code = codepoint(sequence)
    for _, range in ipairs(INVISIBLE) do
        if code >= range[1] and code <= range[2] then return true end
    end
    return false
end

-- One line of a file as a person reads it before approving it: tabs widened,
-- control and invisible characters spelled out.
function M.spelled(line: string): string
    local printable = line:gsub("\t", "    "):gsub("[%z\1-\31\127]", function(byte: string): string
        return string.format("\\x%02X", byte:byte())
    end)
    return (printable:gsub("[\194-\244][\128-\191]+", function(sequence: string): string
        local code = codepoint(sequence)
        if code >= 0xA0 and not hidden(sequence) then return sequence end
        return string.format("<U+%04X>", code)
    end))
end
function M.visible(value: string): string
    return (value:gsub("[\194-\244][\128-\191]+", function(sequence: string): string
        return hidden(sequence) and "" or sequence
    end))
end
return M

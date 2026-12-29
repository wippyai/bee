-- MIT. Deterministic presentation names of opaque ids, for display only.
local M = {}

local ADJECTIVES: {string} = {
    "Amber", "Brisk", "Bright", "Calm", "Clever", "Cosmic", "Daring", "Gentle",
    "Hidden", "Jolly", "Kind", "Lively", "Misty", "Nimble", "Quiet", "Radiant",
    "Silver", "Sunny", "Velvet", "Wandering",
}
local NOUNS: {string} = {
    "Luna", "Comet", "Meadow", "Otter", "Puddle", "Robin", "Willow", "Aurora",
    "Clover", "Ember", "Fox", "Harbor", "Kite", "Maple", "Nova", "Orbit",
    "Pebble", "Quill", "River", "Starling",
}

local function seed(value: string): (integer, integer)
    -- Steps stay within exact IEEE-754 integers for identical results across runtimes.
    local first, second = 17, 31
    for index = 1, #value do
        local byte = string.byte(value, index) or 0
        first = (first * 257 + byte) % 1000000007
        second = (second * 263 + byte + index) % 1000000009
    end
    return first, second
end

local function identity_suffix(first: integer, second: integer): string
    -- A compact stable fragment; technical details keep the full ID.
    local value = (first * 1000003 + second) % 4294967296
    return string.format("%08x", value)
end

function M.label(value: string): string
    if value == "" or value:find("%c") then return "Unknown" end
    local first, second = seed(value)
    local friendly = ADJECTIVES[(first % #ADJECTIVES) + 1] .. " " .. NOUNS[(second % #NOUNS) + 1]
    return friendly .. " · " .. identity_suffix(first, second)
end

-- Each ID's alias is independent of which others are shown.
function M.labels(values: {string}): {[string]: string}
    local result: {[string]: string} = {}
    for _, value in ipairs(values) do
        if type(value) == "string" and value ~= "" then result[value] = M.label(value) end
    end
    return result
end

return M

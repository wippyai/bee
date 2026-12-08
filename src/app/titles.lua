-- MIT. The one builder of session and agent labels: parts joined by " · ",
-- each part trimmed, none empty.
local M = {}

local SEPARATOR = " · "
local DOT = "\194\183"

local function trimmed(value: string): string
    return (value:gsub("^%s+", ""):gsub("%s+$", ""))
end

-- join drops absent and blank parts and joins the rest with the separator.
function M.join(parts: {string?}): string
    local kept: {string} = {}
    for index = 1, #parts do
        local part = parts[index]
        if type(part) == "string" then
            local plain = trimmed(part)
            if plain ~= "" then kept[#kept + 1] = plain end
        end
    end
    return table.concat(kept, SEPARATOR)
end

-- clean rebuilds a label that already holds separators, so one with a blank
-- part or a dangling separator reads as its parts alone; a machine part
-- ("on bee-a") continues the name before it.
function M.clean(label: string): string
    local parts: {string} = {}
    local from = 1
    while true do
        local at = label:find(DOT, from, true)
        if not at then break end
        parts[#parts + 1] = label:sub(from, at - 1)
        from = at + #DOT
    end
    parts[#parts + 1] = label:sub(from)
    local kept: {string} = {}
    for _, part in ipairs(parts) do
        local plain = trimmed(part)
        if #kept > 0 and plain:sub(1, 3) == "on " then kept[#kept] = trimmed(kept[#kept]) .. " " .. plain
        else kept[#kept + 1] = part end
    end
    return M.join(kept)
end

return M

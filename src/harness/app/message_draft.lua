-- MIT. The message being written to an agent session: typed characters and
-- pasted text, edited at a cursor. A paste of more than CHIP_LINES lines or
-- CHIP_BYTES bytes stands in the draft as one chip that shows only its label,
-- edits as one unit and sends its full text in place. An opened chip shows
-- its text read-only until it is closed.
local tty = require("tty")
local M = {}
M.CHIP_LINES = 3
M.CHIP_BYTES = 800
type Paste = {number: integer, text: string, lines: integer}
-- A unit is one character, or one chip; the cursor stands after its first
-- cursor units.
type Unit = {text: string, paste: Paste?}
-- limit is the most bytes the whole message holds; chips is whether a large
-- paste becomes a chip; shown is the chip whose text is open, scrolled to
-- offset lines.
type Draft = {units: {Unit}, cursor: integer, bytes: integer, limit: integer, chips: boolean, pastes: integer, shown: Paste?, offset: integer}

local function line_count(value: string): integer
    local _, breaks = value:gsub("\n", "")
    if value:sub(-1) ~= "\n" then breaks = breaks + 1 end
    return math.floor(breaks)
end

local function size(bytes: integer): string
    if bytes < 1024 then return tostring(bytes) .. " B" end
    return string.format("%.1f KB", bytes / 1024)
end

-- describe names a chip: its number, lines and size.
function M.describe(paste: Paste): string
    return "Pasted text #" .. tostring(paste.number) .. " · " .. tostring(paste.lines) .. (paste.lines == 1 and " line" or " lines")
        .. " · " .. size(#paste.text)
end

-- label is what a chip shows in place of its text.
function M.label(paste: Paste): string
    return "[" .. M.describe(paste) .. "]"
end

local function characters(value: string): {Unit}
    local units: {Unit} = {}
    for character in value:gmatch("[^\128-\191]?[\128-\191]*") do if character ~= "" then units[#units + 1] = {text = character} end end
    return units
end

-- new is a draft of at most limit bytes holding value as typed text.
function M.new(limit: integer, chips: boolean, value: string?): Draft
    local units = characters(value or "")
    return {units = units, cursor = #units, bytes = #(value or ""), limit = limit, chips = chips, pastes = 0, offset = 0}
end

-- text is the message the draft sends: each chip's full text in its place.
function M.text(draft: Draft): string
    local out: {string} = {}
    for index, unit in ipairs(draft.units) do out[index] = unit.text end
    return table.concat(out)
end

function M.empty(draft: Draft): boolean return #draft.units == 0 end

-- clear empties the draft and numbers its next chip from one.
function M.clear(draft: Draft)
    draft.units, draft.cursor, draft.bytes, draft.pastes, draft.shown, draft.offset = {}, 0, 0, 0, nil, 0
end

-- selected is the chip right after the cursor.
function M.selected(draft: Draft): Paste?
    local unit = draft.units[draft.cursor + 1]
    return unit and unit.paste
end

local function insert(draft: Draft, added: {Unit}, bytes: integer, verb: string): (boolean, string?)
    if draft.bytes + bytes > draft.limit then
        return false, verb .. " of " .. tostring(bytes) .. " bytes refused: the draft holds " .. tostring(draft.bytes) .. " of at most " .. tostring(draft.limit) .. " bytes"
    end
    local units: {Unit} = {}
    for index = 1, draft.cursor do units[index] = draft.units[index] end
    for _, unit in ipairs(added) do units[#units + 1] = unit end
    for index = draft.cursor + 1, #draft.units do units[#units + 1] = draft.units[index] end
    draft.units, draft.cursor, draft.bytes = units, draft.cursor + #added, draft.bytes + bytes
    return true, nil
end

local function paste(draft: Draft, raw: string): (boolean, string?)
    local value = raw:gsub("\r\n?", "\n")
    if value == "" then return false, nil end
    local lines = line_count(value)
    if not draft.chips or (lines <= M.CHIP_LINES and #value <= M.CHIP_BYTES) then return insert(draft, characters(value), #value, "Paste") end
    local chip: Paste = {number = draft.pastes + 1, text = value, lines = lines}
    local inserted, refused = insert(draft, {{text = value, paste = chip}}, #value, "Paste")
    if inserted then draft.pastes = chip.number end
    return inserted, refused
end

-- edit applies one input event: printable keys and pastes insert at the
-- cursor, Backspace and Delete remove the character or whole chip before or
-- after it, Left, Right, Home and End move it, and Ctrl+U clears the draft.
-- It returns whether the draft changed and, for an insertion past the limit,
-- which leaves the draft as it was, why it was refused.
function M.edit(draft: Draft, event: {[string]: unknown}): (boolean, string?)
    if event.type == "paste" then return paste(draft, tostring(event.text)) end
    if event.type ~= "key" or event.action ~= "press" then return false, nil end
    local name, key = tostring(event.key_type), tostring(event.key)
    if event.ctrl == true then
        if key ~= "u" or M.empty(draft) then return false, nil end
        M.clear(draft)
        return true, nil
    end
    local last = #draft.units
    local moves: {[string]: integer} = {left = math.max(0, draft.cursor - 1), right = math.min(last, draft.cursor + 1), home = 0, ["end"] = last}
    local target = moves[name]
    if target then
        local moved = target ~= draft.cursor
        draft.cursor = target
        return moved, nil
    end
    if name == "backspace" or name == "backspace2" or name == "delete" then
        local at = name == "delete" and draft.cursor + 1 or draft.cursor
        if at < 1 or at > last then return false, nil end
        draft.bytes = draft.bytes - #table.remove(draft.units, at).text
        draft.cursor = name == "delete" and draft.cursor or at - 1
        return true, nil
    end
    if event.alt == true then return false, nil end
    local typed = name == "space" and " " or key
    if typed == "" or typed:find("%c") then return false, nil end
    return insert(draft, characters(typed), #typed, "Typing")
end

-- shown is the units from first to last as a row shows them.
local function shown(draft: Draft, first: integer, last: integer): string
    local out: {string} = {}
    for index = first, last do
        local unit = draft.units[index]
        out[#out + 1] = unit.paste and M.label(unit.paste) or unit.text == "\n" and "↵" or (unit.text:gsub("%c", " "))
    end
    return table.concat(out)
end

-- line is the draft as one row of at most room cells: chips by their labels
-- and the cursor as a bar, scrolled to keep the cursor in view.
function M.line(draft: Draft, room: integer): string
    local before, after = shown(draft, 1, draft.cursor), shown(draft, draft.cursor + 1, #draft.units)
    local space = math.floor(math.max(1, room - 1))
    local before_width, after_width = tty.text.width(before), tty.text.width(after)
    if before_width + after_width > space then
        local after_kept = math.floor(math.min(after_width, math.max(space - before_width, space // 3)))
        local before_kept = math.floor(math.min(before_width, space - after_kept))
        before = tty.text.cut(before, before_width - before_kept, before_width)
        after = tty.text.cut(after, 0, after_kept)
    end
    return before .. "▏" .. after
end

-- open shows the selected chip's text; it is false when no chip is selected.
function M.open(draft: Draft): boolean
    local selected = M.selected(draft)
    if not selected then return false end
    draft.shown, draft.offset = selected, 0
    return true
end

-- preview_input applies one event while a chip's text is shown: Up, Down and
-- the page keys scroll it, Esc or Enter closes it, and no key or paste edits
-- the draft. It returns false for any other event and when no chip's text is
-- shown.
function M.preview_input(draft: Draft, event: {[string]: unknown}): boolean
    local open = draft.shown
    if not open then return false end
    if event.type ~= "key" and event.type ~= "paste" then return false end
    if event.type == "paste" or event.action ~= "press" then return true end
    local name = tostring(event.key_type)
    local step = name == "up" and -1 or name == "down" and 1 or name == "pgup" and -10 or name == "pgdown" and 10 or 0
    if name == "esc" or name == "escape" or name == "enter" then draft.shown, draft.offset = nil, 0
    elseif step ~= 0 then draft.offset = math.floor(math.max(0, math.min(open.lines - 1, draft.offset + step))) end
    return true
end
return M

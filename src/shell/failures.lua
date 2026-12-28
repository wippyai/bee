-- SPDX-License-Identifier: MIT
-- Recent failures: the panel the node's own shell draws over its desktop to
-- show the person the causes the node kept, newest first, with the raw cause
-- of the selected one. It is part of the shell's screen, never an app's
-- viewport. Every text it shows is stripped of control sequences and invisible
-- formatting characters, and every entry is named by its subject's identity
-- beside its title.
local tty = require("tty")
local time = require("time")
local frame = require("frame")
local wrap = require("wrap")
local utf8_text = require("utf8_text")
local M = {}
M.UNAVAILABLE = "Diagnostics are unavailable: the node cannot use its failure store"
type Entry = {kind: string, id: string, label: string, reason: string, cause: string, truncated: boolean, recorded_at: integer}
-- offset is the first listed entry, scroll the first shown line of the
-- selected cause.
type Panel = {entries: {Entry}, loaded: boolean, problem: string?, selected: integer, offset: integer, scroll: integer}
-- The columns and rows the panel takes, shared by drawing and input.
type Layout = {x: integer, y: integer, width: integer, height: integer, listed: integer, detail: integer, room: integer}

function M.new(): Panel
    return {entries = {}, loaded = false, problem = nil, selected = 1, offset = 0, scroll = 0}
end

local function identity(entry: Entry): string
    return entry.kind .. "\n" .. entry.id .. "\n" .. tostring(entry.recorded_at)
end

-- loaded takes the node's answer and keeps the selection on its entry.
function M.loaded(panel: Panel, entries: {Entry}, problem: string?)
    local chosen = panel.entries[panel.selected]
    local key = chosen and identity(chosen) or nil
    panel.entries, panel.problem, panel.loaded = entries, problem, true
    panel.selected, panel.offset = 1, 0
    local kept = false
    for index, entry in ipairs(entries) do
        if key and identity(entry) == key then panel.selected, kept = index, true end
    end
    if not kept then panel.scroll = 0 end
end

local function clean(value: string): string
    local plain = value
    if plain:find("\27", 1, true) then plain = tty.text.plain(plain) end
    return utf8_text.visible((plain:gsub("\194[\128-\159]", " "):gsub("%c", " ")))
end

local function layout(width: integer, height: integer): Layout
    local tall = math.floor(math.max(0, height - 1))
    local listed = math.floor(math.max(1, (tall - 4) // 3))
    return {x = 1, y = 2, width = width, height = tall, listed = listed,
        detail = math.floor(math.max(0, tall - listed - 5)), room = math.floor(math.max(1, width - 4))}
end

-- cause_lines are the selected cause as rows that fit, each line of the text
-- starting its own.
local function cause_lines(entry: Entry, room: integer): {string}
    local rows: {string} = {}
    for line in (entry.cause .. "\n"):gmatch("(.-)\n") do
        for _, row in ipairs(wrap.lines(clean(line), room)) do rows[#rows + 1] = row end
    end
    if entry.truncated then rows[#rows + 1] = "(cut at 4 KiB)" end
    return rows
end

-- short keeps both ends of a long identity, so a list row still tells
-- subjects apart.
local function short(id: string): string
    if #id <= 24 then return clean(id) end
    return clean(utf8_text.cut(id, 12) .. "…" .. id:sub(-8))
end

local function when(entry: Entry): string
    return time.unix(entry.recorded_at // 1000, 0):utc():format("01-02 15:04:05")
end

function M.draw(painter: frame.Painter, width: integer, height: integer, panel: Panel)
    local shape = layout(width, height)
    if shape.height < 1 or width < 1 then return end
    local theme = painter.theme
    for row = shape.y, shape.y + shape.height - 1 do frame.fill(painter, row) end
    local count = panel.loaded and tostring(#panel.entries) or "…"
    local inner = frame.panel(painter, {x = 2, y = shape.y, width = math.floor(math.max(1, width - 2)), height = shape.height},
        "Recent failures", count)
    local function put(row: integer, value: string, color: string?)
        if row < shape.y + shape.height then frame.put(painter, inner.x, row, tty.text.truncate(value, shape.room, "…"), shape.room, color or theme.text) end
    end
    if panel.problem then put(inner.y, clean(panel.problem), theme.error)
    elseif not panel.loaded then put(inner.y, "Reading the node's failures…", theme.muted)
    elseif #panel.entries == 0 then put(inner.y, "Nothing has failed on this node", theme.muted)
    else
        local offset = panel.offset
        if panel.selected <= offset then offset = panel.selected - 1 end
        if panel.selected > offset + shape.listed then offset = panel.selected - shape.listed end
        panel.offset = math.floor(math.max(0, offset))
        for slot = 1, shape.listed do
            local index = panel.offset + slot
            local entry = panel.entries[index]
            if not entry then break end
            local mark = index == panel.selected and "> " or "  "
            put(inner.y + slot - 1, mark .. when(entry) .. " UTC  " .. short(entry.id) .. "  " .. clean(entry.label) .. " · " .. clean(entry.reason),
                index == panel.selected and theme.accent or theme.text)
        end
        local entry = panel.entries[panel.selected]
        if entry then
            local top = inner.y + shape.listed
            put(top, clean(entry.label) .. " · " .. clean(entry.reason), theme.muted)
            put(top + 1, entry.kind .. " " .. clean(entry.id), theme.muted)
            local rows = cause_lines(entry, shape.room)
            panel.scroll = math.floor(math.max(0, math.min(panel.scroll, #rows - shape.detail)))
            for slot = 1, shape.detail do
                local row = rows[panel.scroll + slot]
                if not row then break end
                put(top + 1 + slot, row)
            end
        end
    end
    if shape.height >= 3 then
        frame.put(painter, inner.x, shape.y + shape.height - 1, "↑↓ select · PgUp PgDn scroll the cause · Esc close", shape.room, theme.muted)
    end
end

local function select(panel: Panel, index: integer)
    local chosen = math.floor(math.max(1, math.min(#panel.entries, index)))
    if chosen ~= panel.selected then panel.selected, panel.scroll = chosen, 0 end
end

-- respond takes one terminal event while the panel is open and reports whether
-- it closes.
function M.respond(panel: Panel, width: integer, height: integer, event: unknown): boolean
    if type(event) ~= "table" then return false end
    local shape = layout(width, height)
    local page = math.floor(math.max(1, shape.detail - 1))
    if event.type == "key" and event.action ~= "release" then
        local key = event.key_type
        if key == "esc" or key == "escape" then return true end
        if key == "up" then select(panel, panel.selected - 1)
        elseif key == "down" then select(panel, panel.selected + 1)
        elseif key == "home" then select(panel, 1)
        elseif key == "end" then select(panel, #panel.entries)
        elseif key == "pgup" then panel.scroll = math.floor(math.max(0, panel.scroll - page))
        elseif key == "pgdown" then panel.scroll = panel.scroll + page end
    elseif event.type == "mouse" then
        if event.action == "wheel" then
            local up = event.button == "wheel_up" or event.button == "up"
            panel.scroll = math.floor(math.max(0, panel.scroll + (up and -1 or 1)))
        elseif event.action == "press" and event.button == "left" then
            local slot = math.floor(tonumber(event.y) or 0) - shape.y
            if slot >= 1 and slot <= shape.listed and panel.entries[panel.offset + slot] then select(panel, panel.offset + slot) end
        end
    end
    return false
end
return M

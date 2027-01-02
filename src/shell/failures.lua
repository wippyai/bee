-- SPDX-License-Identifier: MIT
-- Content of the Recent failures window of the node's own shell: kept causes
-- newest first with the selected raw cause. The shell draws it; no app holds it.
-- Text is stripped of control and invisible characters and entries carry the
-- subject identity.
local tty = require("tty")
local time = require("time")
local frame = require("frame")
local wrap = require("wrap")
local utf8_text = require("utf8_text")
local diagnostic_text = require("diagnostic_text")
local appearance = require("appearance")
local clean = diagnostic_text.line
local M = {}
M.TITLE = "Recent failures"
M.UNAVAILABLE = "Diagnostics are unavailable: the node cannot use its failure store"
type Entry = {kind: string, id: string, label: string, reason: string, cause: string, truncated: boolean, recorded_at: integer}
-- offset: first listed entry; scroll: first shown cause line.
type Panel = {entries: {Entry}, loaded: boolean, problem: string?, selected: integer, offset: integer, scroll: integer,
    menu: frame.Menu}
-- Shared by drawing and input, in window content cells.
type Layout = {top: integer, listed: integer, detail: integer, room: integer}

local HINTS = frame.hints({{key = "↑↓", verb = "select"}, {key = "PgUp/PgDn", verb = "scroll"}, {key = "Esc/Ctrl+W", verb = "close"}})

function M.new(): Panel
    return {entries = {}, loaded = false, problem = nil, selected = 1, offset = 0, scroll = 0, menu = frame.menu()}
end

local function identity(entry: Entry): string
    return entry.kind .. "\n" .. entry.id .. "\n" .. tostring(entry.recorded_at)
end

-- Keeps the selection on its entry.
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

-- Header, then the list, the selected identity, its cause and the footer.
local function layout(width: integer, height: integer): Layout
    local listed = math.floor(math.max(1, (height - 5) // 3))
    return {top = 3, listed = listed, detail = math.floor(math.max(0, height - listed - 7)),
        room = math.floor(math.max(1, width - 2))}
end

-- The selected cause wrapped per line.
local function cause_lines(entry: Entry, room: integer): {string}
    local rows: {string} = {}
    for line in (entry.cause .. "\n"):gmatch("(.-)\n") do
        for _, row in ipairs(wrap.lines(clean(line), room)) do rows[#rows + 1] = row end
    end
    if entry.truncated then rows[#rows + 1] = "(cut at 4 KiB)" end
    return rows
end

-- Keeps both ends of a long identity.
local function short(id: string): string
    if #id <= 24 then return clean(id) end
    return clean(utf8_text.cut(id, 12) .. "…" .. utf8_text.tail(id, 8))
end

local function when(entry: Entry): string
    return time.unix(entry.recorded_at // 1000, 0):utc():format("01-02 15:04:05")
end

function M.draw(width: integer, height: integer, preferences: appearance.Preferences, panel: Panel): frame.View
    local shape = layout(width, height)
    local painter = frame.new(width, height, preferences)
    local theme = painter.theme
    local count = ""
    if panel.loaded and not panel.problem then count = #panel.entries == 1 and "1 kept" or tostring(#panel.entries) .. " kept" end
    frame.header(painter, "RECENT FAILURES", count)
    local function put(row: integer, value: string, color: string?)
        if row < height - 1 then frame.put(painter, 2, row, tty.text.truncate(value, shape.room, "…"), shape.room, color or theme.text) end
    end
    if panel.problem then put(shape.top, clean(panel.problem), theme.error)
    elseif not panel.loaded then put(shape.top, "Reading the node's failures…", theme.muted)
    elseif #panel.entries == 0 then put(shape.top, "Nothing has failed on this node", theme.muted)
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
            put(shape.top + slot - 1, mark .. when(entry) .. " UTC  " .. short(entry.id) .. "  " .. clean(entry.label) .. " · " .. clean(entry.reason),
                index == panel.selected and theme.accent or theme.text)
        end
        local entry = panel.entries[panel.selected]
        if entry then
            local top = shape.top + shape.listed + 1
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
    frame.footer(painter, "", HINTS)
    local view: frame.View = {rows = {}, hits = painter.hits, controls = frame.controls(painter)}
    view.rows = frame.rows(painter)
    frame.render(view, panel.menu, preferences)
    return view
end

local function select(panel: Panel, index: integer)
    local chosen = math.floor(math.max(1, math.min(#panel.entries, index)))
    if chosen ~= panel.selected then panel.selected, panel.scroll = chosen, 0 end
end

local function scroll(panel: Panel, step: integer)
    panel.scroll = math.floor(math.max(0, panel.scroll + step))
end

-- Takes an event in window content cells and reports whether the window closes.
-- With one entry the arrows scroll its cause.
function M.respond(panel: Panel, width: integer, height: integer, value: unknown): boolean
    local event, handled = frame.route(panel.menu, value, false)
    if handled or not event then return false end
    local shape = layout(width, height)
    local page = math.floor(math.max(1, shape.detail - 1))
    local single = #panel.entries == 1
    if event.type == "key" and event.action ~= "release" then
        local key = event.key_type
        if key == "esc" or key == "escape" then return true end
        if key == "up" then
            if single then scroll(panel, -1) else select(panel, panel.selected - 1) end
        elseif key == "down" then
            if single then scroll(panel, 1) else select(panel, panel.selected + 1) end
        elseif key == "home" then select(panel, 1)
        elseif key == "end" then select(panel, #panel.entries)
        elseif key == "pgup" then scroll(panel, -page)
        elseif key == "pgdown" then scroll(panel, page) end
    elseif event.type == "mouse" then
        if event.action == "wheel" then
            scroll(panel, (event.button == "wheel_up" or event.button == "up") and -1 or 1)
        elseif event.action == "press" and event.button == "left" then
            local slot = math.floor(tonumber(event.y) or 0) - shape.top + 1
            if slot >= 1 and slot <= shape.listed and panel.entries[panel.offset + slot] then select(panel, panel.offset + slot) end
        end
    end
    return false
end
return M

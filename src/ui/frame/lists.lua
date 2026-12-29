-- MIT. Scrolling table, tree, inspector and log views over a frame painter; each
-- draws rows first..last and returns the window.
local tty = require("tty")
local appearance = require("appearance")
local paint = require("paint")
local M = {}

type Painter = paint.Painter
type Rect = paint.Rect
type Window = paint.Window
-- width 0 is flexible with min cells (default 8 or the title); narrow canvases use
-- the compact form; align "right" for numbers.
type Column = {title: string, width: integer, align: string?, min: integer?}
-- area confines rows to a region.
type Table = {columns: {Column}, cells: {{string}}, keys: {string}?, kind: string, selected: integer, offset: integer, focused: boolean?,
    area: Rect?}
-- A flattened filtered row; the caller owns expansion.
type TreeRow = {label: string, depth: integer, expandable: boolean?, expanded: boolean?, role: string?, key: string?}
type TreeView = {rows: {TreeRow}, selected: integer, offset: integer, focused: boolean?, area: Rect?}
type Entry = {label: string, value: string, role: string?}
type Inspector = {entries: {Entry}, selected: integer, offset: integer, label_width: integer?, focused: boolean?, area: Rect?}
type LogLine = {text: string, role: string?}
type LogView = {lines: {LogLine}, selected: integer, offset: integer, query: string?, focused: boolean?, area: Rect?}

local function maximum(a: integer, b: integer): integer if a > b then return a end; return b end
local function minimum(a: integer, b: integer): integer if a < b then return a end; return b end

-- nil selects the compact form.
local function column_widths(width: integer, columns: {Column}): {integer}?
    local rest, flexible = width - 2 - 2 * (#columns - 1), 0
    local widths: {integer} = {}
    for index, column in ipairs(columns) do
        widths[index] = column.width > 0 and column.width or maximum(column.min or 8, tty.text.width(column.title))
        rest = rest - widths[index]
        if column.width <= 0 then flexible = flexible + 1 end
    end
    if rest < 0 then return nil end
    local given = 0
    for index, column in ipairs(columns) do
        if column.width <= 0 then
            widths[index] = widths[index] + rest // flexible + (given < rest % flexible and 1 or 0)
            given = given + 1
        end
    end
    return widths
end

local function joined(values: {string}, widths: {integer}, columns: {Column}): string
    local parts: {string} = {}
    for index, value in ipairs(values) do
        parts[#parts + 1] = paint.pad(value, widths[index], columns[index].align)
    end
    return table.concat(parts, "  ")
end

-- Narrow canvases join each row's cells with " · ".
function M.table(painter: Painter, first: integer, last: integer, value: Table): Window
    local count = #value.cells
    if last < first then return {offset = 0, capacity = 0} end
    local area = value.area
    local span = painter.width
    if area then span = area.width + 2 end
    local widths = column_widths(span, value.columns)
    local captions: {string} = {}
    for index, column in ipairs(value.columns) do captions[index] = string.upper(column.title) end
    local caption = ""
    if widths then caption = joined(captions, widths, value.columns)
    else
        caption = captions[1]
        for index = 2, #captions do if captions[index] ~= "" then caption = caption .. " · " .. captions[index] end end
    end
    if area then paint.band(painter, area, first, caption, painter.theme.muted)
    else paint.line(painter, first, caption, painter.theme.muted) end
    local window = paint.window(count, last - first, value.selected, value.offset)
    for slot = 1, window.capacity do
        local index = window.offset + slot
        local cells = value.cells[index]
        if not cells then break end
        local text = ""
        if widths then text = joined(cells, widths, value.columns)
        else
            text = cells[1] or ""
            for column = 2, #cells do if cells[column] ~= "" then text = text .. " · " .. cells[column] end end
        end
        paint.row(painter, first + slot, text, index == value.selected, value.kind, index,
            value.keys and value.keys[index] or "", nil, value.focused, nil, area)
    end
    return window
end

-- Indented with ▾ ▸ markers and "tree" hits.
function M.tree(painter: Painter, first: integer, last: integer, value: TreeView): Window
    local count = #value.rows
    if last < first then return {offset = 0, capacity = 0} end
    local window = paint.window(count, last - first + 1, value.selected, value.offset)
    for slot = 1, window.capacity do
        local index = window.offset + slot
        local row = value.rows[index]
        if not row then break end
        local marker = row.expandable and (row.expanded and "▾ " or "▸ ") or "  "
        local text = string.rep("  ", maximum(0, row.depth)) .. marker .. row.label
        paint.row(painter, first + slot - 1, text, index == value.selected, "tree", index, row.key or "",
            row.role and appearance.role(painter.theme, row.role) or nil, value.focused, nil, value.area)
    end
    return window
end

-- label_width defaults to the widest label capped at a third; "kv" hits.
function M.kv(painter: Painter, first: integer, last: integer, value: Inspector): Window
    local count = #value.entries
    if last < first then return {offset = 0, capacity = 0} end
    local label_width = value.label_width or 0
    if label_width <= 0 then
        for _, entry in ipairs(value.entries) do label_width = maximum(label_width, tty.text.width(entry.label)) end
    end
    local span = value.area and value.area.width or painter.width
    label_width = minimum(label_width, span // 3)
    local window = paint.window(count, last - first + 1, value.selected, value.offset)
    for slot = 1, window.capacity do
        local index = window.offset + slot
        local entry = value.entries[index]
        if not entry then break end
        local y = first + slot - 1
        local text = paint.pad(entry.label, label_width) .. "  " .. entry.value
        paint.row(painter, y, text, index == value.selected, "kv", index, entry.label,
            entry.role and appearance.role(painter.theme, entry.role) or nil, value.focused, nil, value.area)
        if index ~= value.selected then paint.put(painter, value.area and value.area.x or 2, y, paint.pad(entry.label, label_width), label_width, painter.theme.muted) end
    end
    return window
end

-- Highlights case-insensitive query matches on character boundaries.
local function highlighted(painter: Painter, x: integer, y: integer, text: string, room: integer, query: string?, fg: string?, bg: string?)
    if not query or query == "" or room <= 0 then paint.put(painter, x, y, text, room, fg, bg); return end
    local fitted = paint.fit(text, room)
    local haystack = fitted:lower()
    local needle = query:lower()
    local theme = painter.theme
    local column = x
    local budget = room
    local at = 1
    while budget > 0 do
        local found = haystack:find(needle, at, true)
        if not found then
            column = column + paint.put(painter, column, y, fitted:sub(at), budget, fg, bg)
            break
        end
        if found > at then
            local used = paint.put(painter, column, y, fitted:sub(at, found - 1), budget, fg, bg)
            column = column + used
            budget = budget - used
        end
        if budget <= 0 then break end
        local used = paint.put(painter, column, y, fitted:sub(found, found + #query - 1), budget, appearance.selection_text(theme), appearance.selection_background(theme))
        column = column + used
        budget = budget - used
        at = found + maximum(1, #query)
    end
end

-- Virtualized, colored by role with query highlights and "log" hits.
function M.log(painter: Painter, first: integer, last: integer, value: LogView): Window
    local count = #value.lines
    if last < first then return {offset = 0, capacity = 0} end
    local window = paint.window(count, last - first + 1, value.selected, value.offset)
    local confined = value.area
    if confined and (confined.width <= 0 or confined.height <= 0) then return window end
    local theme = painter.theme
    for slot = 1, window.capacity do
        local index = window.offset + slot
        local line = value.lines[index]
        if not line then break end
        local y = first + slot - 1
        local selected = index == value.selected
        local has_focus = value.focused == nil or value.focused
        local fg = line.role and appearance.role(theme, line.role) or theme.text
        local bg = theme.surface
        if selected and has_focus then fg, bg = appearance.selection_text(theme), appearance.selection_background(theme)
        elseif selected then fg = theme.accent end
        local area = value.area
        if area then
            local marker_x = maximum(1, area.x - 1)
            paint.band(painter, area, y, "", fg, bg)
            if selected and marker_x < area.x then paint.put(painter, marker_x, y, paint.MARKER, 1, fg, bg) end
            highlighted(painter, area.x, y, line.text, area.width, value.query, fg, bg)
            paint.add_hit(painter, "log", index, "", marker_x, y, area.x + area.width - marker_x, 1)
        else
            paint.fill(painter, y, bg)
            if selected then paint.put(painter, 1, y, paint.MARKER, 1, fg, bg) end
            highlighted(painter, 2, y, line.text, painter.width - 2, value.query, fg, bg)
            paint.add_hit(painter, "log", index, "", 1, y, painter.width, 1)
        end
    end
    return window
end

return M

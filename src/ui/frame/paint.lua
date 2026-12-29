-- MIT. The frame painter of bee.ui:frame: header, tabs, footer, rows, regions,
-- documents, cards and empty states from semantic roles. Pure; records hits.
--
-- Anatomy: header, optional tabs, work and one footer.
local tty = require("tty")
local appearance = require("appearance")
local M = {}
local RESET = "\27[0m"
local ELLIPSIS = "…"
local MARKER = "›"
M.MARKER = MARKER

type Hit = {kind: string, index: integer, key: string, x: integer, y: integer, width: integer, height: integer}
-- Buttons with a key draw "Key Label"; primary is filled, disabled ones have no hit.
type Button = {kind: string, label: string, enabled: boolean, primary: boolean?, active: boolean?, key: string?, more: boolean?, tab: boolean?}
type Tab = {kind: string, label: string, short: string?}
type Hint = {key: string, verb: string}
-- select is the kind a right click presses to select the row.
type RowActions = {kind: string, index: integer, key: string, actions: {Button}, selected: boolean?, select: string?}
type Controls = {buttons: {Button}, overflow: {Button}, hints: {Hint}, status: string?, rows: {RowActions}}
type Bar = {x: integer, buttons: {Button}}
type Painter = {width: integer, height: integer, theme: appearance.Theme, canvas: tty.Canvas, hits: {Hit}, controls: Controls, bars: {[integer]: Bar}}
type View = {rows: {string}, hits: {Hit}, controls: Controls?}

type Window = {offset: integer, capacity: integer}
type ListCard = {glyph: string, title: string, requester: string, summary: string, meta: string}
-- One-based; width and height may be zero.
type Rect = {x: integer, y: integer, width: integer, height: integer}
-- tabs and actions are 0 when absent.
type Layout = {size: string, tabs: integer, work: Rect, actions: integer, footer: integer}
type Toast = {text: string, role: string?}

local function maximum(a: integer, b: integer): integer if a > b then return a end; return b end
local function minimum(a: integer, b: integer): integer if a < b then return a end; return b end

-- Strips control characters and truncates with an ellipsis.
function M.fit(value: string, room: integer): string
    if room <= 0 then return "" end
    local clean = value:gsub("[%z\1-\31\127]", " ")
    return tty.text.truncate(clean, room, ELLIPSIS)
end

function M.pad(value: string, room: integer, align: string?): string
    local fitted = M.fit(value, room)
    local gap = string.rep(" ", maximum(0, room - tty.text.width(fitted)))
    if align == "right" then return gap .. fitted end
    return fitted .. gap
end

-- Right-aligns a tag; the text gives way.
function M.tagged(width: integer, value: string, tag: string): string
    local room = maximum(0, width - 3)
    if tag == "" then return M.fit(value, room) end
    local tag_text = M.fit(tag, room // 2)
    local text_room = maximum(0, room - tty.text.width(tag_text) - 2)
    return M.pad(value, text_room) .. "  " .. tag_text
end

function M.new(width: integer, height: integer, preferences: appearance.Preferences): Painter
    local theme = preferences.theme
    local canvas = tty.canvas(maximum(1, width), maximum(1, height))
    canvas:clear(appearance.style(theme.text, theme.surface) .. " " .. RESET)
    local controls: Controls = {buttons = {}, overflow = {}, hints = {}, status = "", rows = {}}
    local bars: {[integer]: Bar} = {}
    return {width = width, height = height, theme = theme, canvas = canvas, hits = {}, controls = controls, bars = bars}
end

function M.rows(painter: Painter, background: string?): {string}
    for y, bar in pairs(painter.bars) do M.actions(painter, y, bar.buttons, bar.x) end
    painter.bars = {}
    local painted = painter.canvas:rows()
    local rows: {string} = {}
    for y = 1, painter.height do
        local row = painted[y] or ""
        local gap = maximum(0, painter.width - tty.text.width(row))
        rows[y] = row .. appearance.style(painter.theme.text, background or painter.theme.surface) .. string.rep(" ", gap) .. RESET
    end
    return rows
end

-- Returns the drawn width.
function M.put(painter: Painter, x: integer, y: integer, value: string, room: integer, fg: string?, bg: string?): integer
    if y < 1 or y > painter.height or x < 1 or x > painter.width then return 0 end
    local size = minimum(room, painter.width - x + 1)
    if size <= 0 then return 0 end
    local fitted = M.fit(value, size)
    local drawn = tty.text.width(fitted)
    if drawn == 0 then return 0 end
    local theme = painter.theme
    painter.canvas:put(x, y, appearance.style(fg or theme.text, bg or theme.surface) .. fitted .. RESET, drawn)
    return drawn
end

-- Clips decorative values without ellipsis.
function M.clip(painter: Painter, x: integer, y: integer, value: string, room: integer, fg: string?, bg: string?): integer
    if y < 1 or y > painter.height or x < 1 or x > painter.width then return 0 end
    local size = minimum(room, painter.width - x + 1)
    if size <= 0 then return 0 end
    local clipped = tty.text.truncate((value:gsub("[%z\1-\31\127]", " ")), size, "")
    local drawn = tty.text.width(clipped)
    if drawn == 0 then return 0 end
    local theme = painter.theme
    painter.canvas:put(x, y, appearance.style(fg or theme.text, bg or theme.surface) .. clipped .. RESET, drawn)
    return drawn
end

function M.fill(painter: Painter, y: integer, bg: string?)
    if y < 1 or y > painter.height or painter.width < 1 then return end
    local theme = painter.theme
    painter.canvas:put(1, y, appearance.style(theme.text, bg or theme.surface) .. string.rep(" ", painter.width) .. RESET, painter.width)
end

-- One blank cell at each edge.
function M.line(painter: Painter, y: integer, value: string, fg: string?, bg: string?)
    M.fill(painter, y, bg)
    M.put(painter, 2, y, value, painter.width - 2, fg, bg)
end

function M.rule(painter: Painter, y: integer)
    if y < 1 or y > painter.height then return end
    M.put(painter, 1, y, string.rep("─", painter.width), painter.width, painter.theme.border)
end

-- Clipped to the canvas; outside targets drop.
function M.add_hit(painter: Painter, kind: string, index: integer, key: string, x: integer, y: integer, width: integer, height: integer)
    if width <= 0 or height <= 0 or x < 1 or y < 1 or x > painter.width or y > painter.height then return end
    painter.hits[#painter.hits + 1] = {kind = kind, index = index, key = key, x = x, y = y,
        width = minimum(width, painter.width - x + 1), height = minimum(height, painter.height - y + 1)}
end

function M.hit(hits: {Hit}, x: integer, y: integer): Hit?
    for _, item in ipairs(hits) do
        if x >= item.x and x < item.x + item.width and y >= item.y and y < item.y + item.height then return item end
    end
    return nil
end

-- Uppercase title with a right summary that truncates or drops first.
function M.header(painter: Painter, title: string, summary: string?)
    M.line(painter, 1, title, painter.theme.text)
    if not summary or summary == "" then return end
    local used = 1 + tty.text.width(M.fit(title, painter.width - 2))
    local room = painter.width - 1 - (used + 2)
    if room < 4 then return end
    local shown = M.fit(summary, room)
    local size = tty.text.width(shown)
    M.put(painter, painter.width - size, 1, shown, size, painter.theme.muted)
end

-- Short labels when needed; returns the next column.
function M.tabs(painter: Painter, y: integer, tabs: {Tab}, selected: string): integer
    for _, tab in ipairs(tabs) do
        painter.controls.buttons[#painter.controls.buttons + 1] = {kind = tab.kind, label = tab.label, enabled = true, tab = true}
    end
    -- Inactive tabs that overflow are dropped.
    local full = 1
    for _, tab in ipairs(tabs) do full = full + tty.text.width(" " .. tab.label .. " ") + 1 end
    local compact = full > painter.width
    local function label_of(tab: Tab): string
        return " " .. ((compact and tab.kind ~= selected and tab.short) or tab.label) .. " "
    end
    local reserved = 0
    for _, tab in ipairs(tabs) do
        if tab.kind == selected then reserved = tty.text.width(label_of(tab)) + 1 end
    end
    local theme = painter.theme
    local x = 2
    for index, tab in ipairs(tabs) do
        local active = tab.kind == selected
        local label = label_of(tab)
        local size = tty.text.width(label)
        local room = painter.width - x + 1 - (active and 0 or reserved)
        if size <= room then
            M.put(painter, x, y, label, size, active and appearance.selection_text(theme) or theme.muted,
                active and appearance.selection_background(theme) or theme.surface)
            M.add_hit(painter, tab.kind, index, "", x, y, size, 1)
            x = x + size + 1
            if active then reserved = 0 end
        end
    end
    return x
end

local function draw_button(painter: Painter, x: integer, y: integer, button: Button): integer
    local label = " " .. (button.key and (button.key .. " ") or "") .. button.label .. " "
    local size = tty.text.width(label)
    if x < 1 or x + size - 1 > painter.width - 1 or y < 1 or y > painter.height then return x end
    local theme = painter.theme
    local fg, bg = theme.muted, theme.surface
    if button.enabled then
        if button.primary or button.active then fg, bg = appearance.selection_text(theme), appearance.selection_background(theme)
        else fg = theme.accent end
    end
    M.put(painter, x, y, label, size, fg, bg)
    if button.enabled then M.add_hit(painter, button.kind, 0, "", x, y, size, 1) end
    return x + size + 1
end

-- rows() paints with shared overflow.
function M.button(painter: Painter, x: integer, y: integer, button: Button): integer
    local bar = painter.bars[y]
    if not bar then bar = {x = x, buttons = {}}; painter.bars[y] = bar end
    bar.buttons[#bar.buttons + 1] = button
    return x + tty.text.width(" " .. (button.key and (button.key .. " ") or "") .. button.label .. " ") + 1
end

function M.controls(painter: Painter): Controls
    return painter.controls
end

function M.view(painter: Painter): View
    return {rows = M.rows(painter), hits = painter.hits, controls = painter.controls}
end

local function button_width(button: Button): integer
    return tty.text.width(" " .. (button.key and (button.key .. " ") or "") .. button.label .. " ") + 1
end

-- Primary actions stay; others move to More.
function M.actions(painter: Painter, y: integer, buttons: {Button}, x: integer?): integer
    local column = x or 2
    local total = 0
    local forced = false
    for _, button in ipairs(buttons) do
        total = total + button_width(button)
        if button.more then forced = true end
        painter.controls.buttons[#painter.controls.buttons + 1] = button
    end
    local room = painter.width - column
    if not forced and total - 1 <= room then
        for _, button in ipairs(buttons) do column = draw_button(painter, column, y, button) end
        return column
    end
    local more: Button = {kind = "frame_more", key = "F10", label = "More", enabled = true}
    local reserve = button_width(more)
    for _, button in ipairs(buttons) do
        if button.primary and not button.more and button_width(button) + reserve > room then
            more = {kind = "frame_more", label = "More", enabled = true}
            reserve = button_width(more)
            break
        end
    end
    local available = room - reserve
    local chosen: {[integer]: boolean} = {}
    for _, primary in ipairs({true, false}) do
        for index, button in ipairs(buttons) do
            if not button.more and (button.primary == true) == primary and button_width(button) <= available then
                chosen[index] = true
                available = available - button_width(button)
            end
        end
    end
    for index, button in ipairs(buttons) do
        if chosen[index] then column = draw_button(painter, column, y, button)
        else painter.controls.overflow[#painter.controls.overflow + 1] = button end
    end
    if reserve > 0 then return draw_button(painter, column, y, more) end
    return column
end

-- Canonical "↑↓ select · Enter open".
function M.hints(hints: {Hint}): string
    local parts: {string} = {}
    for _, hint in ipairs(hints) do parts[#parts + 1] = hint.key .. " " .. hint.verb end
    return table.concat(parts, " · ")
end

function M.footer(painter: Painter, status: string, hints: string, more: string?, buttons: {Button}?)
    local y = painter.height
    painter.controls.status = status
    if y < 1 then return end
    local actions = buttons or {}
    if #painter.controls.rows > 0 then hints = hints ~= "" and ("Shift+F10 actions · " .. hints) or "Shift+F10 actions" end
    local listed = hints
    if more and more ~= "" then listed = hints .. " · " .. more end
    for part in listed:gmatch("[^·]+") do
        local key, verb = part:match("^%s*(%S+)%s+(.+)%s*$")
        if key and verb then painter.controls.hints[#painter.controls.hints + 1] = {key = key, verb = verb:gsub("%s+$", "")} end
    end
    M.fill(painter, y)
    local column = M.actions(painter, y, actions)
    local room = maximum(0, painter.width - column - 1)
    local shown: {string} = {}
    local used = 0
    for part in hints:gmatch("[^·]+") do
        local item = part:match("^%s*(.-)%s*$") or ""
        local key = item:match("^(%S+)")
        local duplicate = key == "?"
        for _, button in ipairs(actions) do
            if button.key and key and button.key:lower() == key:lower() then
                for _, hit in ipairs(painter.hits) do
                    if hit.kind == button.kind and hit.y == y then duplicate = true end
                end
            end
        end
        local size = tty.text.width(item)
        if not duplicate and size + used + (used > 0 and 3 or 0) + 9 <= room then
            shown[#shown + 1] = item
            used = used + size + (used > 0 and 3 or 0)
        end
    end
    if room >= 6 then shown[#shown + 1] = "? help" end
    local value = table.concat(shown, " · ")
    local size = tty.text.width(value)
    local x = painter.width - size
    if size > 0 then
        M.put(painter, x, y, value, size, painter.theme.muted)
        M.add_hit(painter, "frame_help", 0, "", painter.width - 6, y, 6, 1)
    end
    if status ~= "" then M.line(painter, y - 1, status, painter.theme.muted) end
end

-- Keeps selected (0 for none) visible.
function M.window(count: integer, capacity: integer, selected: integer, offset: integer): Window
    local slots = maximum(0, capacity)
    local last = maximum(0, count - slots)
    local value = maximum(0, minimum(last, offset))
    if selected > 0 and slots > 0 then
        if selected <= value then value = selected - 1 end
        if selected > value + slots then value = selected - slots end
    end
    return {offset = maximum(0, minimum(last, value)), capacity = slots}
end

-- A whole-row target with a › marker; unfocused selection keeps it in accent.
-- One row within area's columns.
function M.band(painter: Painter, area: Rect, y: integer, value: string, fg: string?, bg: string?)
    if y < 1 or y > painter.height or area.width <= 0 then return end
    local theme = painter.theme
    local x = maximum(1, area.x - 1)
    local room = minimum(area.x + area.width - x, painter.width - x + 1)
    if room > 0 then painter.canvas:put(x, y, appearance.style(theme.text, bg or theme.surface) .. string.rep(" ", room) .. RESET, room) end
    M.put(painter, area.x, y, value, area.width, fg, bg)
end

local function empty_area(area: Rect?): boolean
    return area ~= nil and (area.width <= 0 or area.height <= 0)
end

local function draw_row(painter: Painter, area: Rect?, y: integer, value: string, selected: boolean, kind: string, index: integer, key: string,
    fg: string?, focused: boolean?, span: integer?)
    if empty_area(area) then return end
    local theme = painter.theme
    local has_focus = focused == nil or focused
    local text_fg = fg or theme.text
    local bg = theme.surface
    if selected and has_focus then text_fg, bg = appearance.selection_text(theme), appearance.selection_background(theme)
    elseif selected then text_fg = theme.accent end
    if area then
        local x = maximum(1, area.x - 1)
        M.band(painter, area, y, value, text_fg, bg)
        if selected and x < area.x then M.put(painter, x, y, MARKER, 1, text_fg, bg) end
        M.add_hit(painter, kind, index, key, x, y, area.x + area.width - x, span or 1)
        return
    end
    M.line(painter, y, value, text_fg, bg)
    if selected then M.put(painter, 1, y, MARKER, 1, text_fg, bg) end
    M.add_hit(painter, kind, index, key, 1, y, painter.width, span or 1)
end

function M.row(painter: Painter, y: integer, value: string, selected: boolean, kind: string, index: integer, key: string, fg: string?, focused: boolean?, span: integer?, area: Rect?)
    draw_row(painter, area, y, value, selected, kind, index, key, fg, focused, span)
end

function M.list_card(painter: Painter, y: integer, height: integer, value: ListCard, selected: boolean, kind: string, index: integer, key: string)
    local theme = painter.theme
    local fg = selected and appearance.selection_text(theme) or theme.text
    local bg = selected and appearance.selection_background(theme) or theme.surface
    local muted = selected and fg or theme.muted
    for line = 0, height - 1 do M.line(painter, y + line, "", fg, bg) end
    if selected then M.put(painter, 1, y, MARKER, 1, fg, bg) end
    M.put(painter, 2, y, value.glyph, 1, fg, bg)
    local room = maximum(0, painter.width - 5)
    local requester = M.fit(value.requester, room // 3)
    local tag_width = tty.text.width(requester)
    local title_room = maximum(0, room - tag_width - 2)
    local title = M.fit(value.title, title_room)
    if title ~= "" then painter.canvas:put(4, y, appearance.style(fg, bg) .. "\27[1m" .. title .. RESET, tty.text.width(title)) end
    M.put(painter, painter.width - tag_width, y, requester, tag_width, muted, bg)
    if height >= 3 then
        M.put(painter, 2, y + 1, "│", 1, muted, bg)
        M.put(painter, 4, y + 1, value.summary, room, fg, bg)
    end
    if height >= 2 then
        M.put(painter, 2, y + height - 1, "└", 1, muted, bg)
        M.put(painter, 4, y + height - 1, value.meta, room, muted, bg)
    end
    M.add_hit(painter, kind, index, key, 1, y, painter.width, height)
end

-- Sizes: narrow below 80x24, compact, standard from 120x36, wide from 160x48,
-- both dimensions required.
function M.size(width: integer, height: integer): string
    if width >= 160 and height >= 48 then return "wide" end
    if width >= 120 and height >= 36 then return "standard" end
    if width >= 80 and height >= 24 then return "compact" end
    return "narrow"
end

-- Header row 1, tabs row 2 and actions when 6+ rows, a blank row, work, footer.
function M.layout(painter: Painter, tabs: boolean, actions: boolean): Layout
    local height = painter.height
    local roomy = height >= 6
    local tab_row = (tabs and roomy) and 2 or 0
    local action_row = (actions and roomy) and height or 0
    local footer_row = height >= 2 and height or 0
    local first = roomy and (tab_row > 0 and 4 or 3) or 2
    local last = footer_row > 0 and footer_row - 1 or height
    return {size = M.size(painter.width, height), tabs = tab_row, actions = action_row, footer = footer_row,
        work = {x = 2, y = first, width = maximum(0, painter.width - 2), height = maximum(0, last - first + 1)}}
end

local function spans(total: integer, sizes: {integer}, gap: integer): {integer}
    local fixed, flexible = 0, 0
    for _, size in ipairs(sizes) do
        if size > 0 then fixed = fixed + size else flexible = flexible + 1 end
    end
    local rest = maximum(0, total - fixed - gap * maximum(0, #sizes - 1))
    local result: {integer} = {}
    local given = 0
    for index, size in ipairs(sizes) do
        if size > 0 then result[index] = size
        else
            local share = rest // maximum(1, flexible)
            if given < rest % maximum(1, flexible) then share = share + 1 end
            given = given + 1
            result[index] = share
        end
    end
    return result
end

-- Columns left to right; 0 is flexible; gap default 2.
function M.split(rect: Rect, sizes: {integer}, gap: integer?): {Rect}
    local space = gap or 2
    local result: {Rect} = {}
    local x = rect.x
    for index, size in ipairs(spans(rect.width, sizes, space)) do
        local width = maximum(0, minimum(size, rect.x + rect.width - x))
        result[index] = {x = x, y = rect.y, width = width, height = rect.height}
        x = x + size + space
    end
    return result
end

-- Like split in rows; gap default 1.
function M.stack(rect: Rect, sizes: {integer}, gap: integer?): {Rect}
    local space = gap or 1
    local result: {Rect} = {}
    local y = rect.y
    for index, size in ipairs(spans(rect.height, sizes, space)) do
        local height = maximum(0, minimum(size, rect.y + rect.height - y))
        result[index] = {x = rect.x, y = y, width = rect.width, height = height}
        y = y + size + space
    end
    return result
end

-- Equal cells, two columns apart and one row apart.
function M.grid(rect: Rect, columns: integer, rows: integer): {Rect}
    local widths: {integer} = {}
    for index = 1, maximum(1, columns) do widths[index] = 0 end
    local heights: {integer} = {}
    for index = 1, maximum(1, rows) do heights[index] = 0 end
    local result: {Rect} = {}
    for _, line in ipairs(M.stack(rect, heights, 1)) do
        for _, cell in ipairs(M.split(line, widths, 2)) do result[#result + 1] = cell end
    end
    return result
end

-- Uppercase accent title with a right summary that truncates first.
function M.section(painter: Painter, y: integer, title: string, summary: string?, area: Rect?)
    local x = area and area.x or 2
    local room = area and area.width or painter.width - 2
    if room <= 0 or y < 1 or y > painter.height then return end
    painter.canvas:put(x, y, appearance.style(painter.theme.text, painter.theme.surface) .. string.rep(" ", minimum(room, painter.width - x + 1)) .. RESET,
        minimum(room, painter.width - x + 1))
    local drawn = M.put(painter, x, y, string.upper(title), room, painter.theme.accent)
    if not summary or summary == "" then return end
    local free = room - drawn - 2
    if free < 4 then return end
    local shown = M.fit(summary, free)
    local size = tty.text.width(shown)
    M.put(painter, x + room - size, y, shown, size, painter.theme.muted)
end

-- Borderless panel; returns the content rect.
function M.panel(painter: Painter, rect: Rect, title: string, summary: string?): Rect
    if rect.width <= 0 or rect.height <= 0 then return {x = rect.x, y = rect.y, width = 0, height = 0} end
    M.section(painter, rect.y, title, summary, rect)
    return {x = rect.x, y = rect.y + 1, width = rect.width, height = rect.height - 1}
end

-- A heading, a label-value field, a text line or a gap.
type Line = {heading: string?, summary: string?, label: string?, value: string?, role: string?, label_role: string?}

local function pieces(value: string, room: integer): {string}
    local parts: {string} = {}
    local remaining = value:gsub("[%z\1-\31\127]", " ")
    while room > 0 and tty.text.width(remaining) > room do
        local part = tty.text.truncate(remaining, room, "")
        if part == "" then break end
        parts[#parts + 1] = part
        remaining = remaining:sub(#part + 1)
    end
    parts[#parts + 1] = remaining
    return parts
end

local INDENT = 2

-- Wraps values under their column, or under the label when narrow.
function M.flow(lines: {Line}, width: integer, label_width: integer): {Line}
    local laid: {Line} = {}
    local room = maximum(1, width - INDENT)
    for _, line in ipairs(lines) do
        if line.label then
            local column = room - label_width - 2
            if column < 8 then
                laid[#laid + 1] = {label = line.label, value = "", role = line.role, label_role = line.label_role}
                for _, part in ipairs(pieces(line.value or "", maximum(1, room - 2))) do
                    laid[#laid + 1] = {value = "  " .. part, role = line.role}
                end
            else
                for index, part in ipairs(pieces(line.value or "", column)) do
                    laid[#laid + 1] = {label = index == 1 and line.label or "", value = part, role = line.role, label_role = line.label_role}
                end
            end
        elseif line.value and not line.heading then
            for _, part in ipairs(pieces(line.value, room)) do laid[#laid + 1] = {value = part, role = line.role} end
        else
            laid[#laid + 1] = line
        end
    end
    return laid
end

-- Sections with indented fields, text and gaps from offset.
function M.document(painter: Painter, first: integer, last: integer, lines: {Line}, offset: integer, label_width: integer, area: Rect?): Window
    if last < first then return {offset = 0, capacity = 0} end
    local window = M.window(#lines, last - first + 1, 0, offset)
    local x = (area and area.x or 2) + INDENT
    local room = (area and area.width or painter.width - 2) - INDENT
    local theme = painter.theme
    for slot = 1, window.capacity do
        local line = lines[window.offset + slot]
        if not line then break end
        local y = first + slot - 1
        local fg = line.role and appearance.role(theme, line.role) or theme.text
        if line.heading then M.section(painter, y, line.heading, line.summary, area)
        elseif line.label then
            local size = minimum(label_width, room)
            M.put(painter, x, y, M.pad(line.label, size), size, line.label_role and appearance.role(theme, line.label_role) or theme.muted)
            M.put(painter, x + size + 2, y, line.value or "", room - size - 2, fg)
        elseif line.value then M.put(painter, x, y, line.value, room, fg) end
    end
    return window
end

-- A panel that is one hit of kind at index; returns the content rect.
function M.card(painter: Painter, rect: Rect, kind: string, index: integer, title: string, selected: boolean): Rect
    if rect.width <= 0 or rect.height <= 0 then return {x = rect.x, y = rect.y, width = 0, height = 0} end
    local inner = M.panel(painter, rect, title, selected and "selected" or nil)
    M.add_hit(painter, kind, index, title, rect.x, rect.y, rect.width, rect.height)
    if selected then M.put(painter, rect.x - 1, rect.y, "›", 1, painter.theme.accent) end
    return inner
end

-- Two columns on compact, more on larger canvases; narrow shows the selected card.
function M.cards(painter: Painter, rect: Rect, count: integer, selected: integer, draw: (Rect, integer) -> ())
    if rect.width <= 0 or rect.height <= 0 or count < 1 then return end
    local size = M.size(painter.width, painter.height)
    if size == "narrow" then
        draw(rect, maximum(1, minimum(count, selected)))
        return
    end
    local columns = size == "compact" and 2 or (count >= 4 and 2 or count)
    local cells = M.grid(rect, columns, (count + columns - 1) // columns)
    for index = 1, minimum(count, #cells) do draw(cells[index], index) end
end

-- List of 60 columns and detail from 100x24; else the list fills rect.
function M.master_detail(painter: Painter, rect: Rect): (Rect, Rect?)
    if painter.width >= 100 and painter.height >= 24 then
        local panes = M.split(rect, {60, 0}, 2)
        return panes[1], panes[2]
    end
    return rect, nil
end

-- Label and value; an error trails in error role.
function M.field(painter: Painter, y: integer, label: string, value: string, label_width: integer, selected: boolean, index: integer, error_text: string?)
    local text = M.pad(label, label_width) .. "  " .. value
    M.row(painter, y, text, selected, "field", index, "")
    if not selected then M.put(painter, 2, y, M.pad(label, label_width), label_width, painter.theme.muted) end
    if error_text and error_text ~= "" then
        local x = 2 + tty.text.width(M.fit(text, painter.width - 2)) + 1
        M.put(painter, x, y, "· " .. error_text, painter.width - x, painter.theme.error,
            selected and painter.theme.accent or painter.theme.surface)
    end
end

-- Numbered steps with ✓; narrow rows show "Step 2/3 Review".
function M.steps(painter: Painter, y: integer, labels: {string}, current: integer)
    M.fill(painter, y)
    local parts: {string} = {}
    for index, label in ipairs(labels) do
        parts[index] = (index < current and "✓ " or (tostring(index) .. " ")) .. label
    end
    local full = 0
    for index, part in ipairs(parts) do full = full + tty.text.width(part) + (index > 1 and 3 or 0) + 2 end
    local theme = painter.theme
    if full > painter.width - 2 then
        local label = labels[current] or ""
        M.put(painter, 2, y, " Step " .. tostring(current) .. "/" .. tostring(#labels) .. " " .. label .. " ",
            painter.width - 2, appearance.selection_text(theme), appearance.selection_background(theme))
        return
    end
    local x = 2
    for index, part in ipairs(parts) do
        if index > 1 then x = x + M.put(painter, x, y, " › ", 3, theme.muted) end
        local label = " " .. part .. " "
        if index == current then x = x + M.put(painter, x, y, label, painter.width - x, appearance.selection_text(theme), appearance.selection_background(theme))
        else x = x + M.put(painter, x, y, label, painter.width - x, index < current and theme.text or theme.muted) end
    end
end

-- What is wrong and the next action, within area.
function M.empty(painter: Painter, y: integer, title: string, action: string?, area: Rect?)
    local has_action = action ~= nil and action ~= ""
    if area then
        if area.width <= 0 or area.height <= 0 then return end
        M.put(painter, area.x, y, title, area.width, painter.theme.text)
        if has_action and y + 1 < area.y + area.height then
            M.put(painter, area.x, y + 1, action or "", area.width, painter.theme.muted)
        end
        return
    end
    M.line(painter, y, title, painter.theme.text)
    if has_action then M.line(painter, y + 1, action or "", painter.theme.muted) end
end

-- Returns the drawn width.
function M.badge(painter: Painter, x: integer, y: integer, text: string, role: string?): integer
    local label = " " .. text .. " "
    local size = tty.text.width(label)
    local bg = appearance.selection_background(painter.theme, appearance.role(painter.theme, role or "accent"))
    return M.put(painter, x, y, label, size, appearance.selection_text(painter.theme), bg)
end

-- A centered row; the caller owns timing.
function M.toast(painter: Painter, y: integer, toast: Toast)
    if y < 1 or y > painter.height then return end
    local bg = appearance.selection_background(painter.theme, appearance.role(painter.theme, toast.role or "accent"))
    M.fill(painter, y, bg)
    local text = M.fit(toast.text, maximum(0, painter.width - 4))
    local size = tty.text.width(text)
    M.put(painter, maximum(1, (painter.width - size) // 2 + 1), y, text, size, appearance.selection_text(painter.theme), bg)
end

-- A bordered centered modal; returns the inner rect, zero when too small.
function M.modal(painter: Painter, width: integer, height: integer, title: string): Rect
    local w = maximum(0, minimum(width, painter.width))
    local h = maximum(0, minimum(height, painter.height))
    if w < 4 or h < 3 then return {x = 0, y = 0, width = 0, height = 0} end
    local x = maximum(1, (painter.width - w) // 2 + 1)
    local y = maximum(1, (painter.height - h) // 2 + 1)
    local theme = painter.theme
    for row = 0, h - 1 do
        painter.canvas:put(x, y + row, appearance.style(theme.text, theme.surface) .. string.rep(" ", w) .. RESET, w)
    end
    M.put(painter, x, y, "┌" .. string.rep("─", w - 2) .. "┐", w, theme.border)
    for row = 1, h - 2 do
        M.put(painter, x, y + row, "│", 1, theme.border)
        M.put(painter, x + w - 1, y + row, "│", 1, theme.border)
    end
    M.put(painter, x, y + h - 1, "└" .. string.rep("─", w - 2) .. "┘", w, theme.border)
    if title ~= "" then M.put(painter, x + 2, y, " " .. title .. " ", maximum(0, w - 4), theme.text) end
    return {x = x + 2, y = y + 1, width = maximum(0, w - 4), height = maximum(0, h - 2)}
end

-- Right click or Shift+F10 opens them; a right click also selects the row. A
-- chosen action reaches the app as a press on its kind.
function M.row_actions(painter: Painter, row: RowActions)
    painter.controls.rows[#painter.controls.rows + 1] = row
end

return M

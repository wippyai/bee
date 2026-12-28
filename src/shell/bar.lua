-- Compact application/status bar. Drawing and input share the returned hits.
local tty = require("tty")
local model = require("model")
local appearance = require("appearance")
type Alert = {id: string, count: integer, title: string, approval_id: string, failed: boolean?, installed: boolean?}
type TabHit = {id: string, x: integer, width: integer, action: string?, y: integer?, height: integer?}
type Frame = {text: string, hits: {TabHit}}
local M = {}
local RESET = "\27[0m"
local MARKERS: {[string]: string} = {fullscreen = "▣ ", minimized = "− ", collapsed = "▸ "}

local function clean(value: string): string
    if value:find("\27", 1, true) then value = tty.text.plain(value) end
    return (string.gsub(value, "%c", " "))
end

local function overflow(left: boolean, hidden: integer, compact: boolean, max_w: integer): (string, integer)
    if hidden <= 0 or max_w < 1 then return "", 0 end
    local count = tostring(hidden)
    if not compact and 2 + #count <= max_w then
        return left and ("‹" .. count .. " ") or (" " .. count .. "›"), 2 + #count
    end
    return left and "‹" or "›", 1
end

local function format_tab(win: model.Window, limit: integer, icons: boolean): (string, integer)
    local marker = MARKERS[win.mode] or ""
    local raw = (icons and win.icon ~= nil and win.icon ~= "") and win.icon or model.display_title(win)
    local label = clean(raw)
    if icons then
        label = tty.text.truncate(label, 2, "")
        if tty.text.width(label) == 0 then label = "•" end
    end
    local shown: string
    if icons and limit < 4 then
        shown = tty.text.truncate(label, limit, "")
    elseif limit < 3 then
        shown = tty.text.truncate(marker .. label, limit, limit >= 2 and "…" or "")
    else
        local prefix = (marker ~= "" and limit >= 5) and marker or ""
        local cap = math.floor(math.min(22, limit - 2 - (prefix == "" and 0 or 2)))
        shown = " " .. prefix .. tty.text.truncate(label, cap, "…") .. " "
    end
    return shown, tty.text.width(shown)
end

local function fit_right(status: string, label: string, width: integer): (string, integer)
    if width < 24 then return "", 0 end
    local cap = width >= 100 and 32 or (width >= 80 and 30 or width // 2)
    local show_status = status ~= "" and width >= 36
    local inner = tty.text.truncate(show_status and status or label, cap - (show_status and 2 or 4), "…")
    if show_status and inner == "" then return "", 0 end
    local text = " " .. inner .. (show_status and " " or " ▾ ")
    return text, tty.text.width(text)
end

-- draw paints the bar: the BEE menu, a tab per window, the full-pane window
-- controls and, at the right, the status or the desktop label, which opens
-- the workspace menu.
function M.draw(scene: model.Scene, order: {string}, status: string, label: string,
    preferences: appearance.Preferences, opened: boolean, alert: Alert?, highlight: boolean?, failed: boolean?): Frame
    local width = scene.width
    if width < 1 then return {text = "", hits = {}} end
    status, label = clean(status), clean(label)
    local theme = preferences.theme
    local normal = appearance.style(theme.text, theme.surface)
    local muted = appearance.style(theme.muted, theme.surface)
    local bee_style = (opened and appearance.style(appearance.selection_text(theme), appearance.selection_background(theme))
        or appearance.style(theme.accent, theme.surface)) .. "\27[1m"
    local overflow_style = appearance.style(theme.border, theme.surface) .. "\27[1;4m"

    local by_id: {[string]: model.Window} = {}
    local restore_id, restore_focused = "", false
    for _, win in ipairs(scene.windows) do
        if by_id[win.id] == nil then by_id[win.id] = win end
        if win.mode == "fullscreen" and not restore_focused then
            restore_id, restore_focused = win.id, win.id == scene.focus
        end
    end

    local bee_text = tty.text.truncate(opened and " BEE ▴ " or " BEE ▾ ", width, "")
    local origin = tty.text.width(bee_text)
    local restore_w = (restore_id ~= "" and width >= 36) and 9 or 0
    local right, right_w = fit_right(status, label, width)
    local badge = ""
    if alert and alert.failed then badge = " ! Install failed "
    elseif alert and alert.installed then badge = " ✓ Installed "
    elseif alert and alert.count > 0 then badge = " ! " .. tostring(alert.count) .. " Needs you " end
    local badge_w = badge ~= "" and tty.text.width(badge) or 0
    if origin + badge_w > width then badge, badge_w = "", 0 end
    -- A service failure the person has not looked at: one notice, however
    -- often services fail.
    local notice = failed and " ! Failure " or ""
    local notice_w = notice ~= "" and tty.text.width(notice) or 0
    if origin + badge_w + notice_w > width then notice, notice_w = "", 0 end
    if origin + badge_w + notice_w + restore_w > width then restore_w = 0 end
    if origin + badge_w + notice_w + restore_w + right_w > width then right, right_w = "", 0 end
    local room = width - origin - badge_w - notice_w - restore_w - right_w

    local parts: {string}, hits: {TabHit}, used = {}, {}, 0
    local function emit(style: string, text: string) parts[#parts + 1] = style .. text .. RESET end
    local function place(style: string, text: string, w: integer, id: string)
        emit(style, text)
        hits[#hits + 1] = {id = id, x = origin + used + 1, width = w}
        used = used + w
    end
    local function tab_style(win: model.Window): string
        if win.id == scene.focus then
            local accent, fg = appearance.instance_accent(theme, win.accent)
            return opened and (appearance.style(accent, theme.surface) .. "\27[4m")
                or (appearance.style(fg, appearance.selection_background(theme, accent)) .. "\27[1m")
        end
        if win.mode == "minimized" then return muted end
        if win.accent and win.accent ~= "" then
            local accent = appearance.instance_accent(theme, win.accent)
            return appearance.style(accent, theme.surface)
        end
        return normal
    end
    emit(bee_style, bee_text)

    if room > 0 then
        local wins: {model.Window}, focused = {}, 1
        for _, id in ipairs(order) do
            local win = by_id[id]
            if win then
                wins[#wins + 1] = win
                if id == scene.focus then focused = #wins end
            end
        end
        local total = #wins
        if total > 0 then
            local icons, compact = preferences.taskbar == "icons", room < 12
            local lead = compact and 0 or 1
            local texts: {[integer]: string}, widths: {[integer]: integer} = {}, {}
            local _, right_reserve = overflow(false, total - focused, compact, room - 1)
            local left_cap = room >= 3 and (room - right_reserve - 1) or 0
            local first = focused
            local ft, fw = format_tab(wins[focused], room, icons)
            texts[focused], widths[focused] = ft, fw
            local span = fw
            while first > 1 do
                local prev = first - 1
                local t, w = format_tab(wins[prev], room, icons)
                local _, lw = overflow(true, prev - 1, compact, left_cap)
                local lr = prev == 1 and lead or lw
                if w == 0 or lr + span + w + right_reserve > room then break end
                first, span, texts[prev], widths[prev] = prev, span + w, t, w
            end
            if first > 1 then
                local lt, lw = overflow(true, first - 1, compact, left_cap)
                if lw > 0 then place(overflow_style, lt, lw, wins[first - 1].id) end
            elseif lead > 0 then
                emit(normal, " ")
                used = lead
            end
            local last = first - 1
            for index = first, total do
                local _, rw = overflow(false, total - index, compact, index == first and (room - used - 1) or room)
                local available = room - used - rw
                if available < 1 then break end
                local shown, shown_w = texts[index], widths[index]
                if not shown or not shown_w then shown, shown_w = format_tab(wins[index], room, icons) end
                if index > first and shown_w > available then break end
                if shown_w > available then shown, shown_w = format_tab(wins[index], available, icons) end
                if shown_w == 0 then break end
                place(tab_style(wins[index]), shown, shown_w, wins[index].id)
                last = index
            end
            if last < total then
                local rt, rw = overflow(false, total - last, compact, room - used)
                if rw > 0 then place(overflow_style, rt, rw, wins[last + 1].id) end
            end
        end
        if #hits == 0 and used == 0 then
            local message = #scene.windows == 0 and room >= 33 and " No applications open · F1 Start" or " F1 Start"
            local empty = tty.text.truncate(message, room, room >= 8 and "…" or "")
            emit(muted, empty)
            used = tty.text.width(empty)
        end
        if room > used then emit(normal, string.rep(" ", room - used)) end
    end

    if restore_w > 0 then
        for index, action in ipairs({"minimize", "fullscreen", "close"}) do
            hits[#hits + 1] = {id = restore_id, x = origin + 1 + room + (index - 1) * 3, width = 3, action = action}
        end
        emit(appearance.style(theme.accent, theme.surface), " −  ◇  × ")
    end
    if notice_w > 0 then
        hits[#hits + 1] = {id = "", x = width - right_w - badge_w - notice_w + 1, width = notice_w, action = "failures"}
        emit(appearance.style(theme.error, theme.surface) .. "\27[1;7m", notice)
    end
    if badge_w > 0 and alert then
        local role = alert.failed and theme.error or (alert.installed and theme.ok or theme.warn)
        hits[#hits + 1] = {id = alert.id, x = width - right_w - badge_w + 1, width = badge_w, action = "attention", y = 1, height = 1}
        emit(appearance.style(role, theme.surface) .. (highlight == false and "\27[1m" or "\27[1;7m"), badge)
    end
    if right_w > 0 then
        hits[#hits + 1] = {id = "", x = width - right_w + 1, width = right_w, action = "workspaces"}
        emit(muted, right)
    end
    return {text = table.concat(parts), hits = hits}
end
return M

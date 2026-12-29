-- MIT. Agent choices from the sessions catalog; unavailable ones on request.
local appearance = require("appearance")
local frame = require("frame")
local text = require("text")
local agents = require("agents")
local directory_view = require("directory_view")
local M = {}
type Frame = {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?, capacity: integer}
-- The footer names keys the buttons above omit; help lists all.
local HINTS = frame.hints({{key = "/", verb = "search"}})
local MORE = frame.hints({{key = "Enter", verb = "start agent"}, {key = "Esc", verb = "sessions"}, {key = "↑↓", verb = "select"}, {key = "E", verb = "customize copy or edit"}, {key = "N", verb = "new profile"},
    {key = "S", verb = "setup"}, {key = "U", verb = "unavailable"}, {key = "R", verb = "refresh"}, {key = "Ctrl+S", verb = "sort"}})
local function tag(item: agents.Entry): string
    if item.needs_setup then return "needs setup" end
    if not item.ready then return text.bound(item.status, 40) end
    if item.kind == "profile" then return item.driver and (item.driver .. " profile") or "saved profile" end
    return ""
end
function M.draw(width: integer, height: integer, preferences: appearance.Preferences,
    read: agents.Listing?, selected: integer, status: string, busy: boolean?, show_unavailable: boolean?, query: string?, sort: string?, searching: boolean?): Frame
    local painter = frame.new(width, height, preferences)
    -- nil until the profiles are read.
    local unread: agents.Listing = {items = {}, unavailable = 0, notes = {}}
    local listing: agents.Listing = read or unread
    local theme, count, search = painter.theme, #listing.items, query or ""
    local item = listing.items[selected]
    local needs = item ~= nil and (not item.ready or item.needs_setup == true)
    frame.header(painter, "PROFILES", count > 0 and (tostring(count) .. (count == 1 and " profile" or " profiles")) or nil)
    local first = (searching or search ~= "") and 3 or 2
    if first == 3 and height >= 5 then frame.line(painter, 2, "Search: " .. search, searching and theme.text or theme.muted) end
    local message = count == 0 and "" or status
    if message == "" and item and needs then message = item.reason end
    if message == "" and not show_unavailable and listing.unavailable > 0 then message = tostring(listing.unavailable) .. " unavailable · U to show" end
    local notice = directory_view.notice_lines(width, height, message)
    local window = frame.window(count, width <= 2 and 0 or math.floor(math.max(0, height - 1 - first - math.max(1, #notice))), selected, 0)
    for index = window.offset + 1, math.min(count, window.offset + window.capacity) do
        local row = listing.items[index]
        frame.row(painter, first + index - window.offset - 1, frame.tagged(width, text.bound(row.title, 512), tag(row)), index == selected, "choice", index, "", not row.ready and theme.muted or nil)
    end
    if count == 0 and height >= 5 then
        if status ~= "" then
            for index, line in ipairs(directory_view.notice_lines(width, height, status)) do frame.line(painter, first + index - 1, line, theme.text) end
        elseif not read then
            frame.empty(painter, first, "Loading profiles…", "Esc sessions")
        else
            local title, action = "No profiles are ready on this node", "Install a harness and log in, then R refresh, or U to see unavailable profiles"
            if search ~= "" then title, action = "No profiles match " .. text.bound(query, 64), "/ edits the search; clear it to see every profile" end
            frame.empty(painter, first, title, height >= 7 and action or nil)
        end
    end
    if height >= 6 then
        for index, line in ipairs(notice) do frame.line(painter, height - 2 - #notice + index, line, theme.muted) end
    end
    if height >= 2 then
        local chosen = not busy and item ~= nil and window.capacity > 0
        frame.footer(painter, "", HINTS, MORE, height < 3 and {} or {
            {kind = needs and "setup" or "open", key = "Enter", label = needs and "Setup" or "Start agent", enabled = chosen, primary = true},
            {kind = "edit", key = "E", label = item and item.kind == "profile" and "Edit" or "Customize", enabled = chosen},
            {kind = "new", key = "N", label = "New profile", enabled = chosen and item ~= nil and (item.ready or item.status == "unconfigured")},
            {kind = "close", key = "Esc", label = "Sessions", enabled = true},
        })
    end
    return {rows = frame.rows(painter), hits = painter.hits, controls = painter.controls, capacity = window.capacity}
end
return M

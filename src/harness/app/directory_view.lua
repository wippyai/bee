-- MIT. Sessions as a short list: each session's title and state, then its
-- last reply. Opening one shows its live terminal.
local frame = require("frame")
local appearance = require("appearance")
local text = require("text")
local wrap = require("wrap")
local protocol = require("protocol")
local agents = require("agents")
local profiles = require("profiles")
local M = {}
type Frame = {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?, capacity: integer}
-- The footer names only keys the buttons above it do not show; help lists
-- them all.
local HINTS = frame.hints({{key = "Esc", verb = "back"}})
local LIST_HINTS = frame.hints({{key = "E", verb = "rename"}, {key = "X", verb = "close"}, {key = "D", verb = "delete"}, {key = "Esc", verb = "back"}})
local MORE = frame.hints({{key = "Enter", verb = "open"}, {key = "Ctrl+D", verb = "details"}, {key = "N", verb = "start agent"}, {key = "X", verb = "close"}, {key = "D", verb = "delete"}, {key = "E", verb = "rename"}, {key = "↑↓", verb = "select"},
    {key = "W", verb = "this workspace or all"}, {key = "C", verb = "closed sessions"}, {key = "R", verb = "refresh"}, {key = "A", verb = "agent allowances"}})

-- actions are what a session row offers on a right click or Shift+F10, in
-- the session list and in an open session's sidebar.
function M.actions(item: protocol.SessionSnapshot): {frame.Button}
    local controlled = agents.controls(item.node, item.peer_scope)
    return {
        {kind = "open", key = "Enter", label = "Open", enabled = true},
        {kind = "details_listed", key = "Ctrl+D", label = "Details", enabled = true},
        {kind = "rename_listed", key = "E", label = "Rename…", enabled = controlled},
        {kind = "close_listed", key = "X", label = "Close", enabled = controlled and item.lifecycle ~= "closed" and item.lifecycle ~= "closing"},
        {kind = "remove_listed", key = "D", label = "Delete…", enabled = controlled},
    }
end

-- state names what the session is doing in words a person reads at a glance.
local function state(item: protocol.SessionSnapshot, wait: agents.Wait?): string
    local base: string
    if item.lifecycle == "closed" then base = "closed"
    elseif item.lifecycle == "closing" then base = "closing"
    elseif wait == "person" then base = assert(agents.wait_label(wait, item.activity))
    elseif item.lifecycle == "suspended" then base = "stopped · resumes on its next message"
    elseif item.activity == "blocked" and item.last_result and item.last_result.outcome == "failed" then base = "stopped · waits for your prompt"
    elseif wait then base = assert(agents.wait_label(wait, item.activity))
    elseif item.activity == "working" or item.activity == "stalled" or item.activity == "blocked" then base = item.activity
    else base = "idle" end
    if item.lifecycle ~= "closed" and item.queue_count and item.queue_count > 0 then
        return base .. " · " .. tostring(item.queue_count) .. " queued"
    end
    return base
end

local function detail_line(item: protocol.SessionSnapshot, workspace: agents.Workspace?): string
    local parts: {string} = {}
    local profile, last = item.effective_profile, item.last_result
    if profile and profile.placement and profile.placement.kind == "docker" then parts[#parts + 1] = "Docker" end
    if profile and profile.worktree == "dedicated" then parts[#parts + 1] = "worktree" end
    if profile and profile.account then parts[#parts + 1] = "acct:" .. profile.account end
    if workspace and workspace.label ~= "" then parts[#parts + 1] = workspace.label end
    if last and last.summary ~= "" then parts[#parts + 1] = (last.outcome == "failed" and "✗ " or "") .. last.summary
    elseif profile and profile.role then parts[#parts + 1] = profile.role
    elseif #parts == 0 then parts[1] = "No reply yet" end
    return table.concat(parts, " · ")
end

-- notice_lines is the message as the rows it takes over the footer, wrapped to
-- the window and at most half of it.
function M.notice_lines(width: integer, height: integer, message: string): {string}
    if message == "" then return {} end
    local rows: {string} = {}
    for part in (message .. "\n"):gmatch("([^\n]*)\n") do
        for _, line in ipairs(wrap.lines(text.bound(part, 4096), width - 2)) do
            if #rows < math.floor(height / 2) then rows[#rows + 1] = line end
        end
    end
    return rows
end
-- notice draws the message's rows over the footer.
function M.notice(painter: frame.Painter, message: string)
    if painter.height < 6 then return end
    local rows = M.notice_lines(painter.width, painter.height, message)
    for index, row in ipairs(rows) do frame.line(painter, painter.height - 2 - #rows + index, row, painter.theme.text) end
end

function M.draw(width: integer, height: integer, preferences: appearance.Preferences,
    rows: {protocol.SessionSnapshot}, selected: integer, status: string, filtered: boolean, workspaces: {[string]: agents.Workspace}?,
    show_closed: boolean?, waits: agents.Waits?): Frame
    local painter = frame.new(width, height, preferences)
    local work = frame.layout(painter, false, true).work
    frame.header(painter, "SESSIONS", tostring(#rows) .. (#rows == 1 and " session" or " sessions") .. (filtered and " · this workspace" or "") .. (show_closed and " · closed shown" or ""))
    local capacity = math.floor(math.max(0, (work.height - math.max(1, #M.notice_lines(width, height, status))) / 3))
    local window = frame.window(#rows, capacity, selected, 0)
    local y = work.y
    local previous_bee: string? = nil
    for index = window.offset + 1, math.min(#rows, window.offset + window.capacity) do
        local item = rows[index]
        local bee, home = item.node or "This bee", agents.home(item.session)
        if bee ~= previous_bee then
            frame.line(painter, y, "Bee · " .. bee, painter.theme.muted)
            y, previous_bee = y + 1, bee
        end
        frame.row(painter, y, frame.tagged(width, text.bound(agents.label(item.provider, item.title), 512), state(item, waits and waits[item.session])), index == selected, "session", index, item.session, nil, true, 2)
        frame.row_actions(painter, {kind = "session", index = index, key = item.session, selected = index == selected, actions = M.actions(item)})
        frame.line(painter, y + 1, text.bound(detail_line(item, workspaces and home and workspaces[home] or nil), 512), painter.theme.muted)
        y = y + 2
    end
    if #rows == 0 and status == "" then frame.empty(painter, work.y, "No sessions yet", "Start an agent to open one") end
    M.notice(painter, status)
    local buttons: {frame.Button} = {}
    local function button(kind: string, key: string, label: string, enabled: boolean, primary: boolean?, more: boolean?)
        if height >= 6 then buttons[#buttons + 1] = {kind = kind, key = key, label = label, enabled = enabled, primary = primary, more = more} end
    end
    if #rows > 0 then button("open", "Enter", "Open", rows[selected] ~= nil, true) end
    button("new_session", "N", "Start agent", true, #rows == 0)
    button("profiles", "P", "Profiles", true)
    button("allowances", "A", "Allowances", true, nil, true)
    button("mcp_clients", "M", "MCP clients", true, nil, true)
    button("details_listed", "Ctrl+D", "Details", rows[selected] ~= nil, nil, true)
    frame.footer(painter, "", #rows > 0 and LIST_HINTS or HINTS, MORE, buttons)
    return {rows = frame.rows(painter), hits = painter.hits, controls = painter.controls, capacity = window.capacity}
end
-- details draws one listed session: what it is, where it runs and the
-- access its agent holds on other bees.
function M.details(width: integer, height: integer, preferences: appearance.Preferences, item: protocol.SessionSnapshot, access: {string}?, profile: string?, wait: agents.Wait?): frame.View
    local painter = frame.new(width, height, preferences)
    frame.header(painter, "SESSION DETAILS", agents.label(item.provider, item.title))
    local lines: {string} = {"Session: " .. item.session, "Bee: " .. (item.node or "This bee"), profile or "Profile: none", "Definition: " .. (item.definition or "Unavailable"),
        "Workspace: " .. (item.workspace or "Unavailable"), "State: " .. state(item, wait)}
    local function add(more: {string}) for _, line in ipairs(more) do lines[#lines + 1] = line end end
    if item.effective_profile then add(profiles.shown(item.effective_profile, {"placement", "worktree", "account", "role"})) end
    if item.last_result and item.last_result.summary ~= "" then add({"Last reply: " .. item.last_result.summary}) end
    if access then add(#access > 0 and access or {"Access on other bees: none"}) end
    for index = 1, math.min(#lines, height - 6) do frame.line(painter, index + 2, text.bound(lines[index], width - 4), painter.theme.text) end
    frame.footer(painter, "", HINTS, nil, {{kind = "close_details", key = "Esc", label = "Sessions", enabled = true, primary = true}})
    return frame.view(painter)
end
return M

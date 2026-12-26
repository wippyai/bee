-- MIT. One open Agent session: its activity, the work given to it and each
-- result, with a line to give it more work. Text is bounded to the display.
local machines = require("machines")
local tty = require("tty")
local registry = require("registry")
local descriptor = require("descriptor")
local preferences = require("preferences")
local profile_protocol = require("profile_protocol")
local appearance = require("appearance")
local frame = require("frame")
local text = require("text")
local agents = require("agents")
local directory_view = require("directory_view")
local protocol = require("protocol")
local message_draft = require("message_draft")
local M = {}
-- The footer names only keys the buttons above it do not show; help lists
-- them all.
local HINTS = frame.hints({{key = "Ctrl+D", verb = "details"}})
function M.permission_status(snapshot: protocol.SessionSnapshot): string
    local profile = snapshot.effective_profile
    local mode = profile and profile.bee and profile.bee.permission_answers or "provider"
    local provider = snapshot.provider
    if not provider then return "Permission answers: provider context unavailable" end
    local declared = descriptor.find_provider(registry.snapshot(), provider)
    if not declared then return "Permission answers: provider context unavailable" end
    local saved = profile and profile_protocol.preferences(profile)
    local summary = saved and preferences.permission_summary(declared, saved.options)
    if summary then return summary end
    local selected = descriptor.permission_answer(declared, snapshot.terminal == true and "window" or "first_turn")
    if selected.transport == "provider" or mode == "provider" then
        return "Permission answers: Provider-owned" .. (selected.reason and " · " .. selected.reason or "")
    end
    return "Permission answers: " .. (mode == "deny" and "Deny" or "Needs you") .. " · " .. selected.transport
        .. (selected.reason and " · " .. selected.reason or "")
end

local MORE = frame.hints({{key = "Enter", verb = "send"}, {key = "Ctrl+K", verb = "stop work"},
    {key = "Ctrl+X", verb = "close session"}, {key = "Ctrl+R", verb = "delete session"}, {key = "Ctrl+E", verb = "rename session"}, {key = "Esc", verb = "sessions"}})
local CLOSED = frame.hints({{key = "Enter", verb = "start agent"}, {key = "Ctrl+R", verb = "delete session"}, {key = "Ctrl+E", verb = "rename session"}, {key = "Esc", verb = "sessions"}})
local ACTIVITY_ROLE = {idle = "muted", working = "accent", blocked = "warn", stalled = "warn"}
local STATE_ROLE = {starting = "muted", queued = "muted", working = "muted", ready = "text", failed = "error", blocked = "warn", uncertain = "warn", budget_exceeded = "error"}
local STATE_LABEL = {starting = "starting", queued = "queued", working = "working", ready = "", failed = "", blocked = "blocked", uncertain = "uncertain", budget_exceeded = "budget exceeded"}

-- wrap breaks text into lines of at most room cells, at spaces where it can.
local function wrap(value: string, room: integer): {string}
    local out: {string} = {}
    local width = math.floor(math.max(1, room))
    for line in (value .. "\n"):gmatch("(.-)\n") do
        local rest = line:gsub("%c", " ")
        while tty.text.width(rest) > width do
            local piece = tty.text.cut(rest, 0, width)
            local space = rest:sub(#piece + 1, #piece + 1):match("%s") and #piece + 1 or tonumber((piece:match("^.*()%s"))) or 0
            out[#out + 1] = space > 1 and rest:sub(1, space - 1) or piece
            rest = space > 1 and rest:sub(space + 1):gsub("^%s+", "") or rest:sub(#piece + 1)
        end
        out[#out + 1] = rest
    end
    return out
end

-- Transcript rows: each input, then its state or result.
function M.lines(conv: agents.Conversation, room: integer): {frame.LogLine}
    local lines: {frame.LogLine} = {}
    local function add(value: string, role: string, first: string, narrower: integer?)
        for index, row in ipairs(wrap(value, room - 2 - (narrower or 0))) do lines[#lines + 1] = {text = (index == 1 and first or "  ") .. row, role = role} end
    end
    for _, turn in ipairs(conv.turns) do
        add(turn.input, "accent", "> ")
        local tools = turn.tools or {}
        local keys: {string} = {}
        for key in pairs(tools) do keys[#keys + 1] = key end
        table.sort(keys)
        for _, key in ipairs(keys) do lines[#lines + 1] = {text = "  " .. text.bound(tools[key], room - 2), role = "muted"} end
        if turn.progress and turn.state == "starting" then add(turn.progress, "muted", "  ") end
        local role, label = STATE_ROLE[turn.state], STATE_LABEL[turn.state]
        if turn.text == "" then lines[#lines + 1] = {text = "  " .. (label ~= "" and label or turn.state), role = role}
        elseif label == "" then add(turn.text, role, "  ")
        else add(turn.text, role, "  " .. label .. ": ", #label + 2) end
        local reply = turn.text:lower()
        if reply:find("workspace is read-only", 1, true) or reply:find("permission denied", 1, true)
            or (reply:find("permission", 1, true) and reply:find("wasn't granted", 1, true)) then
            lines[#lines + 1] = {text = "  CLI refusals are not Bee approvals.", role = "warn"}
            lines[#lines + 1] = {text = "  Choose a writable profile or folder, then start a new session.", role = "warn"}
        end
    end
    return lines
end
-- detail_lines are the session's identity, permissions, access and work.
local function detail_lines(conv: agents.Conversation, room: integer): {frame.LogLine}
    local snapshot = conv.session.snapshot
    local lines: {frame.LogLine} = {}
    local function add(value: string, role: string?) lines[#lines + 1] = {text = value, role = role} end
    for _, line in ipairs({"Session: " .. snapshot.session, conv.profile or "Profile: none", "Definition: " .. (snapshot.definition or "Unavailable"),
        "Workspace: " .. (snapshot.workspace or "Unavailable")}) do add(line) end
    for _, row in ipairs(wrap(M.permission_status(snapshot), room)) do add(row, "muted") end
    for _, row in ipairs(conv.access or {}) do add(row) end
    for _, turn in ipairs(conv.turns) do
        add("Work: " .. turn.work:ref())
        for _, row in ipairs(wrap(turn.diagnostics or "", room)) do if row ~= "" then add(row, "muted") end end
    end
    return lines
end
-- with_rail draws the sessions beside the open one, marked where the person
-- selected another.
local RAIL = 26
local function with_rail(height: integer, preferences: appearance.Preferences, sidebar: {protocol.SessionSnapshot}, mark: string, body: frame.View): frame.View
    local rail = frame.new(RAIL, height, preferences)
    frame.header(rail, "SESSIONS")
    local selected = 0
    for index, item in ipairs(sidebar) do if item.session == mark then selected = index end end
    local window = frame.window(#sidebar, height - 4, selected, 0)
    for index = window.offset + 1, math.min(#sidebar, window.offset + window.capacity) do
        local item = sidebar[index]
        frame.row(rail, index - window.offset + 2, item.activity .. " · " .. text.bound(agents.label(item.provider, item.title), 128), index == selected, "sidebar_session", index, item.session)
        frame.row_actions(rail, {kind = "sidebar_session", index = index, key = item.session, actions = directory_view.actions(item), select = "sidebar_select"})
    end
    frame.fill(rail, height)
    frame.put(rail, 2, height, "Esc sessions", RAIL - 2, rail.theme.muted)
    local view = frame.view(rail)
    for index, row in ipairs(view.rows) do view.rows[index] = row .. body.rows[index] end
    for _, hit in ipairs(body.hits) do
        hit.x = hit.x + RAIL
        view.hits[#view.hits + 1] = hit
    end
    local controls = assert(body.controls)
    for _, row in ipairs(frame.controls(rail).rows) do controls.rows[#controls.rows + 1] = row end
    return {rows = view.rows, hits = view.hits, controls = controls}
end

function M.draw(width: integer, height: integer, preferences: appearance.Preferences, conv: agents.Conversation,
    draft: message_draft.Draft, status: string, sidebar: {protocol.SessionSnapshot}?, marked: string?): frame.View
    if sidebar and #sidebar > 0 and width >= 120 then
        return with_rail(height, preferences, sidebar, marked or conv.session:ref(), M.draw(width - RAIL, height, preferences, conv, draft, status))
    end
    local painter = frame.new(width, height, preferences)
    local theme, snapshot, shown = painter.theme, conv.session.snapshot, draft.shown
    local closed, controlled = snapshot.lifecycle == "closed", agents.controls(conv.node, conv.peer_scope)
    frame.header(painter, "SESSION", (conv.node and (machines.read()[conv.node] or "another machine") .. " · " or "") .. text.bound(agents.label(snapshot.provider, snapshot.title), 128))
    if height >= 3 then
        local badge = snapshot.activity .. (snapshot.queue_count > 0 and (" · " .. tostring(snapshot.queue_count) .. " queued") or "")
        frame.badge(painter, 2, 2, badge, ACTIVITY_ROLE[snapshot.activity])
        if snapshot.lifecycle ~= "active" then frame.put(painter, #badge + 5, 2, snapshot.lifecycle, width - #badge - 6, theme.muted) end
    end
    if height >= 7 then frame.line(painter, 3, shown and message_draft.describe(shown) .. " · read-only" or "Conversation · " .. (snapshot.provider or "Agent"), theme.muted) end
    -- An opened chip shows its pasted text, read-only, in place of the
    -- conversation.
    local lines: {frame.LogLine} = {}
    if shown then for _, row in ipairs(wrap((shown.text:gsub("\n$", "")), width - 2)) do lines[#lines + 1] = {text = row} end
    elseif conv.details then lines = detail_lines(conv, width - 4)
    else lines = M.lines(conv, math.floor(math.max(1, width - 2))) end
    if #lines == 0 and height >= 9 then
        frame.empty(painter, 4, "Ready for work", "Type below, then Enter sends work to this session")
    end
    local offset = math.floor(math.max(0, #lines - (height - 8)))
    if shown then offset = math.floor(math.min(draft.offset, offset)) end
    if height >= 7 then frame.log(painter, 4, height - 5, {lines = lines, selected = 0, offset = offset, focused = false}) end
    if height >= 5 then
        frame.line(painter, height - 3, conv.read_only and "Read-only · messaging is not allowed by this bee" or closed and "Closed · history remains available" or "> " .. message_draft.line(draft, width - 4), theme.text)
    end
    local message = status ~= "" and status or conv.notice
    local selected = message == "" and message_draft.selected(draft)
    if shown then message = "Esc or Enter closes the pasted text · Up, Down, PgUp and PgDn scroll it"
    elseif selected then message = "Enter shows pasted text #" .. tostring(selected.number) .. " · Delete removes it"
    elseif message == "" and snapshot.activity == "stalled" and snapshot.activity_evidence then
        message = "No progress for " .. tostring(snapshot.activity_evidence.quiet_for_ms) .. " ms · " .. snapshot.activity_evidence.turn
    end
    directory_view.notice(painter, message)
    if height < 2 then return frame.view(painter) end
    frame.footer(painter, "", closed and "" or HINTS, closed and CLOSED or MORE, height < 5 and {} or {
        {kind = closed and "new_from_session" or "send", key = "Enter", label = closed and "Start agent" or "Send", enabled = not conv.read_only and (closed or not message_draft.empty(draft) and snapshot.lifecycle == "active"), primary = true},
        {kind = "back", key = "Esc", label = "Sessions", enabled = true},
        {kind = "details", key = "Ctrl+D", label = conv.details and "Hide details" or "Details", enabled = true, more = true},
        {kind = "stop_work", key = "Ctrl+K", label = "Stop current work", enabled = controlled and agents.pending(conv)},
        {kind = "close_session", key = "Ctrl+X", label = "Close session", enabled = controlled and snapshot.lifecycle == "active"},
        {kind = "remove_session", key = "Ctrl+R", label = "Delete session", enabled = controlled, more = true},
        {kind = "rename_session", key = "Ctrl+E", label = "Rename session", enabled = controlled, more = true},
    })
    return frame.view(painter)
end
return M

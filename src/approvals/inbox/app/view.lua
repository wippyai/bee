-- MIT. The inbox frame: rows of requests, the selected request's proposed
-- effect first with technical details behind a toggle, explicit actions
-- and the status line. Every text comes through the model's bounding; the
-- view interprets nothing.
local appearance = require("appearance")
local frame = require("frame")
local model = require("model")
local review_lines = require("review_lines")
local broad_authority = require("broad")
local wire = require("wire")
local leases = require("leases")
local names = require("names")
local tty = require("tty")
local glyphs = require("glyphs")
type Frame = {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?, capacity: integer, offset: integer, review_first: integer?, review_last: integer?, review_total: integer?}
local windows = require("windows")
local clock = require("clock")
local time = require("time")
local M = {}
-- The time fact of a request: its deadline while it waits for the person,
-- afterwards who settled it and when.
local function timing(view: model.ApprovalView, displays: {[string]: model.Display}?, owners: {[string]: boolean}?, machines: {[string]: string}?): string
    if view.state == "pending" then return "Decide by: " .. clock.local_deadline(view.expires_at) end
    local settled = view.decided_at
    return model.decision_line(view, displays, owners, machines) .. (settled and (" · " .. clock.local_time(settled)) or "")
end
local function prompt_lines(prompt: string, width: integer, prefix: string?): {string}
    local rest = (prefix == nil and "Asked: " or prefix) .. prompt
    local room = math.floor(math.max(1, width - 2))
    local lines: {string} = {}
    repeat
        local part = tty.text.cut(rest, 0, room)
        local cut = #part
        if cut == 0 and rest ~= "" then
            local byte = string.byte(rest, 1) or 0
            cut = byte >= 0xF0 and 4 or (byte >= 0xE0 and 3 or (byte >= 0xC0 and 2 or 1))
        end
        if cut < #rest then
            local space = part:find("%s[^%s]*$")
            if space and space > 1 then cut = space - 1 end
        end
        lines[#lines + 1] = rest:sub(1, cut)
        rest = rest:sub(cut + 1):gsub("^%s+", "")
    until rest == ""
    return lines
end
local function state_label(row: model.Row, displays: {[string]: model.Display}?): string
    local history = model.history(row.view, displays)
    if history then return history end
    if row.state == "decided" then return row.decision or "decided" end
    return row.state
end
local HINTS = frame.hints({{key = "↑↓", verb = "select"}, {key = "Esc", verb = "close"}})
local REVIEW_HINTS = frame.hints({{key = "↑↓ PgUp PgDn", verb = "scroll"}, {key = "A", verb = "approve at the end"}, {key = "D", verb = "deny"}, {key = "Esc", verb = "back"}})
local function draw_review(width: integer, height: integer, preferences: appearance.Preferences, state: model.State,
    detail: model.ApprovalView, slice: leases.Slice, status: string): Frame
    local painter = frame.new(width, height, preferences)
    local footer_buttons: {frame.Button} = {}
    local theme = painter.theme
    local lines = leases.review_lines(detail, width, state.requester_names, state.displays)
    local visible = math.floor(math.max(1, height - 5))
    local top, complete = leases.review_frame(slice, detail, #lines, visible)
    frame.header(painter, "APP UPDATES", "lines " .. tostring(math.min(#lines, top + visible)) .. " of " .. tostring(#lines))
    for slot = 1, visible do
        local value = lines[top + slot]
        if not value then break end
        frame.line(painter, 2 + slot, value, theme.text)
    end
    if height >= 4 then
        local idle = state.pending == nil
        local buttons: {frame.Button} = {{kind = "approve", key = "A", label = "Allow once", enabled = complete and idle, primary = true}}
        if model.window_cap(state) >= 1800000 then buttons[#buttons + 1] = {kind = "allow_30", key = "F", label = detail.reallow and "Re-allow 30 min" or "Allow 30 min", enabled = complete and idle} end
        if model.window_cap(state) > 1800000 then buttons[#buttons + 1] = {kind = "allow_longer", key = "L", label = "Allow longer", enabled = complete and idle} end
        buttons[#buttons + 1] = {kind = "deny", key = "D", label = "Deny", enabled = complete and idle}
        buttons[#buttons + 1] = {kind = "technical", key = "T", label = "Details", enabled = true, more = true}
        footer_buttons = buttons
    end
    local message = status
    if message == "" then message = state.notice end
    if message == "" and not complete then message = "Scroll to the end of the terms to approve" end
    frame.footer(painter, message, REVIEW_HINTS, nil, footer_buttons)
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter), capacity = visible, offset = 0}
end
local function draw_windows(width: integer, height: integer, preferences: appearance.Preferences, state: model.State, offset: integer, status: string): Frame
    local painter = frame.new(width, height, preferences)
    local footer_buttons: {frame.Button} = {}
    if state.grant_detail then
        local lines: {string} = {}
        for _, line in ipairs(state.grant_detail) do
            for _, wrapped in ipairs(frame.flow({{value = wire.text(line,8192)}},math.floor(math.max(1,width - 4)),0)) do lines[#lines + 1] = wrapped.value or "" end
        end
        state.grant_line_count = #lines
        local visible = math.floor(math.max(1,height - 5))
        frame.header(painter,"ACCESS HISTORY",tostring(#lines) .. " lines")
        for slot = 1,visible do
            local line = lines[offset + slot]
            if line then frame.line(painter,2 + slot,line,painter.theme.text) end
        end
        frame.footer(painter,status,frame.hints({{key = "↑↓",verb = "scroll"},{key = "X",verb = "revoke"},{key = "Esc",verb = "grants"}}))
        return {rows = frame.rows(painter),hits = painter.hits,controls = frame.controls(painter),capacity = visible,offset = offset}
    end
    frame.header(painter, "YOUR ACCESS", tostring(#state.grants) .. " permissions")
    local window = frame.window(#state.grants, height - 5, state.grant_selected, offset)
    if #state.grants == 0 then frame.empty(painter, 3, "No saved permissions", "Approved access appears here. Esc returns to requests.") end
    for slot = 1, window.capacity do
        local index = window.offset + slot
        local grant = state.grants[index]
        if not grant then break end
        local names: {[string]: string} = {gateway_access = "Agent access", approval_window = "Temporary permission", governance_lease = "App updates", runtime_lease = "App access", follow = "Shared app updates", docker = "Container access"}
        local request = state.rows[grant.approval_id or ""]
        local who = state.requester_names and state.requester_names[grant.requester_id] or (grant.requester_id:match("^bs:") and "Agent session" or "App")
        local duration = grant.until_ms and (windows.permanent(grant.until_ms) and "until you revoke it" or "until " .. clock.stamp(grant.until_ms)) or (grant.terms.kind == "until_revoked" and "until you remove access" or "while its session or connection is open")
        local usage = grant.max_uses and (" · " .. tostring(grant.used) .. " of " .. tostring(grant.max_uses) .. " uses") or ""
        local label = (names[grant.domain] or "Permission") .. " for " .. who .. " · " .. grant.state .. " · " .. duration .. usage
        if request then label = label .. " · " .. (review_lines.allowance_text(request.view, state.machines) or request.prompt) end
        frame.row(painter, 2 + slot, label, index == state.grant_selected, "window_row", index, grant.grant_id)
    end
    if height >= 4 then footer_buttons = {
        {kind = "window_revoke", key = "X", label = "Revoke now", enabled = state.grants[state.grant_selected] ~= nil and state.grants[state.grant_selected].state ~= "revoked", primary = true},
        {kind = "grant_history", key = "H", label = "Details and history", enabled = state.grants[state.grant_selected] ~= nil},
        {kind = "refresh", key = "R", label = "Refresh", enabled = true},
        {kind = "window_back", key = "U", label = "Requests", enabled = true},
    } end
    frame.footer(painter, status, frame.hints({{key = "↑↓", verb = "select"}, {key = "X", verb = "revoke"}, {key = "U", verb = "requests"}}), nil, footer_buttons)
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter), capacity = window.capacity, offset = window.offset}
end
-- The install card as lines: the title, who made it, each fact once and the
-- scope.
local function card_lines(card: review_lines.Card): {string}
    local lines: {string} = {card.glyph .. " " .. card.title}
    if card.maker then lines[#lines + 1] = "  " .. card.maker end
    for _, section in ipairs(card.sections) do
        lines[#lines + 1] = ""
        lines[#lines + 1] = "  " .. section.heading
        for _, line in ipairs(section.lines) do lines[#lines + 1] = "  " .. line end
    end
    lines[#lines + 1] = ""
    lines[#lines + 1] = "  " .. card.scope
    return lines
end
-- A pending permission leads with the question and what it lets the agent
-- do; who asks and the exact capability are details (T). An exact version to
-- install is approved once or denied; a repeatable permission may also be
-- allowed for a while.
local function draw_prompt(width: integer, height: integer, preferences: appearance.Preferences, state: model.State, detail: model.ApprovalView, offset: integer, status: string): Frame
    local painter = frame.new(width, height, preferences)
    local group: {model.ApprovalView} = {detail}
    local activation = detail.proposal.ref == leases.ACTIVATION
    local one_time = activation or detail.proposal.ref == "bee.harness.profiles:propose"
    local cap = one_time and 0 or model.window_cap(state)
    frame.header(painter, "NEEDS YOU", detail.state == "pending" and "Reviewing request" or model.decision_line(detail, state.displays, state.owners, state.machines))
    local lines: {string} = {}
    local readable = width > 2 and detail.prompt.text ~= nil
    for _, item in ipairs(group) do
        local card = review_lines.card(item, state.machines)
        local source: {string} = {}
        if card then
            for _, line in ipairs(card_lines(card)) do source[#source + 1] = line end
            source[#source + 1] = "From: " .. model.requester_name(item, state.requester_names, state.displays)
        else
            local facts = model.review(item)
            source[#source + 1] = facts.title
            source[#source + 1] = ""
            source[#source + 1] = "From: " .. model.requester_name(item, state.requester_names, state.displays)
            local summary = model.summary(item, 0, state.displays)
            source[#source + 1] = "Access: " .. (facts.access
                or (summary.effect ~= "operation" and summary.effect ~= "attempt" and summary.effect or "This action"))
            if facts.reason then source[#source + 1] = "Reason: " .. facts.reason end
            if facts.exposure and facts.exposure ~= "" then source[#source + 1] = facts.exposure end
            local command = item.proposal.payload.command
            if type(command) == "string" then source[#source + 1] = "Command: " .. wire.text(command, 8192) end
            for _, line in ipairs(review_lines.permission_lines(item)) do source[#source + 1] = line end
            source[#source + 1] = "Lasts: " .. model.duration(item, state.displays)
        end
        source[#source + 1] = timing(item, state.displays, state.owners, state.machines)
        if not card then
            source[#source + 1] = ""
            local consequence = item.proposal.payload.consequence
            local display = model.display(item, state.displays)
            source[#source + 1] = type(consequence) == "string" and wire.text(consequence, 2048)
                or (display and display.consequence)
                or "Approval lets this action proceed. Its changes may remain after access ends."
        end
        local result = type(item.effect_result) == "table" and item.effect_result or (item.effect and item.effect.receipt)
        if type(result) == "table" and type(result.error) == "string" then source[#source + 1] = model.decision_line(item, state.displays, state.owners, state.machines) .. ": " .. wire.text(result.error, 2048) end
        for _, line in ipairs(source) do
            for _, wrapped in ipairs(prompt_lines(line, width, "")) do
                if tty.text.width(wrapped) > width - 2 then readable = false end
                lines[#lines + 1] = wrapped
            end
        end
        lines[#lines + 1] = ""
    end
    local visible = math.floor(math.max(0, height - 6))
    local top = math.floor(math.max(0, math.min(offset, math.max(0, #lines - visible))))
    for slot = 1, visible do
        local line = lines[top + slot]
        if line then frame.line(painter, 2 + slot, line, painter.theme.text) end
        if slot == 1 then frame.put(painter, 1, 3, "›", 1, painter.theme.accent) end
    end
    local complete = readable and visible > 0 and top + visible >= #lines
    local idle = state.pending == nil and detail.state == "pending" and complete
    local buttons: {frame.Button} = {{kind = "approve", key = "A", label = detail.request_kind == "question" and "Answer" or "Approve", enabled = idle, primary = true}}
    if cap >= 1800000 then buttons[#buttons + 1] = {kind = "allow_30", key = "F", label = detail.reallow and "Re-allow 30 min" or "Allow 30 min", enabled = idle, more = true} end
    if cap > 1800000 then buttons[#buttons + 1] = {kind = "allow_longer", key = "L", label = detail.reallow and "Re-allow longer" or "Allow longer", enabled = idle, more = true} end
    buttons[#buttons + 1] = {kind = "deny", key = "D", label = "Deny", enabled = idle}
    buttons[#buttons + 1] = {kind = "back", key = "Esc", label = "Requests", enabled = true}
    buttons[#buttons + 1] = {kind = "technical", key = "T", label = "Details", enabled = true, more = true}
    if activation then buttons[#buttons + 1] = {kind = "lease", key = "E", label = "Allow future updates", enabled = idle, more = true} end
    buttons[#buttons + 1] = {kind = "windows", key = "U", label = "Your access", enabled = true, more = true}
    if detail.requesting_session then buttons[#buttons + 1] = {kind = "source", key = "S", label = "Conversation", enabled = true, more = true} end
    if state.longer then
        for index, choice in ipairs(state.longer_choices) do
            buttons[#buttons + 1] = {kind = "window_choice", key = tostring(index), label = choice.label, enabled = idle, more = true}
        end
    end
    local message = status ~= "" and status or state.notice
    if message == "" then message = detail.state ~= "pending" and model.decision_line(detail, state.displays, state.owners, state.machines) or (complete and "Read the request, then press A or D to decide" or "Read every line before deciding · ↓ scroll") end
    frame.footer(painter, message, frame.hints({{key = "↑↓", verb = "scroll"}}), nil, height >= 4 and buttons or {})
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter), capacity = visible, offset = top,
        review_first = top + 1, review_last = math.min(#lines, top + visible), review_total = readable and #lines or nil}
end

function M.quick_decidable(row: model.Row?, displays: {[string]: model.Display}?): boolean
    if not row or row.state ~= "pending" then return false end
    if model.answered_where_asked(row.view, displays) then return false end
    if row.view.proposal.ref == leases.ACTIVATION then return false end
    -- A list row cuts long lines, so broad authority is decided on the opened card.
    local broad = broad_authority.items(row.view.proposal.payload.broad)
    if not broad or #broad > 0 then return false end
    return not leases.is_review(row.view)
end

function M.draw(width: integer, height: integer, preferences: appearance.Preferences, state: model.State, rows: {model.Row}, offset: integer, status: string, slice: leases.Slice, workspace_names: {[string]: wire.Workspace}?, quick_decide: boolean | string | nil): Frame
    if state.grants_view then return draw_windows(width, height, preferences, state, offset, status) end
    local open = state.detail
    local chosen = model.selected_row(state)
    if open and chosen and open.approval_id == chosen.approval_id and leases.is_review(open) and not state.technical and not (state.longer and slice.review_complete) then
        return draw_review(width, height, preferences, state, open, slice, status)
    end
    if open and chosen and open.approval_id == chosen.approval_id and not state.technical then
        return draw_prompt(width, height, preferences, state, open, offset, status)
    end
    if open and state.technical then
        local painter = frame.new(width, height, preferences)
        frame.header(painter, "REQUEST DETAILS", "Read-only")
        local lines = {"Request: " .. open.approval_id, "Requester: " .. open.requester_id, "Owner: " .. open.owner_node,
            "Digest: " .. open.proposal_digest, "Revision: " .. tostring(open.revision)}
        if open.decider_id then lines[#lines + 1] = "Decided by: " .. open.decider_id end
        local selected = model.summary(open, 0, state.displays)
        lines[#lines + 1] = "Effect: " .. selected.effect
        lines[#lines + 1] = "Target: " .. selected.target
        lines[#lines + 1] = "Policy: " .. selected.policy
        lines[#lines + 1] = "Proposal: " .. open.proposal.ref .. " · " .. open.request_kind
        lines[#lines + 1] = "Owner incarnation: " .. tostring(open.owner_incarnation)
        local assurance = model.assurance(open)
        if assurance then lines[#lines + 1] = "Confirmed gesture: " .. assurance end
        if open.requesting_session then lines[#lines + 1] = "Source session: " .. open.requesting_session end
        for _, value in ipairs(review_lines.permission_lines(open)) do lines[#lines + 1] = value end
        for _, value in ipairs(review_lines.payload_lines(open)) do lines[#lines + 1] = value end
        local wrapped: {string} = {}
        for _, value in ipairs(lines) do for _, row in ipairs(prompt_lines(value, width, "")) do wrapped[#wrapped + 1] = row end end
        local visible = math.floor(math.max(1, height - 5))
        local top = math.floor(math.max(0, math.min(offset, math.max(0, #wrapped - visible))))
        for slot = 1, visible do if wrapped[top + slot] then frame.line(painter, slot + 2, wrapped[top + slot], painter.theme.text) end end
        frame.footer(painter, "", frame.hints({{key = "↑↓", verb = "scroll"}}), nil,
            {{kind = "technical", key = "T", label = "Hide details", enabled = true, more = true}, {kind = "back", key = "Esc", label = "Request", enabled = true}})
        return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter), capacity = visible, offset = top}
    end
    local painter = frame.new(width, height, preferences)
    local footer_buttons: {frame.Button} = {}
    local theme = painter.theme
    local locations: {[string]: wire.Workspace} = workspace_names or {}
    local pending_total = 0
    local now = clock.epoch_seconds(time.now())
    for _, row in ipairs(rows) do
        local deadline = row.state == "pending" and clock.parse(row.view.expires_at) or nil
        if row.state == "pending" and (not deadline or clock.epoch_seconds(deadline) > now) then pending_total = pending_total + 1 end
    end
    frame.header(painter, "NEEDS YOU", #rows == 0 and "" or (tostring(pending_total) .. " pending · " .. tostring(#rows) .. " shown"))
    local selected = model.selected_row(state)
    local list_first = 3
    local list_last = height - 3
    local selected_index = 0
    if selected then
        for index, row in ipairs(rows) do if row.approval_id == selected.approval_id then selected_index = index end end
    end
    local card_height = width < 60 and 2 or 3
    local list_height = math.floor(math.max(0, list_last - list_first + 1))
    local capacity = math.floor((list_height + 1) / (card_height + 1))
    local window = frame.window(#rows, capacity, selected_index, offset)
    if #rows == 0 and list_last >= list_first then
        local resyncing = next(state.resyncing) ~= nil
        frame.empty(painter, list_first, resyncing and "Refreshing approvals…" or "No decisions needed",
            list_last > list_first and (resyncing and "Rebuilding the current workspace snapshot" or "Bee notifies you when a request arrives. R refreshes.") or nil)
    end
    for slot = 1, window.capacity do
        local row = rows[window.offset + slot]
        if not row then break end
        local card = review_lines.card(row.view, state.machines)
        local review = model.review(row.view)
        local is_agent_question = not card and row.view.proposal.ref == model.QUESTION and row.view.proposal.payload.review == nil
        local title = card and card.title or (is_agent_question and ("Question: " .. model.prompt(row.view)) or review.title)
        local facts = review_lines.permission_lines(row.view)
        if card then
            facts = {}
            for _, section in ipairs(card.sections) do
                for _, line in ipairs(section.lines) do facts[#facts + 1] = line end
            end
        end
        local display = model.display(row.view, state.displays)
        local capability = row.effect ~= "operation" and row.effect ~= "attempt" and not (display and display.effect_field)
        local question_hint = is_agent_question and (model.question_summary(row.view) or "Press A to answer") or nil
        local summary = question_hint or (#facts > 0 and table.concat(facts, " · ") or (capability and (glyphs.capability .. " Can use " .. row.effect) or "Open to read what this allows"))
        if review.access then summary = glyphs.capability .. " Can use " .. review.access end
        local workspace = locations[row.workspace_id]
        if workspace then summary = summary .. " · " .. (workspace.machine and workspace.machine .. " · " .. workspace.label or workspace.label .. " / " .. workspace.folder) end
        local one_time = row.view.proposal.ref == leases.ACTIVATION or row.view.proposal.ref == "bee.harness.profiles:propose"
        local scope = not one_time and (row.view.window_max_ttl_ms or 0) >= 1800000 and "for this action or 30 min" or "for this action"
        if row.view.window_grant then
            local grant = row.view.window_grant
            scope = windows.permanent(grant.until_ms) and windows.lasting(grant.granted_ms, grant.until_ms)
                or windows.duration(grant.until_ms - grant.granted_ms) .. " · ends " .. clock.local_deadline(grant.until_at)
        end
        scope = model.answered_lifetime(row.view) or scope
        if model.chosen_on_answer(row.view) then scope = "lifetime: you choose" end
        local separator = width < 60 and " " or " · "
        local shown = display
        local lasting = shown and shown.lasting and model.duration(row.view, state.displays) or scope
        local label = row.state == "pending" and state_label(row, state.displays) or (row.view.allowed_by_grant and model.history(row.view, state.displays))
        local meta = (label and (label .. separator) or "") .. lasting .. separator .. timing(row.view, state.displays, state.owners, state.machines)
        if card and width >= 100 then meta = meta .. " · " .. card.scope end
        frame.list_card(painter, list_first + (slot - 1) * (card_height + 1), card_height,
            {glyph = model.state_mark(row.state == "decided" and (row.decision or "decided") or row.state),
                title = title,
                requester = model.requester_name(row.view, state.requester_names, state.displays), summary = summary, meta = meta},
            window.offset + slot == selected_index, "row", window.offset + slot, row.approval_id)
    end
    local idle = state.pending == nil
    local quick_click = (quick_decide == true or quick_decide == "click") and M.quick_decidable(selected, state.displays)
    local quick_keys = quick_decide == true and quick_click
    local approve_label = selected and selected.request_kind == "question" and "Answer" or "Approve"
    if height >= 4 then
        local can_open = selected ~= nil
        local buttons: {frame.Button} = {}
        if quick_click then
            buttons[#buttons + 1] = {kind = "approve", key = quick_keys and "A" or nil, label = approve_label, enabled = idle, primary = true}
            buttons[#buttons + 1] = {kind = "deny", key = quick_keys and "D" or nil, label = "Deny", enabled = idle}
            buttons[#buttons + 1] = {kind = "open", key = "Enter", label = "Open", enabled = can_open}
        elseif #rows > 0 then
            buttons[#buttons + 1] = {kind = "open", key = "Enter", label = "Open", enabled = can_open, primary = true}
        end
        buttons[#buttons + 1] = {kind = "refresh", key = "R", label = "Refresh", enabled = idle, primary = #rows == 0, more = #rows > 0}
        buttons[#buttons + 1] = {kind = "windows", key = "U", label = "Your access", enabled = true, more = true}
        footer_buttons = buttons
    end
    local message = status
    if message == "" then message = state.notice end
    if message == "" then message = slice.notice end
    if message == "" and state.pending then message = "Saving your decision…" end
    if message == "" and #rows > 0 and not state.detail then
        if quick_keys then message = "Press A to " .. approve_label:lower() .. ", D to deny, or Enter to read details"
        elseif quick_click then message = "Choose a request · click " .. approve_label .. " or Deny, or press Enter to read details"
        else message = "Choose a request and press Enter to read it before deciding" end
    end
    for _, workspace in ipairs(state.workspaces) do
        local unavailable = state.unavailable[workspace]
        if message == "" and unavailable then
            local label = names.label(workspace)
            if state.technical then label = label .. " (" .. workspace .. ")" end
            message = "Workspace " .. label .. " unavailable: " .. unavailable
        end
    end
    if height >= 6 then frame.line(painter, height - 2, message, theme.text) end
    frame.footer(painter, "", #rows == 0 and frame.hints({{key = "R", verb = "refresh"}}) or HINTS, nil, footer_buttons)
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter), capacity = window.capacity, offset = window.offset}
end
return M

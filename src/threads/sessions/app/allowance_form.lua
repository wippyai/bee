-- MIT
local forms = require("forms")
local frame = require("frame")
local appearance = require("appearance")
local tty = require("tty")
local funcs = require("funcs")
local bounds = require("bounds")
local clock = require("clock")
local system = require("system")
local machinelist = require("machines")
local M = {}
type Object = {[string]: unknown}
type State = {form: forms.Form, workspace: string, approval: Object?, rows: {Object}, status: string, machines: {[string]: string}}
type Frame = {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?}
type Intent = {target: string, request: Object}
local UNKNOWN = "another machine"
local function fields(choices: {forms.Option}, levels: {forms.Option}, requested: string, fixed: boolean): forms.Form
    return forms.form_new({
        forms.field_select("peer", "Machine", choices, choices[1].value, {disabled = fixed}),
        forms.field_select("scope", "Access", levels, requested),
        forms.field_select("duration", "Duration", {{label = "1 hour", value = "3600000"}, {label = "24 hours", value = "86400000"},
            {label = "7 days", value = "604800000"}, {label = "Until you revoke it", value = "permanent"}}, "3600000"),
        forms.field_select("action", "Action", {{label = "Allow", value = "grant"}, {label = fixed and "Deny" or "Revoke", value = "revoke"}}, "grant"),
    })
end
-- new builds the form. machines names each node's machine; known lists the
-- nodes offered, the cluster's other nodes when nil. Opened for a request, the
-- form shows the requesting machine and cannot change it.
function M.new(workspace: string, approval: Object?, known: {string}?, machines: {[string]: string}?): State
    local names = machines or machinelist.read()
    local proposal = approval and bounds.object(approval.proposal)
    local payload = proposal and bounds.object(proposal.payload)
    local peer = payload and bounds.id(payload.peer) or ""
    local rows: {Object} = {}
    if not approval then
        local raw = funcs.call("bee.threads.sessions.binding:allowance", {operation = "list", workspace_id = workspace})
        local reply = bounds.object(raw)
        local value = reply and bounds.object(reply.value)
        local items = value and bounds.dense_list(value.items, 64, "allowances")
        for _, item in ipairs(items or {}) do
            local row = bounds.object(item)
            if row then rows[#rows + 1] = row end
        end
    end
    local levels: {forms.Option} = {{label = "List sessions: see agents here", value = "list"},
        {label = "Message and await: list, and send work and wait for results", value = "message"},
        {label = "Open sessions: message, and start and control sessions", value = "open"}}
    local requested = payload and bounds.member(payload.scope, {"list", "message", "open"}) or "list"
    if approval then
        table.insert(levels, 1, {label = "Choose what they may do", value = ""})
        requested = payload and bounds.member(payload.scope, {"list", "message", "open"}) or ""
    end
    local choices: {forms.Option} = {}
    local problem = ""
    if approval then
        choices[1] = {label = names[peer] or UNKNOWN, value = peer}
    else
        choices[1] = {label = "Choose a machine", value = ""}
        local seen: {[string]: boolean} = {}
        local local_node = system.node.id()
        local own = names[local_node]
        if own then seen[own:lower()] = true end
        -- A machine is offered once under its name; a node that advertises
        -- no machine is not live and is not offered, unless it already holds
        -- an allowance.
        local function offer(raw: unknown, held: boolean)
            local node = bounds.id(raw)
            local name = node and names[node]
            if not node or node == local_node or (not name and not held) then return end
            local key = name and name:lower() or node
            if seen[key] then return end
            seen[key] = true
            choices[#choices + 1] = {label = name or UNKNOWN, value = node}
        end
        if known then
            for index, node in ipairs(known) do if index <= 16 then offer(node, false) end end
        else
            local members, members_error = system.cluster.members()
            if members_error then problem = "Machines unavailable: " .. tostring(members_error) end
            for index, member in ipairs(members or {}) do if index <= 16 then offer(member.id, false) end end
        end
        for _, row in ipairs(rows) do offer(row.peer, true) end
    end
    return {workspace = workspace, approval = approval, rows = rows, status = problem, machines = names,
        form = fields(choices, levels, requested, approval ~= nil)}
end
local LEVELS: {[string]: string} = {list = "list sessions", message = "message and await sessions", open = "open and control sessions"}
local RANK: {[string]: integer} = {list = 1, message = 2, open = 3}
-- access_lines words the sessions an agent may use on other bees: a heading,
-- then one line per machine with the broadest level it holds there.
function M.access_lines(items: {Object}, names: {[string]: string}): {string}
    local held: {[string]: Object} = {}
    local order: {string} = {}
    for _, row in ipairs(items) do
        local name = names[tostring(row.peer)] or UNKNOWN
        local known = held[name]
        if not known then order[#order + 1] = name end
        local rank, known_rank = RANK[tostring(row.scope)] or 0, known and RANK[tostring(known.scope)] or 0
        if not known or rank > known_rank or (rank == known_rank and type(row.expires_ms) ~= "number") then held[name] = row end
    end
    if #order == 0 then return {} end
    local lines: {string} = {"Access on other bees"}
    for _, name in ipairs(order) do
        local row = held[name]
        lines[#lines + 1] = "  " .. name .. ": " .. (LEVELS[tostring(row.scope)] or tostring(row.scope))
            .. (type(row.expires_ms) == "number" and (" · until " .. clock.stamp(math.floor(row.expires_ms))) or " · until you revoke it")
    end
    return lines
end
-- agent_access reads the access one agent session holds on other bees.
function M.agent_access(workspace: string, subject: string): {string}
    local raw = funcs.call("bee.threads.sessions.binding:allowance", {operation = "list", workspace_id = workspace, subject = subject})
    local reply = bounds.object(raw)
    local value = reply and bounds.object(reply.value)
    local items: {Object} = {}
    for _, item in ipairs(value and bounds.dense_list(value.items, 64, "access") or {}) do
        local row = bounds.object(item)
        if row then items[#items + 1] = row end
    end
    return M.access_lines(items, machinelist.read())
end
function M.intent(state: State): (Intent?, string?)
    if not forms.validate(state.form) then return nil, "Fix the marked fields" end
    local peer = forms.value(state.form.fields[1])
    if peer == "" then return nil, "Choose a machine" end
    local scope, duration, action = forms.value(state.form.fields[2]), forms.value(state.form.fields[3]), forms.value(state.form.fields[4])
    local milliseconds = duration ~= "permanent" and math.tointeger(tonumber(duration)) or nil
    local approved = state.approval
    if scope == "" and action == "grant" then return nil, "Choose what agents from this machine may do" end
    if approved then
        return {target = "bee.approvals.binding:decide", request = {approval_id = approved.approval_id, expected_revision = approved.revision,
            proposal_digest = approved.proposal_digest, decision = action == "revoke" and "denied" or "approved",
            response = action == "grant" and {scope = scope, duration_ms = milliseconds} or nil}}, nil
    end
    return {target = "bee.threads.sessions.binding:allowance", request = {operation = action, peer = peer, workspace_id = state.workspace,
        scope = scope, duration_ms = milliseconds}}, nil
end
local PHRASES = {list = "list sessions", message = "message and await sessions", open = "open and control sessions"}
local LASTING = {["3600000"] = "for 1 hour", ["86400000"] = "for 24 hours", ["604800000"] = "for 7 days", permanent = "until you revoke it"}
-- confirmation words the applied choice for the status line.
function M.confirmation(state: State): string
    local peer = forms.value(state.form.fields[1])
    local name = state.machines[peer] or UNKNOWN
    local scope, duration, action = forms.value(state.form.fields[2]), forms.value(state.form.fields[3]), forms.value(state.form.fields[4])
    if action == "revoke" then return state.approval and ("Denied " .. name) or (name .. " may no longer use sessions here") end
    return name .. " may " .. (PHRASES[scope] or "use sessions") .. " here " .. (LASTING[duration] or "")
end
function M.draw(width: integer, height: integer, preferences: appearance.Preferences, state: State): Frame
    local painter = frame.new(width, height, preferences)
    frame.header(painter, "AGENT ALLOWANCES", "This bee · " .. state.workspace)
    local y = 3
    for _, row in ipairs(state.rows) do
        if y >= height - 12 then break end
        frame.line(painter, y, (state.machines[tostring(row.peer)] or UNKNOWN) .. " · " .. (row.allowed == true and tostring(row.scope) or "not allowed")
            .. (type(row.expires_ms) == "number" and (" · until " .. clock.stamp(math.floor(row.expires_ms))) or row.allowed == true and " · until you revoke it" or ""), painter.theme.muted)
        y = y + 1
    end
    local sizes: {integer} = {}
    for index, field in ipairs(state.form.fields) do sizes[index] = forms.rows(field) end
    local rects = frame.stack({x = 2, y = y, width = math.floor(math.max(1, width - 2)), height = math.floor(math.max(1, height - y - 3))}, sizes, 0)
    for index, rect in ipairs(rects) do forms.draw(painter, rect, state.form, index) end
    frame.footer(painter, state.status, frame.hints({{key = "Tab", verb = "next"}}), nil,
        {{kind = "submit", key = "Ctrl+S", label = "Apply", enabled = true, primary = true}, {kind = "cancel", key = "Esc", label = "Cancel", enabled = true}})
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter)}
end
function M.input(state: State, event: tty.TTYEvent, drawn: Frame): string?
    if event.type == "key" and event.action == "press" then
        if event.key_type == "escape" or event.key_type == "esc" then return "cancel" end
        if event.ctrl and event.key == "s" then return "submit" end
        forms.key(state.form, event)
    elseif event.type == "mouse" and event.action == "press" and event.button == "left" then
        local hit = frame.hit(drawn.hits, math.floor(tonumber(event.x) or 0), math.floor(tonumber(event.y) or 0))
        if hit and (hit.kind == "submit" or hit.kind == "cancel") then return hit.kind end
        if hit then forms.click(state.form, hit) end
    end
    return nil
end
return M

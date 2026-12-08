-- MIT. The decision form for an agent's request for an application's tools its
-- profile does not list. The person picks what lasts: this session only, a
-- lasting entry in the agent's saved profile as requestable or as active, or a
-- refusal. No choice is preselected, so no single key approves the widest one.
local tty = require("tty")
local funcs = require("funcs")
local json = require("json")
local appearance = require("appearance")
local frame = require("frame")
local forms = require("forms")
local bounds = require("bounds")
local model = require("model")
local wire = require("wire")
local lease_form = require("lease_form")
local M = {}
M.REF = "bee.gateway:access"
M.MAX_TRAITS = 16
type Object = {[string]: unknown}
type Frame = lease_form.Frame
type Saved = {workspace_id: string, profile_id: string, revision: integer, name: string, profile: Object}
type State = {form: forms.Form, view: model.ApprovalView, saved: Saved?, status: string}
type Choice = {choice: string, reason: string?}

-- applies is true for a request the gateway recorded as outside the profile.
function M.applies(view: model.ApprovalView): boolean
    return view.request_kind == "permission" and view.proposal.ref == M.REF and view.proposal.payload.unlisted == true
end

function M.traits(view: model.ApprovalView): {string}
    local capability = bounds.object(view.proposal.payload.capability)
    local scope = capability and bounds.object(capability.scope)
    return scope and bounds.ids(scope.traits, true) or {}
end

local function call(target: string, request: Object): (Object?, string?)
    local raw, err = funcs.call(target, request)
    if err then return nil, tostring(err) end
    local reply = bounds.object(raw)
    if not reply then return nil, "the owner returned an invalid reply" end
    if reply.ok ~= true then
        local fault = bounds.object(reply.error)
        local message = fault and bounds.text(fault.message, 512) or bounds.text(reply.message, 512)
        return nil, message or "the owner refused"
    end
    return bounds.object(reply.value), nil
end

-- locate reads the saved profile the asking session runs, as the person: the
-- session names its saved profile, the profile store holds the current
-- revision. A session without a saved profile has none to change.
function M.locate(view: model.ApprovalView): Saved?
    local session = view.requesting_session
    if not session then return nil end
    local snapshot_reply = call("bee.threads.sessions.binding:get", {session = session})
    local snapshot = snapshot_reply and bounds.object(snapshot_reply.value)
    local reference = snapshot and bounds.object(snapshot.saved_profile)
    local profile_id = reference and bounds.id(reference.id)
    if not profile_id then return nil end
    local stored = call("bee.harness.binding:call", {operation = "get", workspace_id = view.workspace_id, profile_id = profile_id})
    local profile = stored and bounds.object(stored.profile)
    local revision = stored and bounds.integer(stored.revision)
    if not stored or stored.tombstone == true or not profile or not revision then return nil end
    return {workspace_id = view.workspace_id, profile_id = profile_id, revision = revision,
        name = bounds.line(profile.name, 160) or profile_id, profile = profile}
end

function M.new(view: model.ApprovalView, saved: Saved?): State
    local choices: {forms.Option} = {{label = "Choose", value = ""}, {label = "Allow for this session", value = "session"}}
    if saved then
        choices[#choices + 1] = {label = "Allow and add to profile as requestable", value = "requestable"}
        choices[#choices + 1] = {label = "Allow and add to profile as active", value = "active"}
    end
    choices[#choices + 1] = {label = "Deny", value = "deny"}
    return {view = view, saved = saved, status = "", form = forms.form_new({
        forms.field_select("choice", "Decision", choices, ""),
        forms.field_text("reason", "Note to the agent", "", {max_length = 512, hint = "Optional; the agent reads it if you deny"}),
    })}
end

-- answer is the person's choice and note, or the problem with the form.
function M.answer(state: State): (Choice?, string?)
    local chosen = forms.value(state.form.fields[1])
    if chosen == "" then return nil, "Choose a decision" end
    local reason = forms.value(state.form.fields[2])
    return {choice = chosen, reason = reason ~= "" and reason or nil}, nil
end

-- response is what the decision records: the choice and, for a refusal, the
-- note the agent reads.
function M.response(answer: Choice): Object
    local value: Object = {choice = answer.choice}
    if answer.reason then value.reason = answer.reason end
    return value
end

-- outcome words what a recorded decision did.
function M.outcome(choice: string): string
    if choice == "requestable" then return "Allowed for this session and added to the profile as requestable" end
    if choice == "active" then return "Allowed for this session and added to the profile as active" end
    if choice == "deny" then return "Denied" end
    return "Allowed for this session"
end

-- with_traits returns a copy of the saved profile with the traits in the list
-- the choice names; a trait made active leaves the requestable list.
function M.with_traits(profile: Object, choice: string, traits: {string}): (Object?, string?)
    local encoded = json.encode(profile)
    local copied = encoded and bounds.object((json.decode(encoded)))
    if not copied then return nil, "the saved profile cannot be copied" end
    local active = bounds.ids(copied.active_traits or {}, true) or {}
    local requestable = bounds.ids(copied.requestable or {}, true) or {}
    for _, id in ipairs(traits) do
        if choice == "active" then
            if not bounds.member(id, active) then active[#active + 1] = id end
            for index = #requestable, 1, -1 do
                if requestable[index] == id then table.remove(requestable, index) end
            end
        elseif choice == "requestable" then
            if not bounds.member(id, active) and not bounds.member(id, requestable) then requestable[#requestable + 1] = id end
        else
            return nil, "only a lasting choice changes the profile"
        end
    end
    if #active > M.MAX_TRAITS then return nil, "At most 16 active traits" end
    if #requestable > M.MAX_TRAITS then return nil, "At most 16 requestable traits" end
    copied.active_traits = #active > 0 and active or nil
    copied.requestable = #requestable > 0 and requestable or nil
    return copied, nil
end

-- persist saves the lasting choice through the profile store the Agents
-- editor writes. The save is keyed by the approval so a retry replays.
function M.persist(state: State, answer: Choice): string?
    if answer.choice ~= "requestable" and answer.choice ~= "active" then return nil end
    local saved = state.saved
    if not saved then return "This session runs no saved profile" end
    local changed, change_error = M.with_traits(saved.profile, answer.choice, M.traits(state.view))
    if not changed then return change_error end
    local _, save_error = call("bee.harness.binding:call", {operation = "put", workspace_id = saved.workspace_id,
        profile_id = saved.profile_id, expected_revision = saved.revision,
        idempotency_key = state.view.approval_id .. ".profile." .. answer.choice, profile = changed})
    return save_error
end

local function wrapped(text: string, room: integer): {string}
    local lines: {string} = {}
    local remaining = text
    while remaining ~= "" do
        local line = tty.text.cut(remaining, 0, room)
        if line == "" then break end
        lines[#lines + 1] = line
        remaining = remaining:sub(#line + 1)
    end
    return lines
end

function M.draw(width: integer, height: integer, preferences: appearance.Preferences, state: State, requester: string): Frame
    local painter = frame.new(width, height, preferences)
    frame.header(painter, "ACCESS", wire.text(requester, 60))
    local review = model.review(state.view)
    local room = math.floor(math.max(1, width - 4))
    local text: {string} = {review.title}
    if review.access then text[#text + 1] = "Tools: " .. review.access end
    if review.reason then text[#text + 1] = "Reason: " .. review.reason end
    text[#text + 1] = state.saved and ("Profile: " .. wire.text(state.saved.name, 120)) or "This session runs no saved profile."
    local row = 3
    for _, paragraph in ipairs(text) do
        for _, line in ipairs(wrapped(paragraph, room)) do
            if row >= height - 6 then break end
            frame.put(painter, 2, row, line, width - 4, painter.theme.text)
            row = row + 1
        end
    end
    row = row + 1
    for index = 1, #state.form.fields do
        if row >= height - 2 then break end
        local rows = math.floor(math.min(forms.rows(state.form.fields[index]), height - row - 2))
        forms.draw(painter, {x = 2, y = row, width = room, height = rows}, state.form, index)
        row = row + rows
    end
    frame.footer(painter, state.status, "Tab next · Ctrl+S decide · Esc back", nil, {
        {kind = "submit", label = "Decide", enabled = true, primary = true},
        {kind = "cancel", label = "Back", enabled = true}})
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter)}
end

function M.input(state: State, event: tty.TTYEvent, drawn: Frame): string?
    if event.type == "paste" then forms.key(state.form, event); return nil end
    return lease_form.input(state, event, drawn)
end

return M

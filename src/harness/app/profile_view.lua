-- MIT. The Agent profile form: input, confirmations and drawing over the rows
-- fields lists; persistence belongs to profile_form.
-- The folder and thread choices read the workspace catalog's roots and
-- folders and the caller's own threads through the owner calls the state is
-- given; choosing either saves nothing until the profile is saved.
local tty = require("tty")
local appearance = require("appearance")
local frame = require("frame")
local text = require("text")
local text_forms = require("text_forms")
local caller = require("caller")
local folder_picker = require("folder_picker")
local editor = require("editor")
local fields = require("fields")
local forms = require("forms")
local bounds = require("bounds")
local confirmation = require("confirmation")
local M = {}
M.THREADS = "bee.threads.binding:list"
M.THREAD_PAGE = 64
type Object = {[string]: unknown}
type Gesture = "enter" | "space" | "click" | "shortcut"
type Ask = (string, Object) -> caller.Reply
type Driver = fields.Driver
-- A thread row; thread_id nil is the new thread the launch opens.
type ThreadRow = {thread_id: string?, title: string}
type Threads = {items: {ThreadRow}, selected: integer, error: string?}
type State = {fields: fields.State, selected: integer, status: string, confirmation: confirmation.State, ask: Ask,
    browsing: folder_picker.Picker?, threads: Threads?, list_offset: integer}
type Frame = {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?}
-- What Enter carries on with once the person confirms.
local CONFIRMS: {[string]: string} = {["profile.consent"] = "save", ["profile.remove"] = "remove", ["profile.reset_home"] = "reset_home", ["docker.revoke"] = "revoke_docker"}

function M.new(form: forms.Form, ask: Ask, drivers: {Driver}?, origin: Object?): State
    local state: State = {fields = fields.new(form, drivers), selected = 1,
        status = form.migration_diagnostic and "Migration needs repair before launch. Original values are retained." or form.driver_note or "",
        confirmation = confirmation.new({workspace_id = form.workspace_id, origin = origin or {app_id = "bee.harness.app:app", instance_id = form.profile_id}}, ask),
        ask = ask, browsing = nil, threads = nil, list_offset = 0}
    state.confirmation.ask = function(target: string, request: Object): caller.Reply return state.ask(target, request) end
    return state
end
local function docker(form: forms.Form): boolean
    return form.draft.placement ~= nil and form.draft.placement.kind == "docker"
end
-- confirmed asks for the person's confirmation, and accepts it when the same
-- action comes again while it is open.
local function confirmed(state: State, action: string, gesture: Gesture, title: string, question: string, extra: Object?): boolean
    local form = state.fields.form
    local target: Object = {profile_id = form.profile_id, revision = form.revision}
    for name, value in pairs(extra or {}) do target[name] = value end
    if confirmation.matches(state.confirmation, action) then
        local accepted, err = confirmation.accept(state.confirmation, target, gesture)
        state.status = not accepted and (err or "Confirmation is unavailable") or ""
        return accepted
    end
    local opened, err = confirmation.open(state.confirmation, action, target, "inline", title, question)
    state.status = opened and question .. (action == "profile.consent" and "\nEnter confirms; Esc cancels." or " Enter confirms; Esc keeps it.") or err or "Confirmation is unavailable"
    return false
end
-- save takes the typed values into the draft, asks for the person's consent
-- to what the profile may reach, then stores the entered keys.
local function save(state: State, gesture: Gesture): string?
    local form = state.fields.form
    if form.pending then return form.pending end
    local refused = fields.commit(state.fields, true)
    if refused then state.status = refused; return nil end
    local review, review_error = forms.review(form)
    if review_error then state.status = review_error; return nil end
    if review and not confirmed(state, "profile.consent", gesture, "Approve profile permissions", review,
        {configuration = assert(editor.result(form.draft)), reach = review}) then return nil end
    for _, name in ipairs(forms.credential_names(form)) do
        local typed = state.fields.text["key." .. name]
        if typed then
            local reply = state.ask("bee.harness.binding:set_credential", {workspace_id = form.workspace_id, definition_ref = form.draft.definition_ref,
                expected_definition_digest = form.definition_digest, name = name, value = typed.value})
            state.fields.text["key." .. name] = nil
            if not reply.ok then state.status = "Credential could not be stored"; return nil end
            local stored = bounds.object(reply.value)
            form.credential_set = form.credential_set or {}
            form.credential_set[name] = stored ~= nil and stored.present == true
        end
    end
    return "save"
end
function M.action(state: State, action: string, by: Gesture?): string?
    local form = state.fields.form
    local gesture = by or "shortcut"
    if action == "cancel" then
        if confirmation.active(state.confirmation) then
            local canceled, err = confirmation.cancel(state.confirmation)
            state.status = canceled and "" or err or "Withdrawal is unavailable"
            return nil
        end
        return "cancel"
    elseif action == "copy" or action == "reload" then return action
    elseif action == "save" then
        if confirmation.matches(state.confirmation, "profile.remove") then return nil end
        return save(state, gesture)
    elseif action == "remove" then
        if form.revision < 1 or form.pending == "save" then return nil end
        return confirmed(state, "profile.remove", gesture, "Remove this profile?", "Remove this profile?") and "remove" or nil
    elseif form.pending then return nil
    elseif action == "advanced" then state.fields.advanced, state.selected = not state.fields.advanced, 1
    elseif action == "revoke_docker" and docker(form) then
        local ref = editor.placement_ref(form.draft)
        if confirmed(state, "docker.revoke", gesture, "Revoke Docker access?", "Revoke Docker network and gateway access?", {placement_profile_ref = ref}) then
            local reply = state.ask("bee.placement.docker.binding:prepare_environment", {workspace_id = form.workspace_id, placement_profile_ref = ref, revoke = true})
            state.status = reply.ok and "Docker network and gateway access revoked" or reply.error and reply.error.message or "Revocation did not answer"
        end
    elseif action == "reset_home" and form.revision > 0 then
        if confirmed(state, "profile.reset_home", gesture, "Reset agent home?", "Delete this profile's CLI history, sessions and settings?") then
            local reply = state.ask("bee.harness.binding:call", {operation = "reset_home", workspace_id = form.workspace_id,
                profile_id = form.profile_id, expected_revision = form.revision, idempotency_key = form.remove_key .. ":home"})
            if reply.ok then return "reload" end
            state.status = reply.error and reply.error.message or "Agent home reset failed"
        end
    end
    return nil
end

local function load_folders(state: State, picker: folder_picker.Picker)
    local intent = folder_picker.folders_intent(picker)
    if intent then folder_picker.apply_folders(picker, state.ask(intent.target, intent.request)) end
    state.list_offset = 0
end
local function browse(state: State)
    local picker = folder_picker.new()
    local intent = folder_picker.roots_intent()
    folder_picker.apply_roots(picker, state.ask(intent.target, intent.request))
    state.browsing, state.list_offset = picker, 0
end
-- The threads this Agent may write to: its own threads, the ones it belongs to.
local function choose_thread(state: State)
    local items: {ThreadRow} = {{thread_id = nil, title = "New thread"}}
    local reply = state.ask(M.THREADS, {limit = M.THREAD_PAGE})
    local listed: Threads = {items = items, selected = 1, error = nil}
    local value = reply.ok and type(reply.value) == "table" and reply.value or nil
    local threads = value and value.threads
    if not value or type(threads) ~= "table" then
        listed.error = reply.error and text.bound(reply.error.message, 200) or "Threads could not be read"
    else
        for _, raw in ipairs(threads) do
            local row = type(raw) == "table" and raw or nil
            local id = row and row.thread_id
            if type(id) == "string" and id ~= "" and not id:find("%c") then
                local title = row and type(row.title) == "string" and text.bound(row.title, 200) or id
                state.fields.thread_titles[id] = title
                items[#items + 1] = {thread_id = id, title = title}
            end
        end
    end
    local current = state.fields.form.draft.thread
    for index, item in ipairs(items) do
        if current and item.thread_id == current.thread_id then listed.selected = index end
    end
    state.threads, state.list_offset = listed, 0
end
local function key_of(event: tty.TTYEvent): string
    if event.type ~= "key" or event.action ~= "press" then return "" end
    return event.key_type == "esc" and "escape" or event.key == " " and "space" or event.key_type == "backspace2" and "backspace" or event.key_type
end
-- clicked is the hit under a left press.
local function clicked(event: tty.TTYEvent, drawn: Frame): frame.Hit?
    if event.type ~= "mouse" or event.action ~= "press" or event.button ~= "left" then return nil end
    return frame.hit(drawn.hits, math.floor(tonumber(event.x) or 0), math.floor(tonumber(event.y) or 0))
end
local function browse_input(state: State, picker: folder_picker.Picker, event: tty.TTYEvent, drawn: Frame)
    local key = key_of(event)
    local hit = clicked(event, drawn)
    if event.type == "mouse" then
        if hit and hit.kind == "folder" then
            if picker.selected == hit.index then
                if folder_picker.open(picker) then load_folders(state, picker) end
            else folder_picker.select(picker, hit.index) end
        end
        return
    end
    if key == "escape" then state.browsing = nil
    elseif key == "up" or key == "down" then
        if folder_picker.move(picker, key == "up" and -1 or 1) == "page" then load_folders(state, picker) end
    elseif key == "pgdown" then if folder_picker.forward(picker) then load_folders(state, picker) end
    elseif key == "pgup" then if folder_picker.backward(picker) then load_folders(state, picker) end
    elseif key == "enter" then if folder_picker.open(picker) then load_folders(state, picker) end
    elseif key == "backspace" or key == "left" then if folder_picker.up(picker) then load_folders(state, picker) end
    elseif event.type == "key" and event.action == "press" and (event.key == "u" or event.key == "d") and not event.ctrl then
        local root = picker.root
        if event.key == "u" and not root then return end
        local ok, err = editor.set(state.fields.form.draft, "workdir", event.key == "u" and root and {root_ref = root.root_ref, path = picker.path} or nil)
        state.status = ok and "" or (err or "Folder is unavailable")
        state.browsing = nil
    end
end
local function thread_input(state: State, threads: Threads, event: tty.TTYEvent, drawn: Frame)
    local key = key_of(event)
    local chosen: integer? = nil
    local hit = clicked(event, drawn)
    if hit then
        if hit.kind == "thread" then
            if threads.selected == hit.index then chosen = hit.index else threads.selected = hit.index end
        end
    elseif key == "escape" then state.threads = nil
    elseif key == "up" then threads.selected = math.floor(math.max(1, threads.selected - 1))
    elseif key == "down" then threads.selected = math.floor(math.min(#threads.items, threads.selected + 1))
    elseif key == "enter" then chosen = threads.selected end
    if chosen then
        local item = threads.items[chosen]
        if item then
            local ok, err = editor.set(state.fields.form.draft, "thread", item.thread_id and {thread_id = item.thread_id} or nil)
            state.status = ok and "" or (err or "Thread is unavailable")
        end
        state.threads = nil
    end
end
-- type_into applies one key or paste to a text row.
local function type_into(state: State, row: fields.Row, event: tty.TTYEvent): boolean
    if event.type == "paste" and #event.text + #(fields.typed(state.fields, row) or row.value) > row.limit then
        state.status = "Text exceeds " .. tostring(row.limit) .. " bytes"
        return false
    end
    local cleared = event.type == "key" and event.ctrl and event.key == "u"
    if row.lines then
        local area = state.fields.prompt or text_forms.area_new(row.value, row.limit)
        if cleared then text_forms.area_set(area, "") elseif not text_forms.area_key(area, event) then return false end
        state.fields.prompt = area
        return true
    end
    local field = state.fields.text[row.id]
    local current = field or text_forms.text_new(row.value, "", row.limit, row.secret)
    local before = current.value
    if cleared then text_forms.text_set(current, "") elseif not text_forms.text_key(current, event) then return false end
    -- Moving inside a key nobody typed leaves the stored key alone.
    if field or cleared or not row.secret or current.value ~= before then state.fields.text[row.id] = current end
    return current.value ~= before
end
function M.input(state: State, event: tty.TTYEvent, drawn: Frame): string?
    local picker, threads = state.browsing, state.threads
    if picker then browse_input(state, picker, event, drawn); return nil end
    if threads then thread_input(state, threads, event, drawn); return nil end
    local hit = clicked(event, drawn)
    if hit and hit.kind == "field" then state.selected = hit.index; return nil end
    if hit then return M.action(state, hit.kind, "click") end
    if event.type ~= "paste" and (event.type ~= "key" or event.action ~= "press") then return nil end
    local key = key_of(event)
    if key == "escape" then return M.action(state, "cancel") end
    if confirmation.active(state.confirmation) then
        local action = CONFIRMS[confirmation.action(state.confirmation)]
        return key == "enter" and action and M.action(state, action, "enter") or nil
    end
    if event.type == "key" and event.ctrl then
        local action = ({r = "revoke_docker", p = "advanced", s = "save", d = "remove"} :: {[string]: string})[event.key]
        if action then return M.action(state, action) end
    end
    local rows = fields.rows(state.fields)
    if key == "tab" or key == "backtab" or (not rows[state.selected] or not rows[state.selected].lines) and (key == "down" or key == "up") then
        local delta = (key == "up" or key == "backtab" or (key == "tab" and event.shift)) and -1 or 1
        state.selected = math.floor(((state.selected - 1 + delta) % #rows) + 1)
        return nil
    end
    local row = rows[state.selected]
    if not row or state.fields.form.pending then return nil end
    if row.kind == "text" then
        if key == "enter" and not row.lines then
            if row.enter then
                local typed = fields.typed(state.fields, row) or row.value
                state.fields.text[row.id] = nil
                state.status = row.enter(typed) or ""
            else state.selected = state.selected % #rows + 1 end
        elseif type_into(state, row, event) then
            state.status = row.edit and row.edit(fields.typed(state.fields, row) or "") or ""
        end
    elseif row.kind == "open" and (key == "enter" or key == "space") then
        if row.id == "workdir" then browse(state)
        elseif row.id == "thread" then choose_thread(state)
        elseif save(state, "shortcut") == "save" then
            local refreshed, err = forms.refresh(state.fields.form)
            if refreshed then fields.adopt(state.fields, refreshed) end
            state.status = not refreshed and (err or "Runtime options are unavailable") or ""
        end
    elseif row.press and (key == "enter" or key == "space" or key == "left" or key == "right") then
        state.status = row.press(key == "left" and -1 or 1) or ""
        if state.fields.driver_choice then return "driver" end
    end
    return nil
end

local HINTS = frame.hints({{key = "Tab", verb = "fields"}, {key = "Ctrl+S", verb = "save"},
    {key = "Ctrl+P", verb = "Advanced"}, {key = "Esc", verb = "cancel"}})
local function done(painter: frame.Painter): Frame
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter)}
end
local FOLDER_HINTS = frame.hints({{key = "Enter", verb = "open"}, {key = "⌫", verb = "up"}, {key = "U", verb = "use this folder"},
    {key = "D", verb = "definition folder"}, {key = "Esc", verb = "back"}})
local THREAD_HINTS = frame.hints({{key = "Enter", verb = "choose"}, {key = "Esc", verb = "back"}})
local function draw_folders(painter: frame.Painter, state: State, picker: folder_picker.Picker): Frame
    local layout = frame.layout(painter, false, false)
    local location = folder_picker.location(picker)
    frame.header(painter, "AGENT FOLDER")
    local work = layout.work
    if work.height >= 1 then
        local held = picker.held and " · a workspace" or ""
        frame.put(painter, work.x, work.y, (location ~= "" and location or "Choose a root") .. held, work.width, painter.theme.text)
    end
    local body: frame.Rect = {x = work.x, y = work.y + 2, width = work.width, height = math.floor(math.max(0, work.height - 2))}
    local window = folder_picker.draw(painter, body, picker, state.list_offset, "U use this folder")
    state.list_offset = window.offset
    frame.footer(painter, text.bound(state.status, 4096), FOLDER_HINTS)
    return done(painter)
end
local function draw_threads(painter: frame.Painter, state: State, threads: Threads): Frame
    local layout = frame.layout(painter, false, false)
    frame.header(painter, "AGENT THREAD", "New or one of this Agent's threads")
    local work = layout.work
    local cells: {{string}} = {}
    for index, item in ipairs(threads.items) do cells[index] = {item.title} end
    if work.height >= 1 then
        local window = frame.table(painter, work.y, work.y + work.height - 1, {columns = {{title = "Thread", width = 0}}, cells = cells,
            kind = "thread", selected = threads.selected, offset = state.list_offset, focused = true, area = work})
        state.list_offset = window.offset
    end
    frame.footer(painter, text.bound(threads.error or state.status, 4096), THREAD_HINTS)
    return {rows = frame.rows(painter), hits = painter.hits, controls = frame.controls(painter)}
end
-- shown is a row as it reads: its label, then what was typed into it with the
-- cursor where the row is selected, or what stands there without it.
local function shown(state: State, row: fields.Row, selected: boolean): string
    if row.kind ~= "text" then return row.label end
    local typed = fields.typed(state.fields, row)
    local value = typed or row.value
    if row.secret then value = typed == nil and "" or typed == "" and "will be cleared on save" or "********"
    elseif selected then
        local field = row.lines and state.fields.prompt or state.fields.text[row.id]
        local cursor = field and field.cursor or #value
        value = value:sub(1, cursor) .. "▏" .. value:sub(cursor + 1)
    end
    if value == "" or value == "▏" and row.shown then value = row.shown or "" end
    return row.label .. ": " .. value:gsub("\r?\n", " ↵ ") .. (row.note or "")
end
function M.draw(width: integer, height: integer, preferences: appearance.Preferences, state: State): Frame
    local painter = frame.new(width, height, preferences)
    local picker, threads, form = state.browsing, state.threads, state.fields.form
    if picker then return draw_folders(painter, state, picker) end
    if threads then return draw_threads(painter, state, threads) end
    if confirmation.matches(state.confirmation, "profile.consent") then
        frame.header(painter, "APPROVE PROFILE PERMISSIONS", "Person consent")
        local row = 3
        for line in state.status:gmatch("[^\n]+") do
            frame.line(painter, row, line, painter.theme.text)
            row = row + 1
        end
        frame.footer(painter, "", "Enter approve · Esc cancel", nil, {
            {kind = "save", key = "Enter", label = "Approve and save", enabled = true, primary = true},
            {kind = "cancel", key = "Esc", label = "Cancel", enabled = true}})
        return done(painter)
    end
    frame.header(painter, form.revision > 0 and "EDIT AGENT PROFILE" or "NEW AGENT PROFILE", state.fields.advanced and "Advanced" or "Name · agent settings")
    local rows = fields.rows(state.fields)
    local window = frame.window(#rows, math.floor(math.max(0, height - 7)), state.selected, 0)
    for slot = 1, window.capacity do
        local index = window.offset + slot
        local row = rows[index]
        if not row then break end
        frame.row(painter, slot + 2, text.bound(shown(state, row, index == state.selected), 4096), index == state.selected, "field", index, "")
    end
    frame.line(painter, height - 3, form.pending and "Request submitted. Retry uses the same values." or "Saving does not launch. Ctrl+P toggles advanced.", painter.theme.muted)
    local removing, idle = confirmation.matches(state.confirmation, "profile.remove"), not form.pending
    local buttons: {frame.Button} = {{kind = "save", key = "Ctrl+S", label = "Save", enabled = not removing and form.pending ~= "remove", primary = true}}
    local function button(kind: string, key: string, label: string, enabled: boolean, primary: boolean?)
        buttons[#buttons + 1] = {kind = kind, key = key, label = label, enabled = enabled, primary = primary}
    end
    if state.fields.advanced and docker(form) then button("revoke_docker", "Ctrl+R", "Revoke Docker access", idle) end
    if form.revision > 0 and docker(form) then button("reset_home", "", "Reset agent home", idle) end
    if form.revision > 0 then button("remove", "Ctrl+D", removing and "Confirm" or "Remove", form.pending ~= "save", removing) end
    button("cancel", "Esc", "Cancel", true)
    button("advanced", "Ctrl+P", state.fields.advanced and "Basic fields" or "Advanced", idle)
    if form.conflict then
        button("copy", "", "Save copy", true)
        button("reload", "", "Reload", true)
    end
    if state.status ~= "" and height >= 7 then frame.line(painter, height - 2, text.bound(state.status, 4096), painter.theme.text) end
    frame.footer(painter, "", HINTS, nil, height >= 3 and buttons or {})
    return done(painter)
end
return M

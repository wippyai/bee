-- MIT. The Agent window's selection phase, before any native child exists.
-- It owns the same broker terminal throughout selection and execution.
local tty = require("tty")
local process = require("process")
local channel = require("channel")
local time = require("time")
local uuid = require("uuid")
local funcs = require("funcs")
local events = require("events")
local seam = require("seam")
local bounds = require("bounds")
local canonical = require("canonical")
local client = require("client")
local caller = require("caller")
local appearance = require("appearance")
local sessions = require("sessions")
local agents = require("agents")
local directory_reader = require("directory")
local view = require("view")
local session_view = require("session_view")
local message_draft = require("message_draft")
local directory_view = require("directory_view")
local allowance_form = require("allowance_form")
local sessions_protocol = require("sessions_protocol")
local frame = require("frame")
local forms = require("forms")
local fields = require("fields")
local profile_view = require("profile_view")
local spawn_form = require("spawn_form")
local confirmation = require("confirmation")
local terminal_view = require("terminal_view")
local text = require("text")
local restore_view = require("restore_view")
local M = {}
type Channel = channel.Channel
type Object = {[string]: unknown}
type Snapshot = sessions_protocol.SessionSnapshot
-- capacity is how many rows a list has room for.
type Shown = {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?, capacity: integer?}
-- What a finished read shows; it returns the status that goes with it.
type Show = () -> string?
-- The form's owner calls run as this Agent's own actor.
local function ask(target: string, request: Object): caller.Reply
    local raw, err = funcs.call(target, request)
    if err then return caller.unknown() end
    return caller.decode(raw) or caller.unknown()
end
-- What a key asks for in each screen; a button or a row menu asks for the
-- same things by the same names.
local SESSION_KEYS: {[string]: string} = {["ctrl+d"] = "details", ["ctrl+x"] = "close_session", ["ctrl+r"] = "remove_session", ["ctrl+e"] = "rename_session", ["ctrl+k"] = "stop_work", esc = "back"}
local LIST_KEYS: {[string]: string} = {n = "new_session", p = "profiles", x = "close_listed", d = "remove_listed", e = "rename_listed", m = "mcp_clients", a = "allowances",
    c = "closed", w = "workspace", r = "refresh", up = "up", down = "down", enter = "open", esc = "finish", ["ctrl+d"] = "details_listed"}
local CATALOG_KEYS: {[string]: string} = {["/"] = "search", ["ctrl+s"] = "sort", u = "unavailable", r = "refresh", s = "setup", e = "edit", n = "new", up = "up", down = "down",
    enter = "choose", esc = "close"}
local PROGRESS = {close = "Closing session…", remove = "Deleting session…", rename = "Renaming session…"}
local function key(): string return assert(uuid.v7()) end
local function within(index: integer, count: integer): integer return math.floor(math.min(math.max(1, index), count)) end

function M.run(launch: client.Launch, input: tty.EventChannel, lifecycle: Channel<process.Event>,
    closes: Channel<process.Message>): (nil, string?)
    local states = assert(process.listen(appearance.TOPIC, {message = true}))
    local navigation = assert(process.listen("bee.app.navigate", {message = true}))
    local peers = assert(events.subscribe("bee.sessions.peers"))
    local attention = assert(events.subscribe("bee.attention"))
    local peers_changed, attention_changed = peers:channel(), attention:channel()
    local output = assert(tty.surface())
    local width, height = tty.screen_size()
    local preferences = launch.appearance
    local review = confirmation.new({workspace_id = launch.workspace_id, origin = {app_id = launch.definition_id, instance_id = launch.instance_id, attempt_id = launch.execution_id}})
    local menu, clicks = frame.menu(), frame.clicks()
    local shown: Shown = {rows = {}, hits = {}}
    local dirty, announced = true, false
    -- ending is set once the window ends, with the reason when it failed.
    local ending: {error: string?}? = nil
    -- Work off the input loop hands back what the loop does with its result.
    local running = true
    local results = channel.new(1)
    local function later(work: () -> (() -> ()))
        coroutine.spawn(function()
            local apply = work()
            if running then results:send(apply) end
        end)
    end
    -- The screens over the lists, innermost first. launching is the agent a
    -- new session opens for, shown until its terminal attaches.
    local starting: {form: spawn_form.State, entry: agents.Entry}? = nil
    local allowances: allowance_form.State? = nil
    local editing: profile_view.State? = nil
    local conversation: agents.Conversation? = nil
    local details: {entry: Snapshot, access: {string}?, profile: string?}? = nil
    local launching: string? = nil
    -- The sessions list, or the catalog of agents while it is open. applied
    -- stays in the status line until the next key.
    local directory: {Snapshot} = {}
    local waits: agents.Waits = {}
    local workspace_names: {[string]: agents.Workspace} = {}
    local filtered, show_closed = false, false
    local catalog_open, searching, show_unavailable = false, false, false
    local catalog: agents.Listing = {items = {}, unavailable = 0, notes = {}}
    local listed = catalog
    local query = ""
    local sort: agents.Order = "name"
    local selected: integer = 0
    local status, applied = "Loading sessions…", ""
    local attachment_error: string? = nil
    local load_serial, loading, reload_pending = 0, false, false
    local barrier: string? = nil
    -- The open session: its draft, the work queued on it, and the sidebar
    -- session a right click selected while it stays open.
    local draft = message_draft.new(sessions_protocol.MAX_INPUT_BYTES, true)
    local remembered: {[string]: agents.Conversation} = {}
    local opening, session_busy, refresh_pending = false, false, false
    local removed: agents.Conversation? = nil
    local queued_tasks: {(agents.Conversation) -> ()} = {}
    local queued_text: string? = nil
    local sidebar_mark: string? = nil
    local open_key, open_target = "", ""
    -- renaming is the session whose name the person is typing; asked is what
    -- Enter does once a question is confirmed, for the target it names.
    local renaming: {entry: Snapshot, listed: boolean, name: message_draft.Draft}? = nil
    local asked: {prompt: string, target: () -> Object?, run: (Object) -> ()}? = nil

    local function titled(driver: string?, title: string) client.title(launch, text.bound(agents.label(driver, title), 76)) end
    local function row_of(rows: {Snapshot}, entry: Snapshot): integer?
        for index, row in ipairs(rows) do if row.session == entry.session and row.node == entry.node then return index end end
        return nil
    end
    -- show_rows replaces the listed sessions; the selection stays on the
    -- session it was on wherever that session moves.
    local function show_rows(rows: {Snapshot})
        local chosen = directory[selected]
        directory, selected = rows, chosen and row_of(rows, chosen) or within(selected, #rows)
    end
    -- show_catalog lists the agents the search shows, selection kept.
    local function show_catalog()
        local chosen = listed.items[selected]
        listed = agents.visible_profiles(catalog, show_unavailable, query, sort)
        for index, entry in ipairs(listed.items) do if chosen and entry.ref == chosen.ref then selected = index end end
        selected = within(selected, #listed.items)
        dirty = true
    end
    local function read_waits(rows: {Snapshot}): (agents.Waits, string?)
        local refs: {string} = {}
        for _, row in ipairs(rows) do
            if not row.node and row.lifecycle ~= "closed" then refs[#refs + 1] = row.session end
        end
        local found, err = agents.waits(refs)
        return found and found.waits or {}, err
    end
    -- sessions_read reads the sessions and the workspaces they live in. With
    -- local_only the other bees' rows stay as they are shown.
    local function sessions_read(local_only: boolean?): (integer) -> Show
        local workspace_filter, closed_requested = filtered and launch.workspace_id or nil, show_closed
        local kept: {Snapshot}? = nil
        if local_only then
            kept = {}
            for _, row in ipairs(directory) do if row.node then kept[#kept + 1] = row end end
        end
        return function(serial: integer): Show
            local function showing(rows: {Snapshot}, names: {[string]: agents.Workspace}): (() -> (), string?)
                local found, unread = read_waits(rows)
                return function()
                    if catalog_open then directory = rows else show_rows(rows) end
                    waits, workspace_names = found, names
                end, unread
            end
            local rows, names, failure = directory_reader.load({
                directory = function(node: string?, workspace: string?, closed: boolean)
                    return agents.directory(sessions.client(node and {node = node} or nil), workspace, closed)
                end,
                peers = function() return funcs.call("bee.threads.sessions.binding:peers", {}) end,
                workspace = function(id: string) return agents.workspace(id, ask) end,
            }, launch.workspace_id, workspace_filter, closed_requested, function(read_rows, read_names)
                local show = showing(read_rows, read_names)
                if running then results:send(function()
                    if serial ~= load_serial or catalog_open then return end
                    show()
                    status, dirty = applied ~= "" and applied or "Reading other bees…", true
                end) end
            end, kept)
            local show, unread = showing(rows, names)
            return function(): string?
                show()
                local current = conversation
                if current and current.node then
                    current.peer_scope = nil
                    for _, row in ipairs(rows) do if row.session == current.session:ref() and row.node == current.node then current.peer_scope = row.peer_scope end end
                    current.read_only = current.peer_scope == nil or current.peer_scope == "list"
                end
                return failure or unread
            end
        end
    end
    local function catalog_read(_serial: integer): Show
        local found, failure = agents.list(sessions.client(), true)
        return function(): string?
            if found then catalog = found end
            if catalog_open then show_catalog() end
            return failure
        end
    end
    local load: (boolean?) -> ()
    -- read shows what work finds; a read started later supersedes it.
    local function read(message: string, work: (integer) -> Show)
        load_serial = load_serial + 1
        local serial = load_serial
        loading, status, dirty = true, message, true
        later(function(): () -> ()
            local show = work(serial)
            return function()
                if serial ~= load_serial then return end
                loading, dirty = false, true
                status = show() or attachment_error or (applied ~= "" and applied) or (catalog_open and catalog.notes[1]) or ""
                if reload_pending then reload_pending = false; load() end
            end
        end)
    end
    load = function(local_only: boolean?)
        if loading then reload_pending = true; return end
        local held = applied ~= "" and applied
        if not catalog_open then read(held or "Loading sessions…", sessions_read(local_only)); return end
        show_catalog()
        read(held or #catalog.items > 0 and "Refreshing profiles…" or "Loading profiles…", catalog_read)
    end
    local function show_list(profiles: boolean)
        catalog_open = profiles
        if profiles then selected = 0 end
        client.title(launch, "Agents")
        load()
    end

    -- start_task runs one piece of work on the open session after those
    -- queued before it.
    local function refresh(current: agents.Conversation) agents.refresh(current) end
    local leave_session: () -> ()
    local function start_task(task: (agents.Conversation) -> ())
        local current = conversation
        if not current or opening then return end
        if session_busy then queued_tasks[#queued_tasks + 1] = task; return end
        session_busy, dirty = true, true
        later(function(): () -> ()
            local ok, task_error = pcall(task, current)
            return function()
                if conversation ~= current then return end
                session_busy, dirty = false, true
                if removed == current then leave_session(); return end
                local snapshot: Snapshot = current.session.snapshot
                snapshot.node, snapshot.peer_scope = current.node, current.peer_scope
                local at = row_of(directory, snapshot)
                if at then directory[at] = snapshot end
                titled(snapshot.provider, snapshot.title)
                if not ok then status = "Session operation failed: " .. tostring(task_error) end
                local next_task = refresh_pending and refresh or table.remove(queued_tasks, 1)
                refresh_pending = false
                if next_task then start_task(next_task) end
            end
        end)
    end
    leave_session = function()
        client.review(launch, nil)
        conversation, status, session_busy, refresh_pending = nil, "", false, false
        message_draft.clear(draft)
        queued_tasks, queued_text = {}, nil
        show_list(false)
    end
    -- begin opens one session away from the input loop.
    local function begin(message: string, work: () -> (agents.Conversation?, string?))
        if opening then return end
        opening, status, dirty = true, message, true
        later(function(): () -> ()
            local opened, err = work()
            return function()
                opening, dirty = false, true
                if not opened then
                    if launching then client.title(launch, "Agents") end
                    launching, status = nil, err or "Agent session did not open"
                    return
                end
                launching = nil
                local snapshot = opened.session.snapshot
                titled(snapshot.provider, snapshot.title)
                if snapshot.terminal == true and not opened.node then
                    output:close()
                    local closing, view_error = terminal_view.run(launch, snapshot.session, input, lifecycle, closes)
                    if closing then ending = {error = view_error}; return end
                    output = assert(tty.surface())
                    attachment_error = view_error
                    leave_session()
                    status = view_error or ""
                    return
                end
                open_target, status, session_busy = "", "", false
                message_draft.clear(draft)
                conversation, remembered[snapshot.session] = opened, opened
                snapshot.node, snapshot.peer_scope = opened.node, opened.peer_scope
                directory[row_of(directory, snapshot) or #directory + 1] = snapshot
            end
        end)
    end
    local function open_session(ref: string, node: string?, scope: string?)
        begin("Opening session…", function(): (agents.Conversation?, string?)
            local opened, err = agents.resume(sessions.client({node = node}), ref, node, scope)
            local saved = remembered[ref]
            if not opened or not saved then return opened, err end
            opened.turns, opened.thread_cursor = saved.turns, saved.thread_cursor
            opened.unsent = saved.unsent
            return opened, nil
        end)
    end
    local function open_listed()
        local entry = directory[selected]
        if entry then open_session(entry.session, entry.node, entry.peer_scope) end
    end
    local function start_again()
        local current = conversation
        if not current or not current.session.snapshot.definition then return end
        local operation = key()
        begin("Opening new session…", function(): (agents.Conversation?, string?) return agents.reopen(sessions.client(), current.session.snapshot, operation) end)
    end
    local function submit()
        if conversation and conversation.session.snapshot.lifecycle ~= "active" then status = "This session is closed to new work. Esc returns to Sessions."; return end
        local message = message_draft.text(draft)
        if message == "" or queued_text == message then return end
        queued_text = message
        start_task(function(current: agents.Conversation)
            queued_text = nil
            if agents.submit(current, message, key) then
                if message_draft.text(draft) == message then message_draft.clear(draft) end
                agents.refresh(current)
            end
        end)
    end

    local function subject(of_list: boolean): Snapshot?
        if of_list then return directory[selected] end
        return conversation and conversation.session.snapshot
    end
    -- control closes, removes or renames the listed or the open session. The
    -- list is read again after it; the open session keeps its key, so a
    -- retry resolves the same operation.
    local function control(verb: agents.Verb, of_list: boolean, entry: Snapshot?, name: string?)
        if not of_list then
            start_task(function(current: agents.Conversation)
                if not agents.controls(current.node, current.peer_scope) then current.notice = agents.UNCONTROLLED; return end
                local keys = current.keys or {}
                current.keys, keys[verb] = keys, verb ~= "rename" and keys[verb] or key()
                local refused = agents.control(sessions.client({node = current.node}), verb, current.session.snapshot, keys[verb], name)
                current.notice = refused or ""
                if refused then return end
                if verb == "remove" then removed = current else agents.refresh(current) end
            end)
        elseif not entry then status = "Session is unavailable"
        elseif not agents.controls(entry.node, entry.peer_scope) then status = agents.UNCONTROLLED
        else
            local list = sessions_read()
            read(PROGRESS[verb], function(serial: integer): Show
                local refused = agents.control(sessions.client({node = entry.node}), verb, entry, key(), name)
                local show = list(serial)
                return function(): string? return refused or show() end
            end)
        end
    end
    -- question asks before run does something to a session.
    local function question(action: string, of_list: boolean, title: string, prompt: string, run: (Object) -> ())
        local function target(): Object?
            local entry = subject(of_list)
            return entry and {session = entry.session, incarnation = entry.incarnation, node = entry.node,
                work_id = action == "stop" and conversation and agents.current_work(conversation) or nil}
        end
        local wanted = target()
        if not wanted then return end
        local opened, err = confirmation.open(review, action, wanted, "inline", title, prompt)
        asked = {prompt = prompt, target = target, run = run}
        if not opened then status = err or "Confirmation is unavailable" end
    end
    -- answer does what the person was asked, or withdraws the question.
    local function answer(agreed: boolean)
        local current = asked
        local target = agreed and current and current.target()
        if not agreed or not current or not target then
            confirmation.cancel(review)
            status = agreed and "Session is unavailable" or ""
            return
        end
        local accepted, err = confirmation.accept(review, target, "enter")
        status = not accepted and (err or "Confirmation failed") or ""
        if accepted then current.run(target) end
    end
    local function ask_close(of_list: boolean)
        local entry = subject(of_list)
        if of_list and (not entry or entry.lifecycle == "closed" or entry.lifecycle == "closing") then return end
        question(of_list and "close_listed" or "close", of_list, "Close session?", of_list and entry and "Close " .. entry.title .. "? Accepted work finishes first. Enter confirms · Esc keeps it"
            or "Close session? Accepted work finishes; new work is refused. Enter confirms · Esc keeps it", function() control("close", of_list, subject(of_list)) end)
    end
    local function ask_remove(of_list: boolean)
        local entry = subject(of_list)
        if not entry then return end
        question(of_list and "remove_listed" or "remove", of_list, "Delete session?", agents.removal_message(entry.title, entry.lifecycle, entry.thread_shared == true),
            function() control("remove", of_list, subject(of_list)) end)
    end
    -- rename opens the name line for a session, holding its explicit name; an
    -- automatic title starts the line empty.
    local function rename(of_list: boolean)
        local entry = subject(of_list)
        if not entry then return end
        if not agents.controls(entry.node, entry.peer_scope) then status = agents.UNCONTROLLED; return end
        renaming = {entry = entry, listed = of_list, name = message_draft.new(sessions_protocol.MAX_NAME_BYTES, false, entry.name)}
    end
    -- facts are a session's access on other bees and the profile it started
    -- from, which this bee knows only of its own sessions.
    local function facts(entry: Snapshot, node: string?): ({string}?, string?)
        if node then return nil, nil end
        return allowance_form.agent_access(launch.workspace_id, entry.session), forms.profile_line(launch.workspace_id, entry.saved_profile)
    end

    -- choose opens the start form of the selected agent, or says what it
    -- needs before it can run.
    local function choose()
        local entry = listed.items[selected]
        if not entry or shown.capacity == 0 then return end
        if not entry.ready then status = "Setup: " .. entry.reason .. ". Install or sign in with the provider, then R refresh."; return end
        if entry.needs_setup then status = "Approve configuration setup in Needs you; this launch continues after approval." end
        starting = {form = spawn_form.new(agents.label(entry.driver, entry.title)), entry = entry}
    end
    -- start opens a session of the agent; the same start again keeps its key.
    local function start(entry: agents.Entry, options: unknown)
        if opening then return end
        local target = entry.kind .. ":" .. entry.ref .. ":" .. tostring(entry.revision) .. ":" .. assert(canonical.encode(options))
        if open_target ~= target then open_key, open_target = key(), target end
        local operation = open_key
        launching = agents.label(entry.driver, entry.title)
        titled(entry.driver, entry.title)
        begin("Opening session…", function(): (agents.Conversation?, string?)
            if entry.kind ~= "profile" then return agents.open(sessions.client(), entry.ref, nil, operation, launch.workspace_id, options) end
            local revision = entry.revision or 0
            local saved, saved_error = forms.saved(launch.workspace_id, entry.ref, revision)
            if not saved then return nil, saved_error end
            return agents.open(sessions.client(), saved.definition_ref, {id = entry.ref, revision = revision}, operation, launch.workspace_id, options)
        end)
    end
    local function show_form(form: forms.Form) editing = profile_view.new(form, ask, agents.profile_drivers(catalog), review.context.origin) end
    local function edit(duplicate: boolean)
        local entry = listed.items[selected]
        if entry and (not duplicate or entry.ready or entry.status == "unconfigured") then
            local saved = entry.kind == "profile"
            local form, err = forms.load(launch.workspace_id, {title = entry.title, definition_ref = not saved and entry.ref or nil,
                saved_profile_id = saved and entry.ref or nil, saved_profile_revision = saved and entry.revision or nil}, duplicate)
            if form then show_form(form) else status = err or "Profile could not be opened" end
        elseif duplicate then status = "Choose an installed driver for a new profile" end
    end
    local function move(step: integer)
        selected = selected > 0 and within(selected + step, catalog_open and #listed.items or #directory) or selected
    end

    -- What each key, button and row action does, by the name they ask with.
    local ACTIONS: {[string]: () -> ()} = {
        up = function() move(-1) end, down = function() move(1) end, refresh = function() load() end,
        finish = function() ending = {} end, new_session = function() show_list(true) end, profiles = function() show_list(true) end,
        closed = function() show_closed = not show_closed; load() end, workspace = function() filtered = not filtered; load() end,
        allowances = function() allowances = allowance_form.new(launch.workspace_id) end, mcp_clients = function() client.navigate(launch, "bee.gateway.app:app", {}) end,
        close_listed = function() ask_close(true) end, remove_listed = function() ask_remove(true) end, rename_listed = function() rename(true) end,
        details_listed = function()
            local entry = directory[selected]
            if not entry then return end
            local access, profile = facts(entry, entry.node)
            details = {entry = entry, access = access, profile = profile}
        end,
        details = function()
            local current = conversation
            if not current then return end
            current.details = not current.details
            if current.details then current.access, current.profile = facts(current.session.snapshot, current.node) end
        end,
        back = function() leave_session() end, send = submit, new_from_session = start_again,
        close_session = function() ask_close(false) end, remove_session = function() ask_remove(false) end, rename_session = function() rename(false) end,
        stop_work = function()
            question("stop", false, "Stop current work?", "Stop current work? Session stays available. Enter confirms · Esc keeps it", function(target: Object)
                start_task(function(current: agents.Conversation) agents.stop(current, key, bounds.id(target.work_id)) end)
            end)
        end,
        close = function() show_list(false) end, search = function() searching = true end,
        sort = function() sort = sort == "name" and "driver" or "name"; show_catalog() end,
        unavailable = function() show_unavailable = not show_unavailable; show_catalog() end,
        choose = choose,
        setup = function()
            local entry = listed.items[selected]
            if entry and (entry.needs_setup or not entry.ready) then choose() end
        end,
        edit = function() edit(false) end, new = function() edit(true) end,
    }
    ACTIONS.open = function() if catalog_open then choose() else open_listed() end end

    local function draw(): Shown
        if starting then return spawn_form.draw(width, height, preferences, starting.form) end
        if allowances then return allowance_form.draw(width, height, preferences, allowances) end
        if editing then return profile_view.draw(width, height, preferences, editing) end
        local line = renaming and agents.rename_message(renaming.entry.title, message_draft.line(renaming.name, sessions_protocol.MAX_NAME_BYTES))
            or confirmation.active(review) and asked and asked.prompt or status
        if conversation then
            client.review(launch, conversation.review)
            return session_view.draw(width, height, preferences, conversation, draft, line, directory, sidebar_mark, waits)
        elseif not catalog_open and details then return directory_view.details(width, height, preferences, details.entry, details.access, details.profile, waits[details.entry.session])
        elseif not catalog_open then return directory_view.draw(width, height, preferences, directory, selected, line, filtered, workspace_names, show_closed, waits)
        elseif launching then return restore_view.draw(width, height, preferences, status, "Starting Agent", "Esc back") end
        return view.draw(width, height, preferences, listed, selected, status, opening, show_unavailable, query, sort, searching)
    end
    local function allowance_input(form: allowance_form.State, data: tty.TTYEvent)
        local action = allowance_form.input(form, data, shown)
        if action == "cancel" then allowances = nil; load() end
        if action ~= "submit" then return end
        local intent, err = allowance_form.intent(form)
        if not intent then form.status = err or "Invalid allowance"; return end
        local raw, call_error = funcs.call(intent.target, intent.request)
        local reply = bounds.object(raw)
        if call_error or not reply or reply.ok ~= true then form.status = tostring(call_error or (reply and reply.error) or "Allowance did not apply"); return end
        allowances, applied = nil, allowance_form.confirmation(form)
        load()
    end
    local function edit_input(state: profile_view.State, data: tty.TTYEvent)
        local action = profile_view.input(state, data, shown)
        local form, choice = state.fields.form, state.fields.driver_choice
        local ok: boolean, next_form: forms.Form?, err: string? = false, nil, nil
        if not action then return
        elseif action == "cancel" then editing = nil; return
        elseif action == "driver" and choice then
            err = fields.commit(state.fields, false)
            if not err then next_form, err = forms.change_driver(form, choice) end
            state.fields.driver_choice = nil
        elseif action == "reload" then next_form, err = forms.reload(form)
        elseif action == "remove" then ok, err = forms.remove(form)
        else
            if action == "copy" then ok, err = forms.copy(form) else ok = true end
            if ok then ok, err = forms.save(form) end
        end
        if next_form then
            show_form(next_form)
            if editing and action == "driver" then editing.fields.advanced, editing.selected = state.fields.advanced, state.selected end
        elseif ok then editing = nil; load()
        else state.status = err or "Profile operation failed" end
    end
    local function rename_input(data: tty.TTYEvent)
        local target, pressed = renaming, frame.pressed(data)
        if not target then return end
        if pressed == "esc" or pressed == "enter" then renaming = nil end
        if pressed == "enter" then
            control("rename", target.listed, directory[row_of(directory, target.entry) or 0], message_draft.text(target.name))
        elseif pressed ~= "esc" then
            local _, refused = message_draft.edit(target.name, data)
            status = refused or status
        end
    end
    local function session_input(current: agents.Conversation, data: tty.TTYEvent)
        if message_draft.preview_input(draft, data) then return end
        local pressed, hit = frame.pressed(data), frame.clicked(data, shown.hits)
        local kind = hit and hit.kind or SESSION_KEYS[pressed]
        local row = hit and kind ~= "log" and directory[hit.index]
        if row and hit then selected = hit.index end
        if pressed == "enter" then
            if current.session.snapshot.lifecycle == "closed" then start_again() elseif not message_draft.open(draft) then submit() end
        elseif row and kind == "sidebar_select" then sidebar_mark = row.session
        elseif row and (kind == "sidebar_session" or kind == "open") then
            if not session_busy then sidebar_mark = nil; open_listed() end
        elseif kind and ACTIONS[kind] then ACTIONS[kind]()
        elseif not hit and not current.read_only then
            local _, refused = message_draft.edit(draft, data)
            status = refused or status
        end
    end
    local function list_input(data: tty.TTYEvent)
        local hit = frame.clicked(data, shown.hits)
        local kind = hit and hit.kind or (catalog_open and CATALOG_KEYS or LIST_KEYS)[frame.pressed(data)] or ""
        if data.type == "mouse" and data.action == "wheel" then kind = (data.button == "wheel_up" or data.button == "up") and "up" or "down" end
        if opening and catalog_open and not bounds.member(kind, {"close", "search", "sort"}) then return end
        if hit and hit.index > 0 then selected = hit.index end
        if hit and (kind == "session" or kind == "choice") then
            if frame.double_click(clicks, kind, hit.index, time.now():unix_nano() // 1000000) then ACTIONS.open() end
        elseif ACTIONS[kind] then ACTIONS[kind]() end
    end
    local function search_input(data: tty.TTYEvent)
        local pressed = frame.pressed(data)
        if pressed == "esc" or pressed == "enter" then searching = false
        elseif pressed == "backspace" then query = query:gsub("[%z\1-\127\194-\244][\128-\191]*$", ""); show_catalog()
        elseif data.type == "key" and pressed ~= "" and not data.ctrl and bounds.member(data.key_type, {"char", "rune", "runes"}) and #query + #data.key <= 256 then
            query = query .. data.key
            show_catalog()
        end
    end
    local function screen_input(data: tty.TTYEvent)
        local pressed = frame.pressed(data)
        if applied ~= "" and data.type == "key" and data.action == "press" then applied, status = "", "" end
        if data.type == "close" then ending = {}
        elseif data.type == "start" or data.type == "resize" then width, height = data.width, data.height
        elseif starting then
            local form, entry = starting.form, starting.entry
            local action = spawn_form.input(form, data, shown)
            if action then starting = nil end
            local options = action == "open" and spawn_form.value(form)
            if options then start(entry, options) end
        elseif allowances then allowance_input(allowances, data)
        elseif editing then edit_input(editing, data)
        elseif renaming and not catalog_open then rename_input(data)
        elseif confirmation.active(review) and not catalog_open and (pressed == "enter" or pressed == "esc") then answer(pressed == "enter")
        elseif conversation then session_input(conversation, data)
        elseif details and not catalog_open then
            if data.type == "mouse" and data.action == "press" and data.button == "left" or bounds.member(pressed, {"esc", "enter", "ctrl+d"}) then details = nil end
        elseif catalog_open and searching and data.type == "key" then search_input(data)
        else list_input(data) end
    end

    if launch.arguments[1] == "--session" then
        local target = sessions_protocol.ref("session", launch.arguments[2])
        if target then open_session(target) else applied = "Invalid session target" end
    end
    load()
    while not ending do
        if dirty then
            shown = draw()
            frame.render(shown, menu, preferences)
            assert(output:present(shown.rows, {cursor = {x = 1, y = 1, visible = false}}))
            if not announced then client.ready(launch, {negotiate_close = true}); announced = true end
            dirty = false
        end
        seam.call("bee.harness.app.picker.waiting", {barrier = barrier, loading = loading, busy = session_busy})
        local event = channel.select({input:case_receive(), lifecycle:case_receive(), closes:case_receive(), states:case_receive(), navigation:case_receive(),
            results:case_receive(), peers_changed:case_receive(), attention_changed:case_receive()})
        if not event.ok then break end
        if event.channel == lifecycle then
            if event.value.kind == process.event.CANCEL then ending = {} end
        elseif event.channel == closes then
            local close = client.close_request(launch, tostring(event.value:from()), event.value:payload():data())
            if close then client.close_reply(launch, close.request_id, {action = "accept"}); ending = {} end
        elseif event.channel == navigation then
            local args = client.navigation(launch, tostring(event.value:from()), event.value:payload():data())
            local target = args and args[1] == "--session" and sessions_protocol.ref("session", args[2]) or nil
            if target then open_session(target) end
        elseif event.channel == states then
            local payload = event.value:from() == launch.broker_pid and bounds.object(event.value:payload():data())
            preferences, dirty = payload and appearance.decode(payload.appearance) or preferences, true
        elseif event.channel == results then event.value()
        elseif event.channel == attention_changed then
            local raised = bounds.object(event.value)
            if raised and bounds.member(raised.kind, {"approval.requested", "approval.changed"}) and not (catalog_open or editing or allowances or starting) then
                load(true)
                if conversation and agents.concerns(conversation, raised) then
                    if session_busy then refresh_pending = true else start_task(refresh) end
                end
            end
        elseif event.channel == peers_changed then
            local kind, source = event.value.kind, event.value.path
            if kind == "barrier" then barrier = bounds.id(source)
            elseif not catalog_open and not editing then load(kind == "local") end
            local current = conversation
            if current and (kind == "local" and not current.node or kind == "peer" and current.node == source) then
                if session_busy then refresh_pending = true else start_task(refresh) end
            end
        else
            local data, handled = frame.route(menu, event.value, starting ~= nil or editing ~= nil or renaming ~= nil or conversation ~= nil)
            if data then screen_input(data) end
            dirty = dirty or handled or data ~= nil and data.action ~= "release" and data.action ~= "motion"
        end
    end
    confirmation.cancel(review)
    running = false
    load_serial = load_serial + 1
    process.unlisten(states)
    process.unlisten(navigation)
    peers:close()
    attention:close()
    local closed, close_error = output:close()
    return nil, not closed and ("Close profile screen: " .. tostring(close_error)) or ending and ending.error or nil
end
return M

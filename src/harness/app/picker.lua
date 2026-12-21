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
local input_event = require("input_event")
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
local profile_view = require("profile_view")
local spawn_form = require("spawn_form")
local confirmation = require("confirmation")
local terminal_view = require("terminal_view")
local text = require("text")
local restore_view = require("restore_view")
local waiting = require("waiting")
local M = {}
type Channel = channel.Channel
-- The kinds a session row's menu chooses; each carries the row's index.
local ROW_ACTIONS: {[string]: boolean} = {open = true, details_listed = true, rename_listed = true, close_listed = true, remove_listed = true}
-- The form's owner calls run as this Agent's own actor.
local function ask(target: string, request: {[string]: unknown}): caller.Reply
    local raw, err = funcs.call(target, request)
    if err then return caller.unknown() end
    return caller.decode(raw) or caller.unknown()
end
type Loaded = {partial: boolean?, drivers: {profile_view.Driver}?, serial: integer, request: string?, listing: agents.Listing?, directory: {sessions_protocol.SessionSnapshot}?, workspaces: {[string]: agents.Workspace}?, waiting: {[string]: boolean}?, error: string?}
type Opened = {serial: integer, conversation: agents.Conversation?, error: string?}
type Progress = {conversation: agents.Conversation, error: string?}

function M.run(launch: client.Launch, input: tty.EventChannel, lifecycle: Channel<process.Event>,
    closes: Channel<process.Message>): (nil, string?)
    local states = assert(process.listen(appearance.TOPIC, {message = true}))
    local navigation = assert(process.listen("bee.app.navigate", {message = true}))
    local output = assert(tty.surface())
    local review = confirmation.new({workspace_id = launch.workspace_id, origin = {app_id = launch.definition_id, instance_id = launch.instance_id, attempt_id = launch.execution_id}})
    local spawning: spawn_form.State? = nil
    local spawning_frame: frame.View? = nil
    local launch_options: {name: string?, role: string?, workdir: sessions_protocol.Workdir?, worktree: string?, account: string?, resume_ref: string?}? = nil
    local running = true
    local load_serial = 0
    local loads = channel.new(1)
    local loads_pending: {[integer]: Loaded} = {}
    local loads_sent = 0
    local function send_loads(value: Loaded)
        loads_sent = loads_sent + 1
        local key = loads_sent
        loads_pending[key] = value
        loads:send(key)
    end
    local peers_subscription = assert(events.subscribe("bee.sessions.peers"))
    local peers_changed = peers_subscription:channel()
    local attention_subscription = assert(events.subscribe("bee.attention"))
    local attention_changed = attention_subscription:channel()
    local function finish(admitted: nil, err: string?): (nil, string?)
        confirmation.cancel(review)
        running = false
        load_serial = load_serial + 1
        process.unlisten(states)
        process.unlisten(navigation)
        peers_subscription:close()
        attention_subscription:close()
        local closed, close_error = output:close()
        return admitted, not closed and ("Close profile screen: " .. tostring(close_error)) or err
    end
    local width, height = tty.screen_size()
    local preferences = launch.appearance
    local function no_agents(): agents.Listing return {items = {}, unavailable = 0, notes = {}} end
    local directory: {sessions_protocol.SessionSnapshot} = {}
    local waiting_map: {[string]: boolean} = {}
    local allowances: allowance_form.State? = nil
    local listed_details: {entry: sessions_protocol.SessionSnapshot, access: {string}?, profile: string?}? = nil
    local allowance_frame: allowance_form.Frame = {rows = {}, hits = {}}
    local workspace_names: {[string]: agents.Workspace} = {}
    local query = ""
    local sort: "name" | "driver" = "name"
    local searching = false
    local catalog_open = false
    local filtered = false
    local remembered: {[string]: agents.Conversation} = {}
    local listed = no_agents()
    -- known_catalog is the last profile listing a load returned and the request
    -- it answered; a later load for the same request shows it while the catalog
    -- is read again.
    local known_catalog: {request: string, listing: agents.Listing, drivers: {profile_view.Driver}}? = nil
    local driver_choices: {profile_view.Driver} = {}
    local selected: integer = 0
    local status = "Loading sessions…"
    local loading = false
    local show_unavailable = false
    local show_closed = false
    local clicks = frame.clicks()
    local conversation: agents.Conversation? = nil
    local draft = message_draft.new(sessions_protocol.MAX_INPUT_BYTES, true)
    local session_busy = false
    local session_frame: session_view.Frame = {rows = {}, hits = {}}
    local menu = frame.menu()
    local refresh_pending = false
    local barrier: string? = nil
    local opening = false
    -- The profile a new session is opening for; the window shows its launch
    -- frame from the keypress until the session's terminal attaches.
    local launching: string? = nil
    local open_serial = 0
    local opens = channel.new(1)
    local progress = channel.new(1)
    local open_key, open_target = "", ""
    local close_key: string? = nil
    local remove_key: string? = nil
    -- renaming is the session whose name the person is typing; listed says
    -- it was chosen in the session list rather than the open session.
    local renaming: {session: string, node: string?, title: string, name: message_draft.Draft, listed: boolean}? = nil
    -- removed is set once the open session is removed; the picker then
    -- returns to the session list.
    local removed = false
    -- sidebar_mark is the sidebar session a right click selected while
    -- another session stays open; opening a session clears it.
    local sidebar_mark: string? = nil
    local reload_pending = false
    local applied = ""
    local editing: profile_view.State? = nil
    local edit_frame: profile_view.Frame = {rows = {}, hits = {}}
    local attachment_error: string? = nil
    local announced = false
    local dirty = true
    local drawn: view.Frame = {rows = {}, hits = {}, capacity = 0, offset = 0}
    -- directory_loaded reads the sessions and the workspaces they live in.
    -- With local_only the other bees' rows stay as they are shown.
    local function read_waiting(rows: {sessions_protocol.SessionSnapshot}): {[string]: boolean}
        local pending: {[string]: boolean} = {}
        for _, row in ipairs(rows) do
            if not row.node and row.lifecycle ~= "closed" and row.thread_ref then
                local review_item = waiting.read(row.thread_ref)
                if review_item then
                    pending[row.session] = true
                    pending[row.thread_ref] = true
                end
            end
        end
        return pending
    end
    local function directory_loaded(serial: integer, workspace_filter: string?, closed_requested: boolean, local_only: boolean?): Loaded
        local kept: {sessions_protocol.SessionSnapshot}? = nil
        if local_only then
            kept = {}
            for _, row in ipairs(directory) do if row.node then kept[#kept + 1] = row end end
        end
        local rows, names, load_error = directory_reader.load({
            directory = function(node: string?, workspace: string?, closed: boolean)
                return agents.directory(sessions.client(node and {node = node} or nil), workspace, closed)
            end,
            peers = function() return funcs.call("bee.threads.sessions.binding:peers", {}) end,
            workspace = function(id: string) return agents.workspace(id, ask) end,
        }, launch.workspace_id, workspace_filter, closed_requested, function(read_rows, read_names)
            if running and serial == load_serial then
                send_loads({serial = serial, partial = true, directory = read_rows, workspaces = read_names, waiting = read_waiting(read_rows)})
            end
        end, kept)
        return {serial = serial, directory = rows, workspaces = names, waiting = read_waiting(rows), error = load_error}
    end
    local function load(local_only: boolean?)
        if loading then reload_pending = true; return end
        load_serial = load_serial + 1
        local serial = load_serial
        loading = true
        status = applied ~= "" and applied or catalog_open and "Loading profiles…" or "Loading sessions…"
        dirty = true
        local include = show_unavailable
        local catalog_requested = catalog_open
        local catalog_query, catalog_sort = query, sort
        local workspace_filter = filtered and launch.workspace_id or nil
        local closed_requested = show_closed
        local catalog_key = tostring(include) .. "\n" .. catalog_query .. "\n" .. catalog_sort
        if catalog_requested and known_catalog and known_catalog.request == catalog_key then
            listed, driver_choices = known_catalog.listing, known_catalog.drivers
            status = "Refreshing profiles…"
        end
        coroutine.spawn(function()
            if catalog_requested then
                local found, load_error = agents.list(sessions.client(), true, nil, catalog_sort)
                if running and serial == load_serial then
                    local sent: Loaded = {serial = serial, request = catalog_key, listing = found and agents.visible_profiles(found, include, catalog_query),
                        drivers = found and agents.profile_drivers(found), error = load_error}
                    send_loads(sent)
                end
            else
                local sent = directory_loaded(serial, workspace_filter, closed_requested, local_only)
                if running and serial == load_serial then send_loads(sent) end
            end
        end)
    end
    -- show_rows replaces the listed sessions; the selection stays on the
    -- session it was on wherever that session moves.
    local function show_rows(rows: {sessions_protocol.SessionSnapshot})
        local chosen = directory[selected]
        directory = rows
        if chosen then
            for index, row in ipairs(rows) do
                if row.session == chosen.session and row.node == chosen.node then selected = index; return end
            end
        end
        selected = math.floor(math.min(math.max(1, selected), #rows))
    end
    -- control_listed runs one control on a listed session, then lists the
    -- sessions again; its listing supersedes one already loading.
    local function control_listed(entry: sessions_protocol.SessionSnapshot?, progress_status: string,
        control: (sessions.Client, string, string) -> sessions.Fault?)
        if not entry then status = "Session is unavailable"; dirty = true; return end
        if entry.node and entry.peer_scope ~= "open" then status = "Session control is not allowed by this bee"; dirty = true; return end
        load_serial = load_serial + 1
        local serial = load_serial
        loading = true
        status = progress_status
        dirty = true
        local workspace_filter = filtered and launch.workspace_id or nil
        local closed_requested = show_closed
        coroutine.spawn(function()
            local fault = control(sessions.client({node = entry.node}), entry.session, assert(uuid.v7()))
            local sent = directory_loaded(serial, workspace_filter, closed_requested)
            if fault then sent.error = fault.message end
            if running and serial == load_serial then send_loads(sent) end
        end)
    end
    local function close_listed(entry: sessions_protocol.SessionSnapshot?)
        control_listed(entry, "Closing session…", function(owner: sessions.Client, session: string, key: string): sessions.Fault?
            local _, fault = owner:close({session = session, operation_key = key})
            return fault
        end)
    end
    -- remove_listed deletes a listed session with its history, which stays
    -- when its thread is shared.
    local function remove_listed(entry: sessions_protocol.SessionSnapshot?)
        local history = entry ~= nil and entry.thread_shared ~= true
        control_listed(entry, "Deleting session…", function(owner: sessions.Client, session: string, key: string): sessions.Fault?
            local _, fault = owner:remove({session = session, history = history or nil, operation_key = key})
            return fault
        end)
    end
    local function idle(): boolean return not opening end
    local queued_tasks: {(agents.Conversation) -> ()} = {}
    local queued_text: string? = nil
    local function start_task(task: (agents.Conversation) -> ())
        local current = conversation
        if not current or opening then return end
        if session_busy then queued_tasks[#queued_tasks + 1] = task; return end
        session_busy = true
        dirty = true
        coroutine.spawn(function()
            local ok, task_error = pcall(task, current)
            progress:send({conversation = current, error = not ok and tostring(task_error) or nil})
        end)
    end
    local function toggle_details()
        local current = conversation
        if not current then return end
        current.details = not current.details
        if current.details and not current.node then
            current.access = allowance_form.agent_access(launch.workspace_id, current.session:ref())
            current.profile = forms.profile_line(launch.workspace_id, current.session.snapshot.saved_profile)
        end
        dirty = true
    end
    local function leave_session()
        client.review(launch, nil)
        conversation, status, session_busy = nil, "", false
        message_draft.clear(draft)
        queued_tasks, queued_text = {}, nil
        catalog_open = false
        client.title(launch, "Agents")
        load()
        dirty = true
    end
    local function start_from_session()
        local current = conversation
        local definition = current and current.session.snapshot.definition
        if not current or not definition or opening then return end
        open_serial = open_serial + 1
        local serial = open_serial
        local key = assert(uuid.v7())
        opening = true; status = "Opening new session…"; dirty = true
        coroutine.spawn(function()
            local conv, err = agents.reopen(sessions.client(), current.session.snapshot, key)
            if running and serial == open_serial then opens:send({serial = serial, conversation = conv, error = err}) end
        end)
    end
    local function submit()
        if conversation and conversation.lifecycle ~= "active" then status = "This session is closed to new work. Esc returns to Sessions."; dirty = true; return end
        local text = message_draft.text(draft)
        if text == "" or queued_text == text then return end
        queued_text = text
        start_task(function(current: agents.Conversation)
            queued_text = nil
            if agents.submit(current, text, function(): string return assert(uuid.v7()) end) then
                if message_draft.text(draft) == text then message_draft.clear(draft) end
                agents.refresh(current)
            end
        end)
    end
    local setup_open = false
    local function setup_agent()
        local entry = listed.items[selected]
        if entry and entry.needs_setup then
            setup_open = true; status = "Approve configuration setup in Needs you; this launch continues after approval."; dirty = true
        elseif entry and not entry.ready then status = "Setup: " .. entry.reason .. ". Install or sign in with the provider, then R refresh."; dirty = true end
    end
    local function control_target(action: string): {[string]: unknown}?
        local entry = action:find("_listed", 1, true) and directory[selected] or (conversation and conversation.session.snapshot)
        if not entry then return nil end
        return {session = entry.session, incarnation = entry.incarnation, node = entry.node,
            work_id = action == "stop" and conversation and agents.current_work(conversation) or nil}
    end
    -- prompt is the question a pending confirmation asks; it shows in place
    -- of the status line until the person answers it.
    local prompt = ""
    local function ask_control(action: string, message: string)
        local target = control_target(action)
        if not target then return end
        local title = action == "stop" and "Stop current work?" or action:sub(1, 6) == "remove" and "Delete session?" or "Close session?"
        local opened, err = confirmation.open(review, action, target, "inline", title, message)
        prompt = message
        if not opened then status = err or "Confirmation is unavailable" end
        dirty = true
    end
    local function accept_control(gesture: "enter" | "space" | "click" | "shortcut"): boolean
        local target = control_target(confirmation.action(review))
        if not target then confirmation.cancel(review); status = "Session is unavailable"; dirty = true; return false end
        local accepted, err = confirmation.accept(review, target, gesture)
        if not accepted then status = err or "Confirmation failed"; dirty = true end
        return accepted
    end
    -- start_rename opens the name line for a session, holding its explicit
    -- name; an automatic title starts the line empty.
    local function start_rename(entry: sessions_protocol.SessionSnapshot?, listed: boolean)
        if not entry then return end
        if entry.node and entry.peer_scope ~= "open" then status = "Session control is not allowed by this bee"; dirty = true; return end
        renaming = {session = entry.session, node = entry.node, title = entry.title, name = message_draft.new(sessions_protocol.MAX_NAME_BYTES, false, entry.name), listed = listed}
        dirty = true
    end
    local function rename_input(data: {[string]: unknown})
        local target = renaming
        if not target or data.type ~= "key" and data.type ~= "paste" then return end
        if data.type == "key" and data.action == "press" and (data.key_type == "esc" or data.key_type == "escape") then renaming = nil
        elseif data.type == "key" and data.action == "press" and data.key_type == "enter" then
            renaming = nil
            local name = message_draft.text(target.name)
            if target.listed then
                local listed: sessions_protocol.SessionSnapshot? = nil
                for _, row in ipairs(directory) do if row.session == target.session and row.node == target.node then listed = row end end
                control_listed(listed, "Renaming session…", function(owner: sessions.Client, session: string, key: string): sessions.Fault?
                    local _, fault = owner:rename({session = session, name = name, operation_key = key})
                    return fault
                end)
            else
                start_task(function(current: agents.Conversation)
                    if agents.rename(current, assert(uuid.v7()), name) then agents.refresh(current) end
                end)
            end
        else
            local _, refused = message_draft.edit(target.name, data)
            if refused then status = refused end
        end
        dirty = true
    end
    local function close_session()
        start_task(function(current: agents.Conversation)
            close_key = close_key or assert(uuid.v7())
            if agents.close(current, close_key) then agents.refresh(current) end
        end)
    end
    -- remove_session deletes the open session with its history, which stays
    -- when its thread is shared.
    local function remove_session()
        start_task(function(current: agents.Conversation)
            remove_key = remove_key or assert(uuid.v7())
            if agents.remove(current, remove_key, current.session.snapshot.thread_shared ~= true) then
                remove_key = nil
                removed = true
            end
        end)
    end
    local function stop_work(expected_work: string?)
        start_task(function(current: agents.Conversation)
            agents.stop(current, function(): string return assert(uuid.v7()) end, expected_work)
        end)
    end
    -- act_listed asks for or starts a listed session's Close, Delete or
    -- Rename on the selected row; false for any other kind.
    local function act_listed(kind: string): boolean
        local entry = directory[selected]
        if kind == "close_listed" then
            if entry and entry.lifecycle ~= "closed" and entry.lifecycle ~= "closing" then
                ask_control("close_listed", "Close " .. entry.title .. "? Accepted work finishes first. Enter confirms · Esc keeps it")
            end
        elseif kind == "remove_listed" then
            if entry then ask_control("remove_listed", agents.removal_message(entry.title, entry.lifecycle, entry.thread_shared == true)) end
        elseif kind == "rename_listed" then start_rename(entry, true)
        elseif kind == "details_listed" then
            if entry then
                listed_details = {entry = entry, access = not entry.node and allowance_form.agent_access(launch.workspace_id, entry.session) or nil,
                    profile = not entry.node and forms.profile_line(launch.workspace_id, entry.saved_profile) or nil}
                dirty = true
            end
        else return false end
        return true
    end
    local function open_existing(index: integer)
        local entry = directory[index]
        if not entry or opening then return end
        open_serial = open_serial + 1
        local serial = open_serial
        opening = true; status = "Opening session…"; dirty = true
        coroutine.spawn(function()
            local conv, err = agents.resume(sessions.client({node = entry.node}), entry.session, entry.node, entry.peer_scope)
            local saved = remembered[entry.session]
            if conv and saved then conv = agents.remember(conv, saved) end
            if running and serial == open_serial then
                local reply: Opened = {serial = serial, conversation = conv, error = err}
                opens:send(reply)
            end
        end)
    end
    if launch.arguments[1] == "--session" then
        local target = sessions_protocol.ref("session", launch.arguments[2])
        if target then
            open_serial = open_serial + 1
            local serial = open_serial
            opening = true
            coroutine.spawn(function()
                local conv, err = agents.resume(sessions.client(), target)
                if running and serial == open_serial then opens:send({serial = serial, conversation = conv, error = err}) end
            end)
        else status = "Invalid session target" end
    end
    while true do
        if dirty then
            local rows: {string}
            if spawning then
                local shown = spawn_form.draw(width, height, preferences, spawning)
                spawning_frame = shown
                frame.render(shown, menu, preferences)
                rows = shown.rows
            elseif allowances then
                allowance_frame = allowance_form.draw(width, height, preferences, allowances)
                frame.render(allowance_frame, menu, preferences)
                rows = allowance_frame.rows
            elseif editing then
                edit_frame = profile_view.draw(width, height, preferences, editing)
                frame.render(edit_frame, menu, preferences)
                rows = edit_frame.rows
            elseif conversation then
                client.review(launch, conversation.review)
                local line = renaming and agents.rename_message(renaming.title, message_draft.line(renaming.name, sessions_protocol.MAX_NAME_BYTES)) or confirmation.active(review) and prompt or status
                session_frame = session_view.draw(width, height, preferences, conversation, draft, line, directory, sidebar_mark)
                frame.render(session_frame, menu, preferences)
                rows = session_frame.rows
            elseif listed_details and not conversation and not catalog_open then
                local shown = directory_view.details(width, height, preferences, listed_details.entry, listed_details.access, listed_details.profile)
                frame.render(shown, menu, preferences)
                rows = shown.rows
            elseif not catalog_open then
                local line = renaming and agents.rename_message(renaming.title, message_draft.line(renaming.name, sessions_protocol.MAX_NAME_BYTES)) or confirmation.active(review) and prompt or status
                drawn = directory_view.draw(width, height, preferences, directory, selected, line, filtered, workspace_names, show_closed, waiting_map)
                frame.render(drawn, menu, preferences)
                rows = drawn.rows
            elseif opening and launching then
                local shown = restore_view.draw(width, height, preferences, status, "Starting Agent", "Esc back")
                frame.render(shown, menu, preferences)
                rows = shown.rows
            else
                drawn = view.draw(width, height, preferences, listed, selected, status, opening, show_unavailable, query, sort, searching)
                frame.render(drawn, menu, preferences)
                rows = drawn.rows
            end
            assert(output:present(rows, {cursor = {x = 1, y = 1, visible = false}}))
            if not announced then client.ready(launch, {negotiate_close = true}); announced = true end
            dirty = false
        end
        if load_serial == 0 then load() end
        local cases = {input = input:case_receive(), lifecycle = lifecycle:case_receive(), closes = closes:case_receive(),
            states = states:case_receive(), navigation = navigation:case_receive(), loads = loads:case_receive(),
            opens = opens:case_receive(), progress = progress:case_receive()}
        cases.peers = peers_changed:case_receive()
        cases.attention = attention_changed:case_receive()
        seam.call("bee.harness.app.picker.waiting", {barrier = barrier, loading = loading, busy = session_busy})
        local event = channel.select(cases)
        if not event.ok then return finish(nil, nil) end
        local refresh = false
        local edit, duplicate = false, false
        local open = false
        if event.channel == lifecycle then
            if event.value.kind == process.event.CANCEL then return finish(nil, nil) end
        elseif event.channel == closes then
            local close = client.close_request(launch, tostring(event.value:from()), event.value:payload():data())
            if close then client.close_reply(launch, close.request_id, {action = "accept"}); return finish(nil, nil) end
        elseif event.channel == navigation then
            local args = client.navigation(launch, tostring(event.value:from()), event.value:payload():data())
            local target = args and args[1] == "--session" and sessions_protocol.ref("session", args[2]) or nil
            if target and not opening then
                open_serial = open_serial + 1
                local serial = open_serial
                opening = true; status = "Opening session…"; dirty = true
                coroutine.spawn(function()
                    local conv, err = agents.resume(sessions.client(), target)
                    if running and serial == open_serial then opens:send({serial = serial, conversation = conv, error = err}) end
                end)
            end
        elseif event.channel == states then
            if event.value:from() == launch.broker_pid then
                local payload: unknown = event.value:payload():data()
                local decoded = type(payload) == "table" and appearance.decode(payload.appearance) or nil
                if decoded then preferences = decoded; dirty = true end
            end
        elseif event.channel == loads then
            local serial = event.value
            if type(serial) ~= "number" then error("invalid completion identity") end
            local result = assert(loads_pending[math.floor(serial)], "missing completion")
            loads_pending[math.floor(serial)] = nil
            if result.partial then
                if result.serial == load_serial and not catalog_open then
                    if result.directory then show_rows(result.directory) end
                    if result.waiting then waiting_map = result.waiting end
                    workspace_names = result.workspaces or workspace_names
                    status = applied ~= "" and applied or "Reading other bees…"
                    dirty = true
                end
            elseif result.serial == load_serial then
                loading = false
                local selected_ref = catalog_open and listed.items[selected] and listed.items[selected].ref or nil
                listed = no_agents()
                if result.listing then
                    driver_choices = result.drivers or {}
                    listed = result.listing
                    if result.request and result.error == nil then known_catalog = {request = result.request, listing = listed, drivers = driver_choices} end
                    for index, entry in ipairs(listed.items) do
                        if entry.ref == selected_ref then selected = index end
                    end
                end
                if result.directory then
                    if catalog_open then directory = result.directory else show_rows(result.directory) end
                end
                if result.waiting then waiting_map = result.waiting end
                if conversation and conversation.node then
                    local found = false
                    for _, row in ipairs(directory) do
                        if row.node == conversation.node and row.session == conversation.session:ref() then
                            conversation.peer_scope = row.peer_scope
                            conversation.read_only = row.peer_scope == "list"
                            found = true
                        end
                    end
                    if not found then conversation.read_only = true; conversation.peer_scope = nil end
                end
                workspace_names = result.workspaces or workspace_names
                local count = catalog_open and #listed.items or #directory
                selected = math.floor(math.min(math.max(1, selected), count))
                status = result.error or attachment_error or (applied ~= "" and applied or listed.notes[1]) or ""
                dirty = true
                if reload_pending then reload_pending = false; load() end
            end
        elseif event.channel == opens then
            local result = event.value
            if result.serial == open_serial then
                opening = false
                if launching and not result.conversation then client.title(launch, "Agents") end
                launching = nil
                if result.conversation then
                    if result.conversation.session.snapshot.terminal == true and not result.conversation.node then
                        output:close()
                        client.title(launch, text.bound(agents.label(result.conversation.session.snapshot.provider, result.conversation.title), 76))
                        local closing, view_error = terminal_view.run(launch, result.conversation.session:ref(), input, lifecycle, closes)
                        if closing then return finish(nil, view_error) end
                        client.title(launch, "Agents")
                        output = assert(tty.surface())
                        leave_session()
                        attachment_error = view_error
                        status = view_error or ""
                        goto next_iteration
                    end
                    open_target = ""
                    conversation, status, close_key, session_busy = result.conversation, "", nil, false
                    message_draft.clear(draft)
                    local ref = result.conversation.session:ref()
                    remembered[ref] = result.conversation
                    local found = false
                    for index, row in ipairs(directory) do
                        if row.session == ref then directory[index] = result.conversation.session.snapshot; found = true; break end
                    end
                    if not found then directory[#directory + 1] = result.conversation.session.snapshot end
                    client.title(launch, text.bound(agents.label(conversation.session.snapshot.provider, conversation.title), 76))
                else
                    status = result.error or "Agent session did not open"
                end
                dirty = true
            end
        elseif event.channel == progress then
            local result = event.value
            if conversation and result.conversation == conversation then
                session_busy = false; dirty = true
                if refresh_pending then
                    refresh_pending = false
                    table.insert(queued_tasks, 1, function(current: agents.Conversation) agents.refresh(current) end)
                end
                for index, row in ipairs(directory) do
                    if row.session == conversation.session:ref() then directory[index] = conversation.session.snapshot end
                end
                client.title(launch, text.bound(agents.label(conversation.session.snapshot.provider, conversation.title), 76))
                if result.error then status = "Session operation failed: " .. result.error end
                if removed then
                    removed = false
                    leave_session()
                else
                    local next_task = table.remove(queued_tasks, 1)
                    if next_task then start_task(next_task) end
                end
            end
        elseif event.channel == attention_changed then
            local announced = bounds.object(event.value)
            if announced and (announced.kind == "approval.requested" or announced.kind == "approval.changed")
                and not catalog_open and not editing and not allowances and not spawning then
                load(true)
            end
        elseif event.channel == peers_changed then
            local kind, source = event.value.kind, event.value.path
            if kind == "barrier" then barrier = bounds.id(source) end
            if not catalog_open and not editing then
                if kind == "changed" then load()
                elseif kind == "local" then load(true)
                elseif kind == "peer" then load() end
            end
            local shown = conversation
            if shown and ((kind == "local" and not shown.node) or (kind == "peer" and shown.node == source)) then
                if session_busy then refresh_pending = true
                else start_task(function(current: agents.Conversation) agents.refresh(current) end) end
            end
        else
            local data = input_event.decode(event.value)
            if data then
                local routed, handled = frame.route(menu, data, spawning ~= nil or editing ~= nil or renaming ~= nil or conversation ~= nil)
                if handled then dirty = true end
                data = routed
            end
            if data then
                if applied ~= "" and data.type == "key" and data.action == "press" then applied = ""; status = "" end
                if data.type == "close" then return finish(nil, nil)
                elseif data.type == "start" or data.type == "resize" then
                    width, height = assert(data.width), assert(data.height); dirty = true
                elseif spawning then
                    local action = spawn_form.input(spawning, data, spawning_frame)
                    if action == "cancel" then spawning = nil
                    elseif action == "open" then launch_options = spawn_form.value(spawning); spawning = nil; open = true end
                    dirty = true
                elseif allowances then
                    local opened_form = allowances
                    local action = allowance_form.input(opened_form, data, allowance_frame)
                    if action == "cancel" then allowances = nil; load()
                    elseif action == "submit" then
                        local intent, err = allowance_form.intent(opened_form)
                        if intent then
                            local raw, call_error = funcs.call(intent.target, intent.request)
                            local reply = bounds.object(raw)
                            if call_error or not reply or reply.ok ~= true then opened_form.status = tostring(call_error or (reply and reply.error) or "Allowance did not apply")
                            else allowances = nil; applied = allowance_form.confirmation(opened_form); status = applied; load() end
                        else opened_form.status = err or "Invalid allowance" end
                    end
                    dirty = true
                elseif editing then
                    local action = profile_view.input(editing, data, edit_frame)
                    if action == "cancel" then editing = nil
                    elseif action == "driver" and editing.driver_choice then
                        local invalid = profile_view.commit(editing)
                        local form, err = nil, invalid
                        if not invalid then form, err = forms.change_driver(editing.form, editing.driver_choice) end
                        if form then
                            local advanced, row = editing.advanced, editing.selected
                            editing = profile_view.new(form, ask, driver_choices, review.context.origin)
                            editing.advanced, editing.selected = advanced, row
                        else editing.status = err or "Driver could not be selected" end
                    elseif action == "copy" then
                        local ok, err = forms.copy(editing.form)
                        if ok then ok, err = forms.save(editing.form) end
                        if ok then editing = nil; refresh = true else editing.status = err or "Copy failed" end
                    elseif action == "reload" then
                        local form, err = forms.reload(editing.form)
                        if form then editing = profile_view.new(form, ask, driver_choices, review.context.origin) else editing.status = err or "Reload failed" end
                    elseif action == "save" or action == "remove" then
                        local ok: boolean = false
                        local err: string? = nil
                        if action == "save" then ok, err = forms.save(editing.form)
                        else ok, err = forms.remove(editing.form) end
                        if ok then editing = nil; refresh = true
                        else editing.status = err or "Profile operation failed" end
                    end
                    dirty = true
                elseif renaming and not catalog_open then rename_input(data)
                elseif conversation then
                    if message_draft.preview_input(draft, data) then dirty = true
                    elseif data.type == "key" and data.action == "press" and (data.key_type == "escape" or data.key_type == "esc") then
                        if confirmation.active(review) then confirmation.cancel(review); status = ""; dirty = true else leave_session() end
                    elseif data.type == "key" and data.action == "press" and data.key_type == "enter" then
                        if confirmation.matches(review, "stop") then
                            local work_id = conversation and agents.current_work(conversation)
                            if accept_control("enter") then status = ""; stop_work(work_id) end
                        elseif confirmation.matches(review, "close") then if accept_control("enter") then status = ""; close_session() end
                        elseif confirmation.matches(review, "remove") then if accept_control("enter") then status = ""; remove_session() end
                        elseif confirmation.matches(review, "close_listed") then if accept_control("enter") then status = ""; close_listed(directory[selected]) end
                        elseif confirmation.matches(review, "remove_listed") then if accept_control("enter") then status = ""; remove_listed(directory[selected]) end
                        elseif conversation.lifecycle == "closed" then start_from_session()
                        elseif message_draft.open(draft) then dirty = true
                        else submit() end
                    elseif data.type == "key" and data.action == "press" and data.ctrl and data.key == "d" then toggle_details()
                    elseif data.type == "key" and data.action == "press" and data.ctrl and data.key == "x" then ask_control("close", "Close session? Accepted work finishes; new work is refused. Enter confirms · Esc keeps it")
                    elseif data.type == "key" and data.action == "press" and data.ctrl and data.key == "r" then
                        ask_control("remove", agents.removal_message(conversation.title, conversation.lifecycle, conversation.session.snapshot.thread_shared == true))
                    elseif data.type == "key" and data.action == "press" and data.ctrl and data.key == "e" then start_rename(conversation.session.snapshot, false)
                    elseif data.type == "key" and data.action == "press" and data.ctrl and data.key == "k" then ask_control("stop", "Stop current work? Session stays available. Enter confirms · Esc keeps it")
                    elseif data.type == "mouse" and data.action == "press" and data.button == "left" then
                        local hit = frame.hit(session_frame.hits, math.floor(tonumber(data.x) or 0), math.floor(tonumber(data.y) or 0))
                        local kind = hit and hit.kind or ""
                        if hit and ROW_ACTIONS[kind] and directory[hit.index] then selected = hit.index end
                        if kind == "sidebar_select" and hit and directory[hit.index] then
                            selected, sidebar_mark = hit.index, directory[hit.index].session; dirty = true
                        elseif (kind == "sidebar_session" or (kind == "open" and hit and hit.index > 0)) and hit and not session_busy then
                            selected, sidebar_mark = hit.index, nil; open_existing(selected)
                        elseif act_listed(kind) then
                        elseif kind == "back" then leave_session()
                        elseif kind == "details" then toggle_details()
                        elseif kind == "new_from_session" then start_from_session()
                        elseif kind == "send" then submit()
                        elseif kind == "close_session" then ask_control("close", "Close session? Enter confirms · Esc keeps it")
                        elseif kind == "remove_session" then ask_control("remove", agents.removal_message(conversation.title, conversation.lifecycle, conversation.session.snapshot.thread_shared == true))
                        elseif kind == "rename_session" then start_rename(conversation.session.snapshot, false)
                        elseif kind == "stop_work" then ask_control("stop", "Stop current work? Enter confirms · Esc keeps it") end
                    else
                        if not conversation.read_only then
                            local changed, refused = message_draft.edit(draft, data)
                            if refused then status = refused; dirty = true end
                            if changed then dirty = true end
                        end
                    end
                elseif listed_details and not catalog_open then
                    local closing = data.type == "mouse" and data.action == "press" and data.button == "left"
                    if data.type == "key" and data.action == "press" then
                        closing = data.key_type == "esc" or data.key_type == "escape" or data.key_type == "enter" or (data.ctrl and data.key:lower() == "d")
                    end
                    if closing then listed_details = nil; dirty = true end
                elseif not catalog_open then
                    local kind = ""
                    if data.type == "key" and data.action == "press" then
                        local key = data.key:lower()
                        if data.ctrl and key == "d" then key = "details"
                        elseif data.ctrl or data.alt then key = "" end
                        if confirmation.matches(review, "close_listed") then
                            if data.key_type == "enter" then if accept_control("enter") then close_listed(directory[selected]) end
                            elseif data.key_type == "esc" or data.key_type == "escape" then confirmation.cancel(review); status = ""; dirty = true end
                        elseif confirmation.matches(review, "remove_listed") then
                            local entry = directory[selected]
                            if data.key_type == "enter" then if accept_control("enter") then remove_listed(entry) end
                            elseif data.key_type == "esc" or data.key_type == "escape" then confirmation.cancel(review); status = ""; dirty = true end
                        elseif data.key_type == "up" then selected = math.floor(math.max(1, selected - 1)); dirty = true
                        elseif data.key_type == "down" then selected = math.floor(math.min(#directory, selected + 1)); dirty = true
                        elseif data.key_type == "enter" then open = true
                        elseif key == "n" then kind = "new_session"
                        elseif key == "p" then kind = "profiles"
                        elseif key == "x" then kind = "close_listed"
                        elseif key == "details" then kind = "details_listed"
                        elseif key == "d" then kind = "remove_listed"
                        elseif key == "e" then kind = "rename_listed"
                        elseif key == "m" then kind = "mcp_clients"
                        elseif key == "a" then kind = "allowances"
                        elseif key == "c" then kind = "closed"
                        elseif key == "w" then kind = "workspace"
                        elseif key == "r" then refresh = true
                        elseif data.key_type == "esc" or data.key_type == "escape" then return finish(nil, nil) end
                    elseif data.type == "mouse" and data.action == "press" and data.button == "left" then
                        local hit = frame.hit(drawn.hits, math.floor(tonumber(data.x) or 0), math.floor(tonumber(data.y) or 0))
                        kind = hit and hit.kind or ""
                        if hit and ROW_ACTIONS[kind] and directory[hit.index] then selected = hit.index end
                        if kind == "session" and hit then
                            selected = hit.index; dirty = true
                            if frame.double_click(clicks, kind, hit.index, time.now():unix_nano() // 1000000) then open = true end
                        elseif kind == "open" then open = true
                        elseif kind == "refresh" then refresh = true end
                    end
                    if kind == "new_session" or kind == "profiles" then catalog_open = true; client.title(launch, "Agents"); selected = 0; refresh = true
                    elseif act_listed(kind) then
                    elseif kind == "allowances" then allowances = allowance_form.new(launch.workspace_id); dirty = true
                    elseif kind == "mcp_clients" then client.navigate(launch, "bee.gateway.app:app", {})
                    elseif kind == "closed" then show_closed = not show_closed; refresh = true
                    elseif kind == "workspace" then filtered = not filtered; refresh = true end
                elseif data.type == "key" and data.action == "press" then
                    if searching then
                        if data.key_type == "escape" or data.key_type == "esc" or data.key_type == "enter" then searching = false; dirty = true
                        elseif data.key_type == "backspace" then query = query:gsub("[%z\1-\127\194-\244][\128-\191]*$", ""); refresh = true
                        elseif not data.ctrl and not data.alt and (data.key_type == "char" or data.key_type == "rune" or data.key_type == "runes") and #query + #data.key <= 256 then query = query .. data.key; refresh = true end
                    elseif data.ctrl and data.key:lower() == "s" then sort = sort == "name" and "driver" or "name"; refresh = true
                    elseif data.key == "/" then searching = true; dirty = true
                    elseif data.key_type == "escape" or data.key_type == "esc" then catalog_open = false; client.title(launch, "Agents"); refresh = true
                    elseif data.key_type == "up" and selected > 0 and idle() then selected = math.floor(math.max(1, selected - 1)); dirty = true
                    elseif data.key_type == "down" and selected > 0 and idle() then selected = math.floor(math.min(#listed.items, selected + 1)); dirty = true
                    elseif data.key_type == "enter" and idle() then
                        local entry = listed.items[selected]
                        if entry and (not entry.ready or entry.needs_setup) then setup_agent() else open = true end
                    elseif data.ctrl or data.alt then
                    elseif data.key:lower() == "u" and idle() then show_unavailable = not show_unavailable; refresh = true
                    elseif data.key:lower() == "r" and idle() then refresh = true
                    elseif data.key:lower() == "s" and idle() then setup_agent()
                    elseif data.key:lower() == "e" and idle() then edit = true
                    elseif data.key:lower() == "n" and idle() then edit = true; duplicate = true end
                elseif data.type == "mouse" then
                    if data.action == "wheel" then
                        if selected > 0 and idle() then
                            local delta = (data.button == "wheel_up" or data.button == "up") and -1 or 1
                            selected = math.floor(math.max(1, math.min(#listed.items, selected + delta))); dirty = true
                        end
                    elseif data.action == "press" and data.button == "left" then
                        local hit = frame.hit(drawn.hits, math.floor(tonumber(data.x) or 0), math.floor(tonumber(data.y) or 0))
                        local kind = hit and hit.kind or ""
                        if kind == "close" then catalog_open = false; client.title(launch, "Agents"); refresh = true
                        elseif kind == "search" then searching = true; dirty = true
                        elseif kind == "sort" then sort = sort == "name" and "driver" or "name"; refresh = true
                        elseif kind == "setup" then setup_agent()
                        elseif kind == "open" then open = true
                        elseif kind == "unavailable" and idle() then show_unavailable = not show_unavailable; refresh = true
                        elseif kind == "refresh" then refresh = true
                        elseif kind == "edit" then edit = true
                        elseif kind == "new" then edit = true; duplicate = true
                        elseif hit and kind == "choice" and idle() and listed.items[hit.index] then
                            selected = hit.index; dirty = true
                            if frame.double_click(clicks, kind, hit.index, time.now():unix_nano() // 1000000) then
                                if listed.items[selected].ready then open = true else setup_agent() end
                            end
                        end
                    end
                end
            end
        end
        if open and not catalog_open and not conversation and idle() then open_existing(selected) end
        if edit and catalog_open and not conversation then
            local entry = listed.items[selected]
            if entry and (not duplicate or entry.ready or entry.status == "unconfigured") then
                local subject: forms.Subject = {title = entry.title}
                if entry.kind == "definition" then subject.definition_ref = entry.ref
                else subject.saved_profile_id, subject.saved_profile_revision = entry.ref, entry.revision end
                local opened, open_error = forms.load(launch.workspace_id, subject, duplicate)
                if opened then editing = profile_view.new(opened, ask, driver_choices, review.context.origin)
                else status = open_error or "Profile could not be opened" end
                dirty = true
            elseif duplicate then status = "Choose an installed driver for a new profile"; dirty = true end
        end
        if setup_open then open = true; setup_open = false end
        if open and not launch_options and catalog_open and not conversation then
            local chosen = listed.items[selected]
            spawning = spawn_form.new(chosen and agents.label(chosen.driver, chosen.title) or ""); open = false; dirty = true
        end
        if open and catalog_open and not conversation and not loading and idle() and drawn.capacity > 0 then
            local entry = listed.items[selected]
            if entry and entry.ready then
                local target = entry.kind .. ":" .. entry.ref .. ":" .. tostring(entry.revision) .. ":" .. assert(canonical.encode(launch_options))
                if open_target ~= target then open_key, open_target = assert(uuid.v7()), target end
                open_serial = open_serial + 1
                local serial = open_serial
                local key = open_key
                local options = launch_options
                launch_options = nil
                opening = true
                launching = agents.label(entry.driver, entry.title)
                status = "Opening session…"
                dirty = true
                client.title(launch, text.bound(launching, 76))
                coroutine.spawn(function()
                    local definition = entry.ref
                    local profile: {id: string, revision: integer}? = nil
                    if entry.kind == "profile" then
                        local revision = entry.revision or 0
                        local saved, saved_error = forms.saved(launch.workspace_id, entry.ref, revision)
                        if not saved then
                            if running and serial == open_serial then
                                local reply: Opened = {serial = serial, error = saved_error}
                                opens:send(reply)
                            end
                            return
                        end
                        definition, profile = saved.definition_ref, {id = entry.ref, revision = revision}
                    end
                    local opened, open_error = agents.open(sessions.client(), definition, profile, key, launch.workspace_id, options)
                    if running and serial == open_serial then
                        local reply: Opened = {serial = serial, conversation = opened, error = open_error}
                        opens:send(reply)
                    end
                end)
            end
        end
        if refresh then
            load()
        end
        ::next_iteration::
    end
end
return M

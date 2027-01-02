-- MIT. The shell: one display of a node, placing a desktop's apps as windows it
-- owns; displays may differ. Apps run on the node and node calls run in
-- coroutines.
--
-- Keys: F1 Start, F3 workspaces, Alt+Tab next window, Ctrl+W close app, F11 full
-- pane, Alt+F9 minimize, F12 reload, Ctrl+Q quit display (apps keep running).
-- Mouse focuses, moves and resizes frames and opens context menus on right click
-- of frames, tabs or desktop; in a window it goes to the app, Shift+Right opens
-- the window menu. Left drag copies, Alt+Q labels tokens, Alt+C copy mode.
--
-- The display closes when the node owner stops. On upgrade it hands desktop and
-- windows to the new code, which reattaches viewports.
local tty = require("tty")
local io = require("io")
local system = require("system")
local events = require("events")
local channel = require("channel")
local process = require("process")
local client = require("client")
local chrome = require("chrome")
local menu = require("menu")
local copy = require("copy")
local watch = require("watch")
local membership = require("membership")
local render = require("render")
local part_handover = require("part_handover")
local seam = require("seam")
local display_state = require("display_state")
local actions = require("actions")
local sync = require("sync")
local input = require("input")
type Launch = part_handover.Launch
type Saved = part_handover.Saved
type State = display_state.State
local saved_handover = part_handover.saved_handover

local function paint(state: State)
    if not state.themed then
        state.surface:present(chrome.loader(state.width, state.height, state.status), {width = state.width, height = state.height})
        return
    end
    -- A notice the open window answers is read there.
    if state.failed and display_state.reads_failures(state) then
        state.failed = false
        actions.load_failures(state)
    end
    display_state.fit(state)
    local current = display_state.scene(state)
    local reviews: {[string]: client.Review} = {}
    for _, instance in ipairs(state.running) do if instance.review then reviews[instance.id] = instance.review end end
    local drawn = render.draw(current, display_state.order(state), state.contents, state.capture, state.preview, state.status,
        display_state.desktop_label(state), state.preferences,
        {reviews = reviews, alert = display_state.current_alert(state), alert_popup = state.alert_popup, start = state.start,
            catalog = state.catalog, destinations = menu.destinations(state.desktops, state.desktop), editor = state.editor,
            modal = state.modal, copy = copy.overlay(state.clip), workspaces = state.workspaces_open,
            own = display_state.shows_failures(state), failed = state.failed and display_state.shows_failures(state)})
    state.tab_hits = drawn.tabs
    assert(state.surface:present(drawn.rows, {width = state.width, height = state.height, cursor = drawn.cursor}))
    state.presented_focus = current.focus
    state.presented_revisions = {}
    for id, revision in pairs(state.revisions) do state.presented_revisions[id] = revision end
end

-- Until Ctrl+Q; saved is a predecessor's handover.
local function display(target: string, saved: Saved?, launch: Launch?, requested_desktop: string?, own: boolean?): integer
    assert(process.set_options({upgradable = true}))
    local lifecycle = assert(process.events())
    local inputs = assert(tty.events())
    local node_events = assert(process.listen(client.EVENTS, {message = true}))
    -- Membership events subscribe before members are read, so joins are seen.
    local membership_events = assert(events.subscribe("cluster"))
    local cluster = membership_events:channel()
    assert(tty.start())
    tty.mouse(true)
    local surface = assert(tty.surface({alternate_screen = true, hide_cursor = true, synchronized_output = true}))
    local screen_width, screen_height = tty.screen_size()
    local state = display_state.new(target, saved, launch, surface, math.floor(screen_width), math.floor(screen_height), requested_desktop, own)
    -- The node's own shell hears service failures.
    local attention_events = own and assert(events.subscribe("bee.attention", "service.failed")) or nil
    local attention = attention_events and attention_events:channel() or nil
    local kept_events = own and assert(events.subscribe("bee.attention", "failure.kept")) or nil
    local kept = kept_events and kept_events:channel() or nil
    for _, member in ipairs(system.cluster.members() or {}) do
        if type(member.id) == "string" then actions.check(state, membership.member(state.hive, member.id)) end
    end
    local results, served = state.results, state.served
    actions.refresh_machines(state)

    local upgrading = false
    actions.connect(state, state.desktop)
    if own then actions.check_failures(state) end
    if state.failures then actions.load_failures(state) end
    paint(state)
    if saved then seam.call("bee.shell.shell.resumed") end
    local quit_on_replay = false
    for _, event in ipairs(saved and saved.inputs or {}) do
        if input.on_input(state, event) then quit_on_replay = true; break end
    end
    if saved and #saved.inputs > 0 then paint(state) end

    local function cases()
        local list = {inputs:case_receive(), lifecycle:case_receive(), results:case_receive(), node_events:case_receive(),
            cluster:case_receive(), served:case_receive()}
        if state.alert_fade then list[#list + 1] = state.alert_fade:case_receive() end
        if attention then list[#list + 1] = attention:case_receive() end
        if kept then list[#list + 1] = kept:case_receive() end
        for _, updated in pairs(state.updates) do list[#list + 1] = updated:case_receive() end
        return list
    end

    local function handle(chosen: channel.SelectResult): boolean
        if chosen.channel == state.alert_fade then
            state.alert_fade = nil; state.alert_popup = false
        elseif (attention and chosen.channel == attention) or (kept and chosen.channel == kept) then
            if not chosen.ok then
                if chosen.channel == attention then attention = nil else kept = nil end
            else state.failed = true end
        elseif chosen.channel == lifecycle then
            local event = chosen.value
            local from = tostring(event.from)
            if event.kind == process.event.CANCEL then return true end
            if event.kind == process.event.OUTDATED then upgrading = true; return true end
            if event.kind == process.event.EXIT or event.kind == process.event.MONITOR_DOWN then
                local kind = event.kind == process.event.EXIT and "exit" or "monitor_down"
                local action = watch.lost(kind, from, {owner = state.owner, supervisor = state.supervisor, target = state.target, origin = state.origin})
                if action == "home" then
                    -- A departed node returns the display to its own.
                    local lost = state.target
                    actions.retarget(state, state.origin, true)
                    state.notice = display_state.node_name(state, lost) .. " stopped"
                elseif action == "stop" then
                    state.stopped = display_state.node_name(state, state.target) .. " stopped"
                    return true
                elseif action == "reconnect" then
                    if from == state.owner then state.owner = nil end
                    if from == state.supervisor then state.supervisor = nil end
                    display_state.detach(state)
                    state.status = "Reconnecting to " .. display_state.node_name(state, state.target) .. "…"
                    actions.connect(state, state.desktop)
                end
            end
        elseif chosen.channel == results then
            sync.apply(state, chosen.value)
            seam.call("bee.shell.shell.applied", chosen.value.kind)
        elseif chosen.channel == cluster then
            if not chosen.ok then return true end
            local probe, change = membership.observe(state.hive, chosen.value)
            if type(chosen.value) == "table" and (chosen.value.kind == "node.updated" or chosen.value.kind == "node.joined" or chosen.value.kind == "node.left") then actions.refresh_machines(state) end
            actions.check(state, probe)
            if change then actions.follow_hive(state, change) end
        elseif chosen.channel == served then
            local answer = chosen.value
            local change = membership.served(state.hive, answer.check, answer.serving)
            if change then actions.follow_hive(state, change) end
        elseif chosen.channel == node_events then
            if not chosen.ok then return true end
            local message = chosen.value
            local event = client.event(message:payload():data())
            local from = tostring(message:from())
            if event then
                if not state.synced then
                    state.pending[#state.pending + 1] = event
                    state.pending_from[#state.pending_from + 1] = from
                elseif from == state.owner then
                    sync.receive(state, event)
                end
            end
        elseif chosen.channel == inputs then
            if not chosen.ok then return true end
            if input.on_input(state, chosen.value) then return true end
        else
            for id, updated in pairs(state.updates) do
                if chosen.channel == updated then
                    if chosen.ok then display_state.refresh(state, id) else state.updates[id] = nil end
                end
            end
        end
        return false
    end

    -- Handles every ready case, then paints once.
    while not state.stopped and not quit_on_replay do
        local quit = handle(channel.select(cases()))
        while not quit and not state.stopped do
            local ready = channel.select(cases(), true)
            if ready.default then break end
            quit = handle(ready)
        end
        if quit then break end
        paint(state)
    end
    if upgrading then
        seam.hold("bee.shell.shell.upgrading")
        -- The surface lease belongs to this code; input and viewports stay with the process.
        local unhandled: {tty.TTYEvent} = {}
        while true do
            local ready = channel.select({inputs:case_receive()}, true)
            if ready.default or not ready.ok then break end
            unhandled[#unhandled + 1] = ready.value
        end
        process.unlisten(inputs)
        local saved_state = display_state.handover(state, unhandled)
        membership_events:close()
        if attention_events then attention_events:close() end
        if kept_events then kept_events:close() end
        surface:close()
        process.upgrade("", saved_state)
        return 0
    end
    membership_events:close()
    if attention_events then attention_events:close() end
    if kept_events then kept_events:close() end
    display_state.detach(state)
    surface:close()
    tty.mouse(false)
    tty.stop()
    local stopped = state.stopped
    if stopped and stopped ~= "" then
        io.print("bee: " .. stopped)
        return 1
    end
    return 0
end

-- bee: a display of this folder's node, opening the command's app; after upgrade
-- it receives a handover.
local function main(...: unknown): integer
    local first: unknown = ...
    local handover = saved_handover(first)
    if handover then return display(handover.target, handover, nil, nil, true) end
    local given: Launch? = nil
    if select("#", ...) > 0 then
        if type(first) ~= "string" then
            io.print("bee: a command is a name")
            return 2
        end
        local tail: {string} = {}
        for index = 2, select("#", ...) do
            local word: unknown = select(index, ...)
            if type(word) ~= "string" then
                io.print("bee: command arguments are words")
                return 2
            end
            tail[#tail + 1] = word
        end
        given = {name = first, arguments = tail}
    end
    local node = system.node.id()
    if not node then io.print("bee: this node has no identity"); return 1 end
    return display(node, nil, given, nil, true)
end

-- The first serving node, waiting for joins.
local function hive_node(): string?
    local subscription, subscribe_error = events.subscribe("cluster", "node.joined")
    if not subscription then
        io.print("bee client: cannot follow the hive: " .. tostring(subscribe_error))
        return nil
    end
    local joins = subscription:channel()
    local announced = false
    while true do
        local nodes = client.nodes()
        if #nodes == 0 then
            for _, member in ipairs(system.cluster.members() or {}) do
                if type(member.id) == "string" and member.id ~= system.node.id() and client.serving(member.id) then
                    nodes[#nodes + 1] = member.id
                end
            end
        end
        if #nodes > 0 then
            subscription:close()
            table.sort(nodes)
            return nodes[1]
        end
        if not announced then
            io.print("bee client: waiting for a node of the hive…")
            announced = true
        end
        local _, open = joins:receive()
        if not open then return nil end
    end
end

local function desktop_id(value: unknown): string?
    if type(value) ~= "string" or value == "" or #value > 160 or value:sub(1, 1) == "-" then return nil end
    if not value:match("^[A-Za-z0-9_:%-%.]+$") then return nil end
    return value
end

-- A client node's display of the given node (--desktop or a command), else any
-- hive node.
local function client_display(...: unknown): integer
    local first: unknown = ...
    local handover = saved_handover(first)
    if handover then return display(handover.target, handover) end
    if type(first) == "string" and first ~= "" then
        if first:sub(1, 1) == "-" then
            io.print("bee client: usage: bee client [--node NAME] [--desktop ID]")
            return 2
        end
        local name: unknown = select(2, ...)
        if name == "--desktop" then
            if select("#", ...) ~= 3 then
                io.print("bee client: usage: bee client [--node NAME] [--desktop ID]")
                return 2
            end
            local desktop = desktop_id(select(3, ...))
            if not desktop then
                io.print("bee client: ID must be a desktop id")
                return 2
            end
            return display(first, nil, nil, desktop)
        end
        if type(name) == "string" and name ~= "" and name:sub(1, 1) == "-" then
            io.print("bee client: usage: bee client [--node NAME] [--desktop ID]")
            return 2
        end
        if type(name) ~= "string" then return display(first, nil) end
        local tail: {string} = {}
        for index = 3, select("#", ...) do
            local word: unknown = select(index, ...)
            if type(word) ~= "string" then io.print("bee: command arguments are words"); return 2 end
            tail[#tail + 1] = word
        end
        return display(first, nil, {name = name, arguments = tail})
    end
    local node = hive_node()
    if not node then return 1 end
    return display(node, nil)
end

return {main = main, client = client_display}

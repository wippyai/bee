-- MIT. A display's state: node, desktop, windows and overlays. Scenes and window
-- orders are kept per node and desktop.
local tty = require("tty")
local channel = require("channel")
local appearance = require("appearance")
local client = require("client")
local model = require("model")
local layout = require("layout")
local menu = require("menu")
local dialog = require("dialog")
local title_editor = require("title_editor")
local copy = require("copy")
local workspace_menu = require("workspace_menu")
local membership = require("membership")
local render = require("render")
local pane = require("pane")
local failures = require("failures")
local part_handover = require("part_handover")
local jobs = require("jobs")
local M = {}
type Result = part_handover.Result
type Launch = part_handover.Launch
type SavedWindow = part_handover.SavedWindow
type Saved = part_handover.Saved
type Jobs = {attach_job: (string, string) -> Result, call_job: (string, {[string]: unknown}) -> Result,
    watch_job: (string, string, integer, client.WindowSizes, boolean?, boolean?) -> Result}
type DesktopReview = {id: string, approval_id: string, node: string}
type Served = {check: membership.Check, serving: boolean}
-- themed: appearance known; catalog_problem: stale app list; pending_launch:
-- command to open; full: full-pane instances; focus_pending: opened windows take
-- the keyboard unless the person works full-pane; attention_pending: windows that
-- ask for the person arrive beneath the typed one; app_dialogs: per instance, one
-- shown; supervisor exit means node stopped, owner exit means restart; revision,
-- synced and pending: snapshot and event replay; welcomed: empty desktops then
-- open Start; notice and noticed: display-made change until next input;
-- attaching: apps being attached once; origin and machines: home node and names;
-- strict_desktop: initial --desktop until first matching snapshot; reported:
-- terminal size whose window sizes the node holds.
type State = {
    target: string, origin: string, surface: tty.Surface, width: integer, height: integer,
    preferences: appearance.Preferences, themed: boolean,
    catalog: {menu.Descriptor}, catalog_problem: string?,
    workspaces: {client.Workspace}, desktops: {client.Desktop}, running: {client.Instance},
    machines: {[string]: string}, owner: string?, supervisor: string?, desktop: string, strict_desktop: boolean,
    scenes: {[string]: model.Scene}, orders: {[string]: {string}},
    views: {[string]: tty.Viewport}, updates: {[string]: channel.Channel}, contents: {[string]: render.Content},
    revisions: {[string]: integer}, presented_revisions: {[string]: integer}, presented_focus: string,
    sizes: {[string]: string}, attaching: {[string]: boolean},
    status: string, start: menu.State?, editor: title_editor.State?, modal: dialog.State?,
    desktop_review: DesktopReview?, pending_launch: Launch?, full: {[string]: boolean},
    focus_pending: {[string]: boolean}, attention_pending: {[string]: boolean},
    alerts: {[string]: client.Alert}, alert_popup: boolean, alert_fade: channel.Channel?,
    app_dialogs: {[string]: client.Dialog}, clip: copy.Controller, workspaces_open: workspace_menu.Menu?,
    capture: layout.Capture?, preview: model.Rect?, tab_hits: {render.TabHit}, stopped: string?,
    results: channel.Channel<Result>, served: channel.Channel<Served>, hive: membership.Membership, jobs: Jobs,
    revision: integer, synced: boolean, pending: {client.Event}, pending_from: {string},
    -- own: the node's own shell; failed: an unseen failure; failures: the
    -- content of the Recent failures window.
    own: boolean, failed: boolean, failures: failures.Panel?,
    generation: integer, welcomed: boolean, notice: string?, noticed: boolean, reported: string,
}

M.APP_DIALOG = "app:"

-- saved reattaches an upgraded predecessor's viewports.
function M.new(target: string, saved: Saved?, launch: Launch?, surface: tty.Surface, width: integer, height: integer, requested_desktop: string?,
    own: boolean?): State
    local results: channel.Channel<Result> = channel.new(16)
    local served: channel.Channel<Served> = channel.new(16)
    local state: State
    local work = jobs.new(function(): string return state.target end, results)
    state = {
        target = target, origin = saved and saved.origin or target, surface = surface, width = width, height = height,
        preferences = saved and saved.appearance or appearance.defaults(), themed = saved ~= nil and saved.appearance ~= nil,
        catalog = {}, workspaces = {}, desktops = {}, running = {}, machines = {},
        owner = saved and saved.owner or nil, supervisor = saved and saved.supervisor or nil,
        desktop = saved and saved.desktop or requested_desktop or "",
        strict_desktop = saved == nil and requested_desktop ~= nil and requested_desktop ~= "",
        scenes = saved and saved.scenes or {}, orders = saved and saved.orders or {},
        views = {}, updates = {}, contents = {}, revisions = {}, presented_revisions = {}, presented_focus = "",
        sizes = {}, attaching = {}, status = "Connecting to " .. target .. "…", pending_launch = launch, full = {},
        focus_pending = {}, attention_pending = {}, alerts = {}, alert_popup = true, app_dialogs = {},
        clip = copy.new(), tab_hits = {}, results = results, served = served, hive = membership.new(),
        jobs = work,
        revision = 0, synced = false, pending = {}, pending_from = {}, generation = 0,
        own = own == true, failed = false,
        welcomed = saved ~= nil and saved.welcomed == true, noticed = false, reported = "",
    }
    if saved then
        for _, item in ipairs(saved.windows) do
            local view, err = tty.attach(item.handle)
            if view then
                state.views[item.id] = view
                state.updates[item.id] = assert(view:updates())
                state.contents[item.id] = {rows = {}}
                M.refresh(state, item.id)
            else
                state.status = "A window was lost across the upgrade: " .. tostring(err)
            end
        end
        for _, scene in pairs(state.scenes) do
            for _, win in ipairs(scene.windows) do
                if win.id == model.FAILURES then state.failures = failures.new() end
            end
        end
    end
    return state
end

-- inputs are read but unhandled events.
function M.handover(state: State, inputs: {tty.TTYEvent}): Saved
    local windows: {SavedWindow} = {}
    for id, view in pairs(state.views) do windows[#windows + 1] = {id = id, handle = view:handle()} end
    return {target = state.target, origin = state.origin, owner = state.owner, supervisor = state.supervisor,
        desktop = state.desktop, scenes = state.scenes, orders = state.orders, windows = windows,
        welcomed = state.welcomed, appearance = state.preferences, inputs = inputs}
end

local function place(state: State): string return state.target .. "/" .. state.desktop end

function M.scene(state: State): model.Scene
    local value = state.scenes[place(state)]
    if not value then
        value = model.new(state.width, state.height)
        state.scenes[place(state)] = value
    end
    if value.width ~= state.width or value.height ~= state.height then
        value = model.resize_screen(value, state.width, state.height)
        state.scenes[place(state)] = value
    end
    return value
end

function M.set_scene(state: State, value: model.Scene) state.scenes[place(state)] = value end

function M.order(state: State): {string}
    local value = state.orders[place(state)]
    if not value then
        value = {}
        state.orders[place(state)] = value
    end
    return value
end

function M.input_focus(state: State): string return M.scene(state).focus end

-- The focusing display sizes the app.
function M.focus(state: State, id: string)
    M.set_scene(state, model.focus(M.scene(state), id))
    state.sizes[id] = nil
end

function M.counts_of(instances: {client.Instance}): {[string]: integer}
    local counts: {[string]: integer} = {}
    for _, instance in ipairs(instances) do counts[instance.desktop] = (counts[instance.desktop] or 0) + 1 end
    return counts
end

function M.app_counts(state: State): {[string]: integer}
    return M.counts_of(state.running)
end

function M.current_alert(state: State): client.Alert?
    local alerts = state.alerts
    for _, instance in ipairs(state.running) do
        if instance.desktop == state.desktop and alerts[instance.id] and (alerts[instance.id].count > 0 or alerts[instance.id].failed or alerts[instance.id].installed) then return alerts[instance.id] end
    end
    for _, alert in pairs(alerts) do
        if alert.desktop == state.desktop and (alert.count > 0 or alert.failed or alert.installed) then return alert end
    end
    return nil
end

-- Only the node's own shell on its own node.
function M.shows_failures(state: State): boolean
    return state.own and state.target == state.origin
end

-- The machine name of node.
function M.node_name(state: State, node: string): string
    return state.machines[node] or "another bee"
end

function M.desktop_label(state: State): string
    local remote = state.target ~= state.origin
    local label = workspace_menu.describe(state.desktops, state.workspaces, state.desktop,
        workspace_menu.bar_machine(state.machines, state.target, remote)) or state.target
    if remote and not state.machines[state.target] then label = label .. " @ " .. state.target end
    return label
end

-- Closes views; placement stays in the scene.
function M.detach(state: State)
    for id, view in pairs(state.views) do
        view:close()
        state.views[id] = nil
    end
    state.updates, state.contents, state.sizes, state.revisions, state.attaching = {}, {}, {}, {}, {}
    copy.cancel(state.clip)
    state.capture, state.preview = nil, nil
end

function M.forget(state: State, id: string)
    local view = state.views[id]
    if view then view:close() end
    state.views[id], state.updates[id], state.contents[id], state.sizes[id], state.revisions[id], state.attaching[id] = nil, nil, nil, nil, nil, nil
    for value_desktop, value in pairs(state.scenes) do state.scenes[value_desktop] = model.remove(value, id) end
    for _, list in pairs(state.orders) do
        for index, item in ipairs(list) do
            if item == id then table.remove(list, index); break end
        end
    end
end

-- The size of a window's content, which its app draws for.
local function content_size(current: model.Scene, win: model.Window): (integer, integer)
    local body = layout.interior(win, layout.rectangle(current, win, nil, nil))
    return math.max(1, body.width), math.max(1, body.height)
end

-- contents holds the last frame each window accepted. A rejected frame keeps
-- its revision unread, so a later pane size can accept it.
function M.refresh(state: State, id: string)
    local view = state.views[id]
    if not view then return end
    local revision = state.revisions[id]
    local snapshot = revision and view:snapshot(revision) or view:snapshot()
    if not snapshot then return end
    local current = M.scene(state)
    for _, win in ipairs(current.windows) do
        if win.id == id then
            local width, height = content_size(current, win)
            if pane.fits(snapshot, width, height) then
                state.contents[id] = {rows = snapshot.rows, cursor = snapshot.cursor}
                state.revisions[id] = snapshot.revision
            end
        end
    end
end

-- Content sizes of a window opened on a terminal of width by height.
function M.window_sizes(width: integer, height: integer): client.WindowSizes
    local scene = model.add(model.new(width, height), "new", "new", "")
    local full = model.toggle_fullscreen(scene, "new")
    local window = layout.interior(scene.windows[1], scene.windows[1].bounds)
    local pane = layout.interior(full.windows[1], full.windows[1].bounds)
    return {window = {width = window.width, height = window.height}, pane = {width = pane.width, height = pane.height}}
end

-- Opens the Recent failures window on this desktop, or brings it forward.
function M.open_failures(state: State)
    local current = M.scene(state)
    for _, win in ipairs(current.windows) do
        if win.id == model.FAILURES then
            if win.mode == "collapsed" then M.set_scene(state, model.restore(current, win.id)) end
            M.focus(state, win.id)
            return
        end
    end
    M.forget(state, model.FAILURES)
    state.failures = state.failures or failures.new()
    M.set_scene(state, model.add(M.scene(state), model.FAILURES, model.FAILURES, failures.TITLE))
    local list = M.order(state)
    list[#list + 1] = model.FAILURES
end

function M.close_failures(state: State)
    M.forget(state, model.FAILURES)
    state.failures = nil
end

-- Whether the window's content is on screen.
function M.reads_failures(state: State): boolean
    if not state.failures or not M.shows_failures(state) then return false end
    for _, win in ipairs(model.visible(M.scene(state))) do
        if win.id == model.FAILURES then return win.mode ~= "collapsed" end
    end
    return false
end

-- The showing display sizes each app and draws its own window.
function M.fit(state: State)
    local current = M.scene(state)
    for _, win in ipairs(model.visible(current)) do
        local view = state.views[win.id]
        local panel = state.failures
        if win.id == model.FAILURES and panel and win.mode ~= "collapsed" and M.shows_failures(state) then
            local width, height = content_size(current, win)
            state.contents[win.id] = {rows = failures.draw(width, height, state.preferences, panel).rows}
        elseif view and win.mode ~= "collapsed" then
            local width, height = content_size(current, win)
            local size = tostring(width) .. "x" .. tostring(height)
            if state.sizes[win.id] ~= size then
                state.sizes[win.id] = size
                view:resize(width, height)
            end
            M.refresh(state, win.id)
        end
    end
end

function M.adopt(state: State, id: string, title: string, view: tty.Viewport)
    local previous = state.views[id]
    if previous then previous:close() end
    state.views[id] = view
    state.updates[id] = assert(view:updates())
    state.sizes[id] = nil
    state.contents[id] = {rows = {}}
    state.revisions[id] = nil
    local current = M.scene(state)
    local found = false
    for _, win in ipairs(current.windows) do
        if win.id == id then found = true end
    end
    if not found then
        local immersed = false
        for _, win in ipairs(current.windows) do
            if win.id == current.focus and win.mode == "fullscreen" then immersed = true end
        end
        local focused = state.focus_pending[id] == true or not immersed
        state.focus_pending[id] = nil
        if state.attention_pending[id] or state.alerts[id] then
            state.attention_pending[id] = nil
            M.set_scene(state, model.attend(model.add(current, id, id, title, nil, nil, false), id))
        else
            M.set_scene(state, model.add(current, id, id, title, nil, nil, focused))
        end
        local list = M.order(state)
        list[#list + 1] = id
    end
    if state.full[id] then
        state.full[id] = nil
        M.set_scene(state, model.toggle_fullscreen(M.scene(state), id))
    end
    M.refresh(state, id)
end

-- The size of the content of window id, when it shows any.
function M.body_size(state: State, id: string): (integer?, integer?)
    local current = M.scene(state)
    for _, win in ipairs(current.windows) do
        if win.id == id then return content_size(current, win) end
    end
    return nil, nil
end

function M.drags(state: State, id: string): boolean
    for _, instance in ipairs(state.running) do
        if instance.id == id then
            for _, app in ipairs(state.catalog) do if app.definition_id == instance.app then return app.drags == true end end
        end
    end
    return false
end

function M.descriptors(apps: {client.App}): {menu.Descriptor}
    local found: {menu.Descriptor} = {}
    for _, app in ipairs(apps) do found[#found + 1] = {definition_id = app.id, title = app.title, menus = app.menus, drags = app.drags} end
    return found
end

-- Instance and request of an app dialog.
function M.app_dialog_id(item: client.Dialog): string
    return M.APP_DIALOG .. item.id .. ":" .. item.request_id
end

return M

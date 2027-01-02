-- MIT. Calling a node over Hive and receiving its events.
local protocol = require("protocol")
local system = require("system")
local process = require("process")
local appearance = require("appearance")
local bounds = require("bounds")

-- The app's process on its node.
type Review = {title: string, approval_id: string}
type Instance = {review: Review?, id: string, app: string, title: string, desktop: string, pid: string, execution_id: string?}
-- id is the app instance; answers name request_id.
type Dialog = {id: string, request_id: string, kind: "confirm" | "text", title: string, message: string, accept: string, initial: string}
-- Placement of apps in the Start panel or desktop context menu.
type Menu = {id: string, title: string, location: "start" | "desktop", order: integer}
-- The app takes left drags in its window.
type App = {id: string, title: string, menus: {Menu}, drags: boolean}
-- A desktop works in one workspace on at most one display.
type Workspace = {id: string, path: string, label: string}
type Desktop = {id: string, title: string, workspace: string, shown: boolean}
-- revision orders events after the applied snapshot. opened and moved carry the
-- instance; closed id and problem; appearance, workspaces, catalog, title, dialog,
-- dialog_closed, attention (focus: give it the keyboard). problem on catalog or
-- snapshot: the app list is stale. failures asks display to show the node's kept
-- failures.
type Alert = {id: string, count: integer, title: string, approval_id: string, failed: boolean?, installed: boolean?, app: string?, desktop: string?, workspace: string?}
type Event = {review: Review?, changed: boolean?, alert: Alert?, kind: string, revision: integer, instance: Instance?, id: string?, appearance: appearance.Preferences?,
    workspaces: {Workspace}?, desktops: {Desktop}?, apps: {App}?, title: string?, dialog: Dialog?, attention: boolean?, problem: string?, focus: boolean?, display: string?}
-- owner is the node owner PID; supervisor's exit means the node stopped; desktop
-- is the watch's choice; revision is the last included event.
type State = {alerts: {Alert}?, node: string, owner: string, supervisor: string, revision: integer, home: string, desktop: string?, appearance: appearance.Preferences,
    apps: {App}, running: {Instance}, workspaces: {Workspace}, desktops: {Desktop}, dialogs: {Dialog}, problem: string?}

-- Content sizes of a window a display opens: framed and full pane.
type Size = {width: integer, height: integer}
type WindowSizes = {window: Size, pane: Size}

local M = {}
M.EVENTS = "bee.node.event"
M.TIMEOUT = "10s"
-- Hive-wide name prefix of node owners.
M.DIRECTORY = "bee.node/"

-- Hive nodes serving desktops, local first.
function M.nodes(): {string}
    local found: {string} = {}
    for _, member in ipairs(system.cluster.members() or {}) do
        if type(member.id) == "string" and process.registry.lookup(M.DIRECTORY .. member.id, process.registry.EVENTUAL) then
            found[#found + 1] = member.id
        end
    end
    return found
end

function M.member(event: unknown): string?
    local path = type(event) == "table" and event.path or nil
    return bounds.id(path)
end

-- Whether the node's owner holds its name, waiting up to TIMEOUT.
function M.serving(node: string): boolean
    return process.registry.lookup(M.DIRECTORY .. node, process.registry.EVENTUAL, {timeout = M.TIMEOUT}) ~= nil
end

function M.call(node: string, op: string, args: {[string]: unknown}): ({[string]: unknown}?, string?)
    local reply, call_error = protocol.call(node, "node." .. op, args, M.TIMEOUT)
    if not reply then return nil, call_error end
    if not reply.ok then return nil, reply.error or op .. " failed" end
    return reply.value or {}, nil
end

function M.review(value: unknown): Review?
    if type(value) ~= "table" then return nil end
    local id, title = bounds.id(value.approval_id), bounds.line(value.title, 160)
    if not id or not title then return nil end
    return {approval_id = id, title = title}
end
local function instance(value: unknown): Instance?
    if type(value) ~= "table" or type(value.id) ~= "string" or type(value.app) ~= "string"
        or type(value.title) ~= "string" or type(value.desktop) ~= "string" or type(value.pid) ~= "string" then
        return nil
    end
    return {review = M.review(value.review), id = value.id, app = value.app, title = value.title, desktop = value.desktop, pid = value.pid, execution_id = type(value.execution_id) == "string" and value.execution_id or nil}
end

function M.dialog(value: unknown): Dialog?
    if type(value) ~= "table" or type(value.id) ~= "string" or type(value.request_id) ~= "string"
        or (value.kind ~= "confirm" and value.kind ~= "text") or type(value.title) ~= "string"
        or type(value.message) ~= "string" or type(value.accept) ~= "string" or type(value.initial) ~= "string" then
        return nil
    end
    return {id = value.id, request_id = value.request_id, kind = value.kind, title = value.title, message = value.message,
        accept = value.accept, initial = value.initial}
end

function M.workspaces(value: unknown): {Workspace}
    local found: {Workspace} = {}
    if type(value) ~= "table" then return found end
    for _, item in ipairs(value) do
        if type(item) == "table" and type(item.id) == "string" and type(item.path) == "string" and type(item.label) == "string" then
            found[#found + 1] = {id = item.id, path = item.path, label = item.label}
        end
    end
    return found
end

function M.desktops(value: unknown): {Desktop}
    local found: {Desktop} = {}
    if type(value) ~= "table" then return found end
    for _, item in ipairs(value) do
        if type(item) == "table" and type(item.id) == "string" and type(item.title) == "string" and type(item.workspace) == "string" then
            found[#found + 1] = {id = item.id, title = item.title, workspace = item.workspace, shown = item.shown == true}
        end
    end
    return found
end

local function menus(value: unknown): {Menu}
    local found: {Menu} = {}
    if type(value) ~= "table" then return found end
    for _, item in ipairs(value) do
        if type(item) == "table" and type(item.id) == "string" and type(item.title) == "string"
            and (item.location == "start" or item.location == "desktop") and type(item.order) == "number" and math.tointeger(item.order) then
            found[#found + 1] = {id = item.id, title = item.title, location = item.location, order = assert(math.tointeger(item.order))}
        end
    end
    return found
end

function M.apps(value: unknown): {App}
    local apps: {App} = {}
    if type(value) ~= "table" then return apps end
    for _, item in ipairs(value) do
        if type(item) == "table" and type(item.id) == "string" and type(item.title) == "string" then
            apps[#apps + 1] = {id = item.id, title = item.title, menus = menus(item.menus), drags = item.drags == true}
        end
    end
    return apps
end

function M.alert(value: unknown): Alert?
    if type(value) ~= "table" or type(value.id) ~= "string" or type(value.count) ~= "number" or value.count < 0
        or value.count ~= math.floor(value.count) or type(value.title) ~= "string" or #value.title > 160
        or type(value.approval_id) ~= "string" then return nil end
    for _, name in ipairs({"app", "desktop", "workspace"}) do
        local field = value[name]
        if field ~= nil and (type(field) ~= "string" or #field == 0 or #field > 256 or field:find("%c")) then return nil end
    end
    return {id = value.id, count = math.floor(value.count), title = value.title:gsub("%c", " "), approval_id = value.approval_id,
        failed = value.failed == true, installed = value.installed == true, app = type(value.app) == "string" and value.app or nil,
        desktop = type(value.desktop) == "string" and value.desktop or nil,
        workspace = type(value.workspace) == "string" and value.workspace or nil}
end

local function size(value: unknown): Size?
    if type(value) ~= "table" or type(value.width) ~= "number" or type(value.height) ~= "number" then return nil end
    local width, height = math.tointeger(value.width), math.tointeger(value.height)
    if not width or not height or width < 1 or height < 1 then return nil end
    return {width = width, height = height}
end

function M.window_sizes(value: unknown): WindowSizes?
    if type(value) ~= "table" then return nil end
    local window, pane = size(value.window), size(value.pane)
    if not window or not pane then return nil end
    return {window = window, pane = pane}
end

function M.state(value: {[string]: unknown}): State?
    if type(value.node) ~= "string" or type(value.owner) ~= "string" or type(value.supervisor) ~= "string" or type(value.home) ~= "string"
        or type(value.revision) ~= "number" then
        return nil
    end
    local preferences = appearance.decode(value.appearance)
    if not preferences then return nil end
    local apps = M.apps(value.apps)
    local running: {Instance} = {}
    if type(value.running) == "table" then
        for _, item in ipairs(value.running) do
            local decoded = instance(item)
            if decoded then running[#running + 1] = decoded end
        end
    end
    local alerts: {Alert} = {}
    if type(value.alerts) == "table" then
        for _, raw in ipairs(value.alerts) do
            local alert = M.alert(raw)
            if alert then alerts[#alerts + 1] = alert end
        end
    end
    local desktop: string? = nil
    if type(value.desktop) == "string" then desktop = value.desktop end
    local dialogs: {Dialog} = {}
    if type(value.dialogs) == "table" then
        for _, item in ipairs(value.dialogs) do
            local decoded = M.dialog(item)
            if decoded then dialogs[#dialogs + 1] = decoded end
        end
    end
    return {node = value.node, owner = value.owner, supervisor = value.supervisor, revision = math.floor(value.revision), home = value.home, desktop = desktop,
        appearance = preferences,
        apps = apps, running = running, workspaces = M.workspaces(value.workspaces), desktops = M.desktops(value.desktops),
        dialogs = dialogs, alerts = alerts, problem = type(value.problem) == "string" and value.problem or nil}
end

function M.event(data: unknown): Event?
    if type(data) ~= "table" or type(data.kind) ~= "string" or type(data.revision) ~= "number" then return nil end
    local event: Event = {kind = data.kind, revision = math.floor(data.revision), instance = nil, id = nil, appearance = nil,
        workspaces = nil, desktops = nil, apps = nil, title = nil, dialog = nil}
    if data.kind == "opened" or data.kind == "moved" then
        event.instance = instance(data.instance)
        if not event.instance then return nil end
        event.id = event.instance.id
        if data.kind == "opened" and data.attention == true then event.attention = true end
    elseif data.kind == "closed" or data.kind == "dialog_closed" or data.kind == "attention" then
        if type(data.id) ~= "string" then return nil end
        event.id = data.id
        if data.alert ~= nil then event.alert = M.alert(data.alert); if not event.alert then return nil end end
        if data.changed == true then event.changed = true end
        if data.focus == true then event.focus = true end
        if data.kind == "closed" and type(data.problem) == "string" then event.problem = data.problem end
    elseif data.kind == "failures" then
        if type(data.display) ~= "string" then return nil end
        event.display = data.display
    elseif data.kind == "review" then
        if type(data.id) ~= "string" then return nil end
        event.id, event.review = data.id, M.review(data.review)
        if data.review ~= false and not event.review then return nil end
    elseif data.kind == "title" then
        if type(data.id) ~= "string" or type(data.title) ~= "string" then return nil end
        event.id, event.title = data.id, data.title
    elseif data.kind == "dialog" then
        event.dialog = M.dialog(data.dialog)
        if not event.dialog then return nil end
        event.id = event.dialog.id
    elseif data.kind == "appearance" then
        event.appearance = appearance.decode(data.appearance)
        if not event.appearance then return nil end
    elseif data.kind == "catalog" then
        if type(data.apps) ~= "table" then return nil end
        event.apps = M.apps(data.apps)
        if type(data.problem) == "string" then event.problem = data.problem end
    elseif data.kind == "workspaces" then
        if type(data.workspaces) ~= "table" or type(data.desktops) ~= "table" then return nil end
        event.workspaces, event.desktops = M.workspaces(data.workspaces), M.desktops(data.desktops)
    else
        return nil
    end
    return event
end

return M

-- MIT. Display requests about desktops and workspaces: watch, switch, add,
-- remove, retarget, rename and confirmed close, each validated and announced.
local process = require("process")
local workspaces = require("workspaces")
local protocol = require("protocol")
local confirmation = require("confirmation")
local seam = require("seam")
local client = require("client")
local node_state = require("node_state")
local private_check = require("private_check")
local apps = require("apps")
local M = {}
type State = node_state.State

-- Creates the first desktop in the node's folder when none.
function M.node_desktops(state: State): ({workspaces.Desktop}?, string?)
    local desktops, err = workspaces.desktops()
    if not desktops then return nil, err end
    if #desktops > 0 then return desktops, nil end
    local created, create_error = workspaces.create_desktop(state.home_id, nil)
    if not created then return nil, create_error end
    return {created}, nil
end

-- A desktop no display shows, created when all are shown.
local function free_desktop(state: State): (string?, string?)
    local desktops, err = M.node_desktops(state)
    if not desktops then return nil, err end
    local shown: {[string]: boolean} = {}
    for _, desktop in pairs(state.watchers) do shown[desktop] = true end
    for _, desktop in ipairs(desktops) do
        if not shown[desktop.id] then return desktop.id, nil end
    end
    local created, create_error = workspaces.create_desktop(state.home_id, nil)
    if not created then return nil, create_error end
    return created.id, nil
end

-- Shows the asked desktop unless shown elsewhere; strict requires it free. A
-- display of this node says whether it shows the node's kept failures.
function M.watch(state: State, caller: string, desktop: unknown, strict: unknown, sizes: unknown, failures: unknown): protocol.Reply
    if strict ~= nil and type(strict) ~= "boolean" then
        return protocol.fail("watch strict must be a boolean")
    end
    local chosen: string? = nil
    if strict == true then
        if type(desktop) ~= "string" or desktop == "" or #desktop > 160 or desktop:find("%c") then
            return protocol.fail("watch needs a desktop identifier")
        end
        local found, lookup_err = workspaces.desktop(desktop)
        if not found then
            if lookup_err and lookup_err ~= "no desktop " .. desktop then
                return protocol.fail("check desktop: " .. lookup_err)
            end
            return protocol.fail("no such desktop")
        end
        if node_state.shown_elsewhere(state, desktop, caller) then
            return protocol.fail("that desktop is shown on another display")
        end
        chosen = desktop
    elseif type(desktop) == "string" and workspaces.desktop(desktop) and not node_state.shown_elsewhere(state, desktop, caller) then
        chosen = desktop
    end
    if not chosen then
        local free, err = free_desktop(state)
        if not free then return protocol.fail("choose desktop: " .. tostring(err)) end
        chosen = free
    end
    if not state.watchers[caller] then
        local monitored, monitor_error = process.monitor(caller)
        if not monitored then return protocol.fail("watch: " .. tostring(monitor_error)) end
    end
    state.watchers[caller] = chosen or ""
    state.window_sizes[caller] = client.window_sizes(sizes)
    state.failure_displays[caller] = (failures == true and protocol.node_of(caller) == state.node) or nil
    node_state.announce_workspaces(state)
    local value = node_state.snapshot(state, caller)
    value.desktop = chosen
    seam.hold("bee.node.service.desktop_chosen")
    return protocol.ok(value)
end

function M.leave(state: State, caller: string): protocol.Reply
    if state.watchers[caller] then
        state.watchers[caller], state.window_sizes[caller], state.failure_displays[caller] = nil, nil, nil
        process.unmonitor(caller)
        node_state.announce_workspaces(state)
    end
    return protocol.ok({})
end

-- Records the desktop a display shows and its window sizes.
function M.show(state: State, caller: string, desktop: unknown, sizes: unknown): protocol.Reply
    if not state.watchers[caller] then return protocol.fail("show needs a watching display") end
    if type(desktop) ~= "string" or not workspaces.desktop(desktop) then return protocol.fail("no such desktop") end
    if node_state.shown_elsewhere(state, desktop, caller) then return protocol.fail("that desktop is shown on another display") end
    state.window_sizes[caller] = client.window_sizes(sizes) or state.window_sizes[caller]
    if state.watchers[caller] == desktop then return protocol.ok({desktop = desktop}) end
    state.watchers[caller] = desktop
    node_state.broadcast(state, {kind = "catalog"})
    node_state.announce_workspaces(state)
    return protocol.ok({desktop = desktop})
end

-- For the app calling from its window: whether the display showing it is one
-- that shows the node's kept failures, and with open that display opens them.
function M.failures(state: State, caller: string, open: unknown): protocol.Reply
    local id = state.by_pid[caller]
    local instance = id and state.instances[id] or nil
    if not instance then return protocol.fail("failures are asked for from an app window") end
    local display: string? = nil
    for pid, desktop in pairs(state.watchers) do
        if desktop == instance.desktop and state.failure_displays[pid] then display = pid end
    end
    if display and open == true then node_state.broadcast(state, {kind = "failures", display = display}) end
    return protocol.ok({own = display ~= nil})
end

function M.add_workspace(state: State, path: unknown, label: unknown): protocol.Reply
    if type(path) ~= "string" or not workspaces.absolute(path) then return protocol.fail("a workspace needs an absolute path") end
    local name: string? = nil
    if type(label) == "string" and label ~= "" then name = label end
    -- The path through links and lexically must stay clear of private state.
    local private = private_check.inside(path) or private_check.inside(workspaces.normalize(path))
    if private then return protocol.fail(private) end
    local workspace, err = workspaces.ensure(path, name)
    if not workspace then return protocol.fail(err or "workspace not added") end
    node_state.announce_workspaces(state)
    return protocol.ok({workspace = workspace.id, path = workspace.path})
end

-- The node's own folder stays.
function M.remove_workspace(state: State, id: unknown): protocol.Reply
    if type(id) ~= "string" or not workspaces.workspace(id) then return protocol.fail("no such workspace") end
    if id == state.home_id then return protocol.fail("the node's own folder stays a workspace") end
    for _, desktop in ipairs(workspaces.desktops() or {}) do
        if desktop.workspace_id == id then return protocol.fail(desktop.title .. " works in that workspace") end
    end
    local removed, err = workspaces.remove_workspace(id)
    if not removed then return protocol.fail(err or "workspace not removed") end
    node_state.announce_workspaces(state)
    return protocol.ok({workspace = id})
end

local function scoped_desktop(id: string, scope_workspace: string?): (workspaces.Desktop?, string?)
    local desktop = workspaces.desktop(id)
    if scope_workspace then
        if not desktop or desktop.workspace_id ~= scope_workspace then
            return nil, "desktop is not available in the authorized workspace"
        end
        return desktop, nil
    end
    if not desktop then return nil, "no such desktop" end
    return desktop, nil
end

-- Repeated agent requests return the first desktop.
function M.create(state: State, workspace_id: unknown, title: unknown, request: workspaces.Request?, scope_workspace: string?): protocol.Reply
    local folder = scope_workspace or state.home_id
    if workspace_id ~= nil then
        if type(workspace_id) ~= "string" then return protocol.fail("no such workspace") end
        if scope_workspace and workspace_id ~= scope_workspace then
            return protocol.fail("workspace is outside the authorized workspace")
        end
        if not workspaces.workspace(workspace_id) then return protocol.fail("no such workspace") end
        folder = workspace_id
    elseif scope_workspace and not workspaces.workspace(scope_workspace) then
        return protocol.fail("no such workspace")
    end
    local name: string? = nil
    if type(title) == "string" and title ~= "" then name = title end
    local desktop, err, existing = workspaces.create_desktop(folder, name, request)
    if not desktop then return protocol.fail(err or "desktop not added") end
    if scope_workspace and desktop.workspace_id ~= scope_workspace then
        return protocol.fail("desktop is not available in the authorized workspace")
    end
    if not existing then node_state.announce_workspaces(state) end
    return protocol.ok({desktop = desktop.id, title = desktop.title, workspace = desktop.workspace_id, existing = existing == true})
end

function M.use_workspace(state: State, id: unknown, workspace_id: unknown, scope_workspace: string?): protocol.Reply
    if type(id) ~= "string" then return protocol.fail("no such desktop") end
    local _, desktop_error = scoped_desktop(id, scope_workspace)
    if desktop_error then return protocol.fail(desktop_error) end
    if type(workspace_id) ~= "string" then return protocol.fail("no such workspace") end
    if scope_workspace and workspace_id ~= scope_workspace then
        return protocol.fail("workspace is outside the authorized workspace")
    end
    if not workspaces.workspace(workspace_id) then return protocol.fail("no such workspace") end
    local used, err = workspaces.use_workspace(id, workspace_id)
    if not used then return protocol.fail(err or "workspace not used") end
    node_state.broadcast(state, {kind = "catalog"})
    node_state.announce_workspaces(state)
    return protocol.ok({desktop = id, workspace = workspace_id})
end

function M.rename(state: State, id: unknown, title: unknown, scope_workspace: string?): protocol.Reply
    if type(id) ~= "string" then return protocol.fail("no such desktop") end
    local _, desktop_error = scoped_desktop(id, scope_workspace)
    if desktop_error then return protocol.fail(desktop_error) end
    if type(title) ~= "string" or title == "" then return protocol.fail("a desktop needs a title") end
    local renamed, err = workspaces.rename_desktop(id, title)
    if not renamed then return protocol.fail(err or "desktop not renamed") end
    node_state.announce_workspaces(state)
    return protocol.ok({desktop = id, title = title})
end

local function desktop_target(state: State, id: string): {[string]: unknown}?
    local desktop = workspaces.desktop(id)
    if not desktop then return nil end
    local apps: {{[string]: unknown}} = {}
    for _, instance in pairs(state.instances) do
        if instance.desktop == id then apps[#apps + 1] = {instance_id = instance.id, execution_id = instance.execution_id, definition_id = instance.app, revision = instance.revision} end
    end
    table.sort(apps, function(a, b) return tostring(a.instance_id) < tostring(b.instance_id) end)
    return {desktop_id = id, workspace_id = desktop.workspace_id, title = desktop.title, apps = apps}
end

-- Opens or withdraws the close confirmation for a display.
function M.confirmation(state: State, display: string, args: {[string]: unknown}): protocol.Reply
    local id = args.id
    if type(id) ~= "string" then return protocol.fail("confirmation needs a desktop") end
    if not state.watchers[display] then return protocol.fail("a desktop close is confirmed on a watching display") end
    if args.operation == "cancel" then
        local pending = type(args.approval_id) == "string" and state.desktop_reviews[args.approval_id] or nil
        if not pending or pending.display ~= display then return protocol.fail("no such desktop confirmation") end
        local canceled, err = confirmation.cancel(pending.review)
        if not canceled then return protocol.fail(err or "withdrawal failed") end
        state.desktop_reviews[tostring(args.approval_id)] = nil
        return protocol.ok({})
    end
    local target = desktop_target(state, id)
    local desktop = workspaces.desktop(id)
    if not target or not desktop then return protocol.fail("no such desktop") end
    local review = confirmation.new({workspace_id = desktop.workspace_id, origin = {app_id = "bee.shell:shell", instance_id = id}})
    local opened, err = confirmation.open(review, "desktop.close", target, "dialog", "Close desktop", "Close " .. desktop.title .. " and stop its apps?")
    if not opened then return protocol.fail(err or "confirmation failed") end
    local approval_id = assert(review.pending).view.approval_id
    state.desktop_reviews[tostring(approval_id)] = {review = review, display = display, desktop = id}
    return protocol.ok({approval_id = approval_id})
end

-- Removes a confirmed desktop not shown by any display.
function M.close(state: State, display: string, args: {[string]: unknown}): protocol.Reply
    local id, approval_id, gesture = args.id, args.approval_id, args.gesture
    if type(id) ~= "string" or not workspaces.desktop(id) then return protocol.fail("no such desktop") end
    for _, desktop in pairs(state.watchers) do
        if desktop == id then return protocol.fail("a display shows that desktop") end
    end
    if type(approval_id) ~= "string" then return protocol.fail("closing a desktop needs the person's confirmation") end
    local pending, target = state.desktop_reviews[approval_id], desktop_target(state, id)
    if not pending or not target or pending.display ~= display or pending.desktop ~= id then
        return protocol.fail("desktop confirmation is unavailable")
    end
    if gesture ~= "enter" and gesture ~= "space" and gesture ~= "click" then return protocol.fail("confirmation gesture is invalid") end
    local accepted, accept_error = confirmation.accept(pending.review, target, gesture)
    if not accepted then return protocol.fail(accept_error or "confirmation failed") end
    state.desktop_reviews[approval_id] = nil
    for _, instance in pairs(state.instances) do
        if instance.desktop == id then
            local stopped = apps.stop(state, instance)
            if not stopped.ok then return stopped end
        end
    end
    local removed, err = workspaces.remove_desktop(id)
    if not removed then return protocol.fail(err or "desktop not removed") end
    node_state.announce_workspaces(state)
    return protocol.ok({desktop = id})
end

return M

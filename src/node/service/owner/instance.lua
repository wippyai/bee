-- MIT. Launch an application execution into a new or retained viewport. A new
-- viewport takes the size of the window that will show it, so the app's first
-- frame is laid out for that window.
local process = require("process")
local registry = require("registry")
local tty = require("tty")
local uuid = require("uuid")
local appearance = require("appearance")
local client = require("client")
local application = require("application")
local workspaces = require("workspaces")
local canonical = require("canonical")
local handover = require("handover")
local seam = require("seam")
local M = {}
type Instance = handover.Instance
type AppAlias = handover.AppAlias
local words = handover.words

function M.start(id: string, app: string, desktop_id: string, app_args: {[string]: unknown}, workspace_id: string?, retained: Instance?, current: appearance.Preferences, size: client.Size?, attest: (string, string, string) -> (AppAlias?, string?), retire: (AppAlias) -> ()): (Instance?, string?)
    local before_version, version_error = registry.current_version()
    if not before_version then return nil, "registry version: " .. tostring(version_error) end
    local entry, entry_error = registry.get(app)
    if not entry then return nil, "unknown app " .. app .. ": " .. tostring(entry_error) end
    local definition, problem = application.definition(app, entry)
    if not definition then return nil, problem end
    local digest, digest_error = canonical.digest(entry)
    if not digest then return nil, digest_error end
    local desktop, desktop_error = workspaces.desktop(desktop_id)
    if not desktop then return nil, desktop_error end
    local workspace, workspace_error = workspaces.workspace(workspace_id or desktop.workspace_id)
    if not workspace then return nil, workspace_error end
    -- A granted folder is judged again at every start: a link in it may have
    -- been changed since the application was installed.
    local private = application.private_refusal(definition.process, workspace.id)
    if private then return nil, definition.title .. " is not started: " .. private end
    local view, view_error = retained and retained.view or nil, nil
    if not view then
        view, view_error = tty.viewport({width = size and size.width, height = size and size.height,
            page = appearance.page(current.theme, definition.terminal)})
    end
    if not view then return nil, "viewport: " .. tostring(view_error) end
    local function abandon() if not retained then view:close() end end
    local grant = assert(view:grant())
    local actor, actor_error = application.actor(workspace.id, id, definition, 1)
    if not actor then
        abandon()
        return nil, actor_error
    end
    local scope, scope_problem = application.scope(definition, workspace.id)
    if not scope then
        abandon()
        return nil, scope_problem
    end
    local alias, alias_error = attest(definition.process, workspace.id, actor:id())
    if not alias then
        abandon()
        return nil, alias_error
    end
    local function rollback(reason: string): (Instance?, string?)
        retire(alias)
        abandon()
        return nil, reason
    end
    seam.hold("bee.node.service.launch", {id = id, app = app})
    local version, current_version_error = registry.current_version()
    if not version then return rollback("registry version: " .. tostring(current_version_error)) end
    local current_entry, current_entry_error = registry.get(app)
    if not current_entry then
        return rollback(errors.is(current_entry_error, errors.NOT_FOUND) and "application changed before launch" or tostring(current_entry_error))
    end
    local current_digest, current_digest_error = canonical.digest(current_entry)
    if not current_digest then return rollback(current_digest_error or "application definition digest failed") end
    if version:string() ~= before_version:string() or current_digest ~= digest then
        return rollback("application changed before launch")
    end
    local owner_pid = tostring(process.pid())
    local token = tostring(uuid.v7())
    local execution_id = tostring(uuid.v7())
    local options: {[string]: unknown} = {appearance = current, owner = owner_pid, args = app_args, desktop = desktop.id,
        workspace = {id = workspace.id, path = workspace.path, label = workspace.label},
        version = 1, broker_pid = owner_pid, workspace_pid = owner_pid, workspace_id = workspace.id, instance_id = id, view_id = id,
        definition_id = definition.process, execution_generation = 1, execution_id = execution_id, definition_revision = definition.revision,
        registry_revision = version:string(), launch_token = token, resume_schema = definition.resume_schema,
        resume_state = type(app_args.resume_state) == "string" and app_args.resume_state or "", arguments = words(app_args)}
    -- The host context names the workspace; the functions an app calls
    -- authorize workspace-bound operations by it, never by the request.
    -- Spawn linked and monitored atomically in the owner process so an
    -- immediate startup failure still delivers EXIT/LINK_DOWN to the owner.
    local pid, spawn_error = process.with_options({terminal = grant}):with_context({["bee.workspace_id"] = workspace.id})
        :with_actor(actor):with_scope(scope)
        :spawn_linked_monitored(definition.process, "bee:workers", options)
    if not pid then return rollback("start " .. app .. ": " .. tostring(spawn_error)) end
    local instance: Instance = {id = id, app = app, title = definition.title, desktop = desktop.id, workspace = workspace.id,
        view = view, pid = tostring(pid),
        terminal = definition.terminal, execution_id = execution_id, token = token, negotiate = false, closing = nil, dialog = nil, args = app_args,
        resume_schema = definition.resume_schema, singleton = definition.singleton, revision = definition.revision,
        definition = digest, update_target = retained and digest or nil, alias = alias,
        request = retained and retained.request or nil}
    return instance, nil
end

return M

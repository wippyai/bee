-- MIT. The workspace tool: an agent sees and arranges this machine's folders,
-- desktops and windows through the node owner's own operations, as the
-- authenticated agent. Desktops and windows it makes carry its key, so the
-- same setup run again finds what the first run made, and it closes only the
-- windows it opened. Remote machines are rejected until separately implemented.
local security = require("security")
local system = require("system")
local bounds = require("bounds")
local client = require("client")
local machines = require("machines")
local arguments = require("arguments")

type Object = {[string]: unknown}
type Reply = {ok: boolean, value: Object?, error: {code: string, message: string}?}

local AGENTS = "bee.harness.app:app"
local TERMINAL = "bee.apps.terminal.app:app"
local INBOX = "bee.approvals.inbox.app:app"
local MAX_KEY_BYTES = 64
local NO_AGENT_ARGS: {[string]: boolean} = {
    [TERMINAL] = true,
    [AGENTS] = true,
    [INBOX] = true,
}
local FIELDS: {[string]: {string}} = {
    list = {}, folder_add = {"path", "label"}, desktop_create = {"title", "workspace", "key"},
    desktop_rename = {"desktop", "title"}, desktop_workspace = {"desktop", "workspace"},
    window_open = {"desktop", "key", "app", "session", "arguments"}, window_move = {"window", "desktop"}, window_close = {"window"},
}

local function fail(code: string, message: string): Reply
    return {ok = false, value = nil, error = {code = code, message = message}}
end

local function succeed(value: Object): Reply
    return {ok = true, value = value, error = nil}
end

local function is_absolute(path: string): boolean
    return path:sub(1, 1) == "/" or path:match("^%a:[/\\]") ~= nil or path:sub(1, 2) == "\\\\"
end

-- owner runs one node operation on node; a refusal is the owner's words.
local function owner(node: string, op: string, args: Object): (Object?, Reply?)
    local value, err = client.call(node, op, args)
    if not value then
        local message = tostring(err)
        if message:find("was not opened by this agent", 1, true) then return nil, fail("DENIED", message) end
        if message:find("not found", 1, true) then return nil, fail("NOT_FOUND", message) end
        if message:find("already used for another window", 1, true) then return nil, fail("CONFLICT", message) end
        return nil, fail("FAILED", message)
    end
    return value, nil
end

local function window_of(item: Object, sessions: {[string]: string}, agent: string): Object
    return {id = item.id, app = item.app, title = item.title, desktop = item.desktop, session = sessions[tostring(item.id)],
        yours = item.opener == agent}
end

local function list(node: string, agent: string): Reply
    local state, failure = owner(node, "list", {})
    if not state then return assert(failure) end
    local agents, agents_failure = owner(node, "instances", {app = AGENTS})
    if not agents then return assert(agents_failure) end
    local sessions: {[string]: string} = {}
    for _, raw in ipairs(bounds.array(agents.instances, 4096) or {}) do
        local item = bounds.object(raw)
        local words = item and bounds.array(item.arguments, 16)
        if item and words and words[1] == "--session" and type(words[2]) == "string" then sessions[tostring(item.id)] = words[2] end
    end
    local windows: {Object} = {}
    for _, raw in ipairs(bounds.array(state.running, 4096) or {}) do
        local item = bounds.object(raw)
        if item then windows[#windows + 1] = window_of(item, sessions, agent) end
    end
    local names = machines.read()
    local peers: {Object} = {}
    for id, name in pairs(names) do peers[#peers + 1] = {node = id, name = name} end
    table.sort(peers, function(a: Object, b: Object): boolean return tostring(a.node) < tostring(b.node) end)
    return succeed({node = node, machine = names[node], home = state.home, workspaces = state.workspaces,
        desktops = state.desktops, windows = windows, machines = peers})
end

local function window_open(node: string, agent: string, request: Object): Reply
    local desktop = bounds.id(request.desktop)
    local key = bounds.id(request.key)
    if not desktop then return fail("INVALID", "desktop must be a desktop identifier") end
    if not key or #key > MAX_KEY_BYTES then return fail("INVALID", "key must be a bounded identifier") end
    local app, session = request.app, request.session
    if (app == nil) == (session == nil) then return fail("INVALID", "window_open takes app or session") end
    local literal = arguments.decode(request.arguments == nil and {} or request.arguments)
    if not literal then return fail("INVALID", "arguments must be bounded literal strings") end
    local target: string? = nil
    if session ~= nil then
        local ref = bounds.line(session, 256)
        if not ref or not ref:match("^bs:[^:%s]+:[^:%s]+:[^:%s]+$") or #literal > 0 then
            return fail("INVALID", "session must be a session reference, opened without arguments")
        end
        target, literal = AGENTS, {"--session", ref}
    else
        target = bounds.id(app)
        if not target then return fail("INVALID", "app must be an application identifier") end
        if NO_AGENT_ARGS[target] and #literal > 0 then
            return fail("INVALID", target .. " does not accept arguments through the workspace tool")
        end
    end
    local opened, failure = owner(node, "open", {app = target, desktop = desktop, args = {arguments = literal},
        opener = agent, request = key})
    if not opened then return assert(failure) end
    return succeed({window = opened.id, app = opened.app, title = opened.title, desktop = opened.desktop, existing = opened.existing == true})
end

local function local_call(node: string, agent: string, operation: string, request: Object): Reply
    if operation == "list" then return list(node, agent) end
    if operation == "window_open" then return window_open(node, agent, request) end
    if operation == "folder_add" then
        local path = bounds.line(request.path, 4096)
        if not path or not is_absolute(path) then return fail("INVALID", "path must be an absolute single-line path") end
        local label: string? = nil
        if request.label ~= nil then
            label = bounds.line(request.label, 80)
            if not label then return fail("INVALID", "label must be a non-empty single-line string") end
        end
        local added, failure = owner(node, "workspace_add", {path = path, label = label})
        if not added then return assert(failure) end
        return succeed({workspace = added.workspace, path = added.path or path})
    end
    if operation == "desktop_create" then
        local workspace = bounds.id(request.workspace)
        local title = bounds.line(request.title, 80)
        local key = bounds.id(request.key)
        if not workspace then return fail("INVALID", "workspace must be a workspace identifier") end
        if not title then return fail("INVALID", "title must be a non-empty single-line string") end
        if not key or #key > MAX_KEY_BYTES then return fail("INVALID", "key must be a bounded identifier") end
        local created, failure = owner(node, "desktop_create", {workspace = workspace, title = title,
            opener = agent, request = key})
        if not created then return assert(failure) end
        return succeed({desktop = created.desktop, title = created.title, workspace = created.workspace, existing = created.existing == true})
    end
    if operation == "desktop_rename" then
        local desktop = bounds.id(request.desktop)
        local title = bounds.line(request.title, 80)
        if not desktop then return fail("INVALID", "desktop must be a desktop identifier") end
        if not title then return fail("INVALID", "title must be a non-empty single-line string") end
        local renamed, failure = owner(node, "desktop_rename", {id = desktop, title = title})
        if not renamed then return assert(failure) end
        return succeed({desktop = renamed.desktop, title = renamed.title})
    end
    if operation == "desktop_workspace" then
        local desktop = bounds.id(request.desktop)
        local workspace = bounds.id(request.workspace)
        if not desktop then return fail("INVALID", "desktop must be a desktop identifier") end
        if not workspace then return fail("INVALID", "workspace must be a workspace identifier") end
        local used, failure = owner(node, "desktop_workspace", {id = desktop, workspace = workspace})
        if not used then return assert(failure) end
        return succeed({desktop = used.desktop, workspace = used.workspace})
    end
    if operation == "window_move" then
        local window = bounds.id(request.window)
        local desktop = bounds.id(request.desktop)
        if not window then return fail("INVALID", "window must be a window identifier") end
        if not desktop then return fail("INVALID", "desktop must be a desktop identifier") end
        local moved, failure = owner(node, "move", {id = window, desktop = desktop})
        if not moved then return assert(failure) end
        return succeed({window = moved.id, desktop = moved.desktop})
    end
    local window = bounds.id(request.window)
    if not window then return fail("INVALID", "window must be a window identifier") end
    local closed, failure = owner(node, "close", {id = window, opener = agent})
    if not closed then return assert(failure) end
    return succeed({window = closed.id, closing = closed.closing == true})
end

local function handle(raw: unknown): Reply
    local request = bounds.object(raw)
    local operation = request and bounds.line(request.operation, 32)
    local fields = operation and FIELDS[operation]
    if not request or not operation or not fields then return fail("INVALID", "unknown workspace operation") end
    local allowed: {string} = {"operation", "node"}
    for _, name in ipairs(fields) do allowed[#allowed + 1] = name end
    local extra = bounds.fields(request, allowed)
    if extra then return fail("INVALID", extra) end
    local actor = security.actor()
    local agent = actor and actor:id() or ""
    if agent == "" then return fail("DENIED", "the workspace tool needs an authenticated agent") end
    local here = assert(system.node.id())
    local node = here
    if request.node ~= nil then
        local named = bounds.id(request.node)
        if not named then return fail("INVALID", "node must be a machine identifier") end
        node = named
    end
    if node ~= here then return fail("UNAVAILABLE", "remote workspace control is not yet implemented") end
    return local_call(node, agent, operation, request)
end

return {handle = handle}

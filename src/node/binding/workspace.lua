-- MIT. The workspace tool: an agent sees and arranges a machine's folders,
-- desktops and windows through the node owner's own operations, as the
-- authenticated agent. Desktops and windows it makes carry its key, so the
-- same setup run again finds what the first run made, and it closes only the
-- windows it opened. Another machine is reached through the Hive, where that
-- machine's allowance for agents of this one decides.
local security = require("security")
local system = require("system")
local uuid = require("uuid")
local bounds = require("bounds")
local client = require("client")
local machines = require("machines")
local arguments = require("arguments")
local hive = require("hive")

type Object = {[string]: unknown}
type Reply = {ok: boolean, value: Object?, error: {code: string, message: string}?}

local AGENTS = "bee.harness.app:app"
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

-- owner runs one node operation on node; a refusal is the owner's words.
local function owner(node: string, op: string, args: Object): (Object?, Reply?)
    local value, err = client.call(node, op, args)
    if not value then return nil, fail("FAILED", tostring(err)) end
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
    local app, session = request.app, request.session
    if (app == nil) == (session == nil) then return fail("INVALID", "window_open takes app or session") end
    local literal = arguments.decode(request.arguments == nil and {} or request.arguments)
    if not literal then return fail("INVALID", "arguments must be bounded literal strings") end
    if session ~= nil then
        local ref = bounds.id(session)
        if not ref or not ref:match("^bs:[^:]+:[^:]+:[^:]+$") or #literal > 0 then
            return fail("INVALID", "session must be a session reference, opened without arguments")
        end
        app, literal = AGENTS, {"--session", ref}
    end
    local opened, failure = owner(node, "open", {app = app, desktop = request.desktop, args = {arguments = literal},
        opener = agent, request = request.key})
    if not opened then return assert(failure) end
    return succeed({window = opened.id, app = opened.app, title = opened.title, desktop = opened.desktop, existing = opened.existing == true})
end

local function local_call(node: string, agent: string, operation: string, request: Object): Reply
    if operation == "list" then return list(node, agent) end
    if operation == "window_open" then return window_open(node, agent, request) end
    if operation == "folder_add" then
        local added, failure = owner(node, "workspace_add", {path = request.path, label = request.label})
        if not added then return assert(failure) end
        return succeed({workspace = added.workspace, path = request.path})
    end
    if operation == "desktop_create" then
        local created, failure = owner(node, "desktop_create", {workspace = request.workspace, title = request.title,
            opener = agent, request = request.key})
        if not created then return assert(failure) end
        return succeed({desktop = created.desktop, title = created.title, workspace = created.workspace, existing = created.existing == true})
    end
    if operation == "desktop_rename" then
        local renamed, failure = owner(node, "desktop_rename", {id = request.desktop, title = request.title})
        if not renamed then return assert(failure) end
        return succeed({desktop = renamed.desktop, title = renamed.title})
    end
    if operation == "desktop_workspace" then
        local used, failure = owner(node, "desktop_workspace", {id = request.desktop, workspace = request.workspace})
        if not used then return assert(failure) end
        return succeed({desktop = used.desktop, workspace = used.workspace})
    end
    if operation == "window_move" then
        local moved, failure = owner(node, "move", {id = request.window, desktop = request.desktop})
        if not moved then return assert(failure) end
        return succeed({window = moved.id, desktop = moved.desktop})
    end
    local closed, failure = owner(node, "close", {id = request.window, opener = agent})
    if not closed then return assert(failure) end
    return succeed({window = closed.id, closing = closed.closing == true})
end

-- peer asks node's owner through the Hive as this agent; node runs the call
-- only under the allowance its person gave agents of this machine.
local function peer(node: string, request: Object): Reply
    local forwarded: Object = {}
    for name, value in pairs(request) do forwarded[name] = value end
    local key = bounds.id(request.key)
    forwarded.operation_key = (key and (tostring(request.operation) .. ":" .. key)) or tostring(uuid.v7())
    local value, err, code = hive.call({node = node, application = AGENTS, service = "workspace", operation = "workspace",
        arguments = forwarded, idempotency_key = forwarded.operation_key})
    local reply = bounds.object(value)
    if err or not reply or type(reply.ok) ~= "boolean" then return fail(code or "UNAVAILABLE", err or "the machine gave no reply") end
    return reply :: Reply
end

local function handle(raw: unknown): Reply
    local request = bounds.object(raw)
    local operation = request and bounds.line(request.operation, 32)
    local fields = operation and FIELDS[operation]
    if not request or not operation or not fields then return fail("INVALID", "unknown workspace operation") end
    local allowed: {string} = {"operation", "node", "operation_key"}
    for _, name in ipairs(fields) do allowed[#allowed + 1] = name end
    local extra = bounds.fields(request, allowed)
    if extra then return fail("INVALID", extra) end
    local actor = security.actor()
    local agent = actor and actor:id() or ""
    if agent == "" then return fail("DENIED", "the workspace tool needs an authenticated agent") end
    local here = assert(system.node.id())
    local node = request.node == nil and here or bounds.id(request.node)
    if not node then return fail("INVALID", "node must be a machine identifier") end
    if node ~= here then return peer(node, request) end
    return local_call(node, agent, operation, request)
end

return {handle = handle}

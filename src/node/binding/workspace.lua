-- MIT. The workspace tool: an agent sees and arranges a machine's folders,
-- desktops and windows through the node owner's operations, as the
-- authenticated agent. Desktops and windows it makes carry its key, so the
-- same setup run again finds what the first run made, and it closes only the
-- windows it opened. Remote machines are authorized on the target node through
-- Hive host exposure and Needs you.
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
local TERMINAL = "bee.apps.terminal.app:app"
local INBOX = "bee.approvals.inbox.app:app"
local REMOTE_APP = "bee.gateway.app:app"
local REMOTE_SERVICE = "workspace"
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
        if message:find("was not opened by this agent", 1, true)
            or message:find("not available in the authorized workspace", 1, true)
            or message:find("outside the authorized workspace", 1, true) then
            return nil, fail("DENIED", message)
        end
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

local function list(node: string, agent: string, scope_workspace: string?): Reply
    local list_args: Object = scope_workspace and {scope_workspace = scope_workspace} or {}
    local state, failure = owner(node, "list", list_args)
    if not state then return assert(failure) end
    local agents, agents_failure = owner(node, "instances", {app = AGENTS, scope_workspace = scope_workspace})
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

type ValidatedWindowOpen = {desktop: string, key: string, target: string, literal: {string}, wire: Object}

local function validate_window_open(request: Object): (ValidatedWindowOpen?, Reply?)
    local desktop = bounds.id(request.desktop)
    local key = bounds.id(request.key)
    if not desktop then return nil, fail("INVALID", "desktop must be a desktop identifier") end
    if not key or #key > MAX_KEY_BYTES then return nil, fail("INVALID", "key must be a bounded identifier") end
    local app, session = request.app, request.session
    if (app == nil) == (session == nil) then return nil, fail("INVALID", "window_open takes app or session") end
    local literal = arguments.decode(request.arguments == nil and {} or request.arguments)
    if not literal then return nil, fail("INVALID", "arguments must be bounded literal strings") end
    local wire: Object = {desktop = desktop, key = key}
    local target: string? = nil
    if session ~= nil then
        local ref = bounds.line(session, 256)
        if not ref or not ref:match("^bs:[^:%s]+:[^:%s]+:[^:%s]+$") or #literal > 0 then
            return nil, fail("INVALID", "session must be a session reference, opened without arguments")
        end
        target, literal = AGENTS, {"--session", ref}
        wire.session = ref
    else
        target = bounds.id(app)
        if not target then return nil, fail("INVALID", "app must be an application identifier") end
        if NO_AGENT_ARGS[target] and #literal > 0 then
            return nil, fail("INVALID", target .. " does not accept arguments through the workspace tool")
        end
        wire.app = target
        if request.arguments ~= nil then wire.arguments = literal end
    end
    return {desktop = desktop, key = key, target = target, literal = literal, wire = wire}, nil
end

-- validate checks one operation's arguments at the boundary and returns clean
-- wire arguments without node or caller identity fields.
local function validate(operation: string, request: Object): (Object?, Reply?)
    if operation == "list" then return {}, nil end
    if operation == "window_open" then
        local checked, failure = validate_window_open(request)
        if not checked then return nil, failure end
        return checked.wire, nil
    end
    if operation == "folder_add" then
        local path = bounds.line(request.path, 4096)
        if not path or not is_absolute(path) then return nil, fail("INVALID", "path must be an absolute single-line path") end
        local wire: Object = {path = path}
        if request.label ~= nil then
            local label = bounds.line(request.label, 80)
            if not label then return nil, fail("INVALID", "label must be a non-empty single-line string") end
            wire.label = label
        end
        return wire, nil
    end
    if operation == "desktop_create" then
        local workspace = bounds.id(request.workspace)
        local title = bounds.line(request.title, 80)
        local key = bounds.id(request.key)
        if not workspace then return nil, fail("INVALID", "workspace must be a workspace identifier") end
        if not title then return nil, fail("INVALID", "title must be a non-empty single-line string") end
        if not key or #key > MAX_KEY_BYTES then return nil, fail("INVALID", "key must be a bounded identifier") end
        return {workspace = workspace, title = title, key = key}, nil
    end
    if operation == "desktop_rename" then
        local desktop = bounds.id(request.desktop)
        local title = bounds.line(request.title, 80)
        if not desktop then return nil, fail("INVALID", "desktop must be a desktop identifier") end
        if not title then return nil, fail("INVALID", "title must be a non-empty single-line string") end
        return {desktop = desktop, title = title}, nil
    end
    if operation == "desktop_workspace" then
        local desktop = bounds.id(request.desktop)
        local workspace = bounds.id(request.workspace)
        if not desktop then return nil, fail("INVALID", "desktop must be a desktop identifier") end
        if not workspace then return nil, fail("INVALID", "workspace must be a workspace identifier") end
        return {desktop = desktop, workspace = workspace}, nil
    end
    if operation == "window_move" then
        local window = bounds.id(request.window)
        local desktop = bounds.id(request.desktop)
        if not window then return nil, fail("INVALID", "window must be a window identifier") end
        if not desktop then return nil, fail("INVALID", "desktop must be a desktop identifier") end
        return {window = window, desktop = desktop}, nil
    end
    if operation == "window_close" then
        local window = bounds.id(request.window)
        if not window then return nil, fail("INVALID", "window must be a window identifier") end
        return {window = window}, nil
    end
    return nil, fail("INVALID", "unknown workspace operation")
end

-- execute runs one validated workspace operation against the local node owner.
-- When scope_workspace is set (remote calls), reads and writes are restricted
-- atomically by the node owner to that workspace, and window_move requires
-- the caller to have opened the window.
local function execute(node: string, agent: string, operation: string, request: Object, scope_workspace: string?): Reply
    local fields = FIELDS[operation]
    if not fields then return fail("INVALID", "unknown workspace operation") end
    local extra = bounds.fields(request, fields)
    if extra then return fail("INVALID", extra) end
    if operation == "list" then return list(node, agent, scope_workspace) end
    if operation == "window_open" then
        local checked, invalid = validate_window_open(request)
        if not checked then return assert(invalid) end
        if scope_workspace ~= nil and checked.wire.session ~= nil then
            local sn, sw = tostring(checked.wire.session):match("^bs:([^:%s]+):([^:%s]+):[^:%s]+$")
            if sn ~= node or sw ~= scope_workspace then
                return fail("DENIED", "session is outside the authorized workspace")
            end
        end
        local opened, failure = owner(node, "open", {app = checked.target, desktop = checked.desktop,
            args = {arguments = checked.literal}, opener = agent, request = checked.key,
            scope_workspace = scope_workspace})
        if not opened then return assert(failure) end
        return succeed({window = opened.id, app = opened.app, title = opened.title, desktop = opened.desktop, existing = opened.existing == true})
    end
    local wire, invalid = validate(operation, request)
    if not wire then return assert(invalid) end
    if operation == "folder_add" then
        local added, failure = owner(node, "workspace_add", {path = wire.path, label = wire.label})
        if not added then return assert(failure) end
        return succeed({workspace = added.workspace, path = added.path or wire.path})
    end
    if operation == "desktop_create" then
        local created, failure = owner(node, "desktop_create", {workspace = wire.workspace, title = wire.title,
            opener = agent, request = wire.key, scope_workspace = scope_workspace})
        if not created then return assert(failure) end
        return succeed({desktop = created.desktop, title = created.title, workspace = created.workspace, existing = created.existing == true})
    end
    if operation == "desktop_rename" then
        local renamed, failure = owner(node, "desktop_rename", {id = wire.desktop, title = wire.title,
            scope_workspace = scope_workspace})
        if not renamed then return assert(failure) end
        return succeed({desktop = renamed.desktop, title = renamed.title})
    end
    if operation == "desktop_workspace" then
        local used, failure = owner(node, "desktop_workspace", {id = wire.desktop, workspace = wire.workspace,
            scope_workspace = scope_workspace})
        if not used then return assert(failure) end
        return succeed({desktop = used.desktop, workspace = used.workspace})
    end
    if operation == "window_move" then
        local moved, failure = owner(node, "move", {id = wire.window, desktop = wire.desktop,
            opener = scope_workspace ~= nil and agent or nil, scope_workspace = scope_workspace})
        if not moved then return assert(failure) end
        return succeed({window = moved.id, desktop = moved.desktop})
    end
    local closed, failure = owner(node, "close", {id = wire.window, opener = agent, scope_workspace = scope_workspace})
    if not closed then return assert(failure) end
    return succeed({window = closed.id, closing = closed.closing == true})
end

-- resolve_target resolves an explicit machine identifier or name before any
-- Hive dispatch, rejecting unknown, display-only and ambiguous targets.
local function resolve_target(raw_node: unknown, here: string): (string?, Reply?)
    if raw_node == nil then return here, nil end
    local named = bounds.id(raw_node)
    if not named then return nil, fail("INVALID", "node must be a machine identifier") end
    if named == here then return here, nil end
    local members = machines.members()
    local bees = machines.bees(members)
    if bounds.member(named, bees) then return named, nil end
    local names = machines.resolve(members)
    local matched: {string} = {}
    for id, name in pairs(names) do
        if name:lower() == named:lower() then matched[#matched + 1] = id end
    end
    if #matched > 1 then
        table.sort(matched)
        return nil, fail("INVALID", "machine name " .. named .. " is ambiguous: use one of the node ids " .. table.concat(matched, ", "))
    end
    if #matched == 1 then return matched[1], nil end
    return nil, fail("NOT_FOUND", "unknown Bee machine: " .. named)
end

-- remote_call dispatches one validated workspace operation to target through
-- the Hive host exposure so the target owner authorizes and executes it.
local function remote_call(target: string, operation: string, wire: Object): Reply
    local payload: Object = {}
    for key, value in pairs(wire) do payload[key] = value end
    local operation_key: string? = nil
    if operation ~= "list" then
        operation_key = tostring(uuid.v7())
        payload.operation_key = operation_key
    end
    local result, err, code = hive.call({node = target, application = REMOTE_APP, service = REMOTE_SERVICE,
        operation = operation, arguments = payload, timeout = client.TIMEOUT, idempotency_key = operation_key})
    if err ~= nil then
        local message = tostring(err)
        if message:find("idempotency key names different", 1, true) then return fail("CONFLICT", message) end
        return fail(code or "FAILED", message)
    end
    local reply = bounds.object(result)
    if not reply or type(reply.ok) ~= "boolean" then return fail("FAILED", "invalid remote workspace reply") end
    if reply.ok then
        local value = bounds.object(reply.value)
        if not value then return fail("FAILED", "invalid remote workspace reply") end
        return succeed(value)
    end
    local fault = bounds.object(reply.error)
    local fault_code = fault and bounds.id(fault.code) or "FAILED"
    local fault_message = fault and bounds.text(fault.message, 4096) or "remote workspace call failed"
    return fail(fault_code, fault_message)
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
    local target, target_failure = resolve_target(request.node, here)
    if not target then return assert(target_failure) end
    local wire, invalid = validate(operation, request)
    if not wire then return assert(invalid) end
    if target ~= here then return remote_call(target, operation, wire) end
    return execute(here, agent, operation, wire)
end

return {handle = handle, execute = execute, validate = validate, resolve_target = resolve_target, FIELDS = FIELDS}

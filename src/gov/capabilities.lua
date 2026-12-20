-- SPDX-License-Identifier: MIT
-- Host capability realization, grant records, runtime gateway enforcement,
-- and attempt elevation. Applications receive dedicated SQLite databases,
-- bounded workspace folders, pinned executors, and host-generated policies.
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local clock = require("clock")
local capability_model = require("capability_model")
local registry = require("registry")
local security = require("security")
local contract = require("contract")
local http_client = require("http_client")
local agent_tool = require("agent_tool")

local M = {}
M.SCHEMA = "bee.governance-capability-grants@1"
M.PREFIX = "bee.gov.grants:"
M.VOLUME_PREFIX = "bee.gov.grants:volume."
M.DATABASE_PREFIX = "bee.gov.grants:database."
M.EXECUTOR_PREFIX = "bee.gov.grants:executor."
M.DATABASE_ROOT = "${env:bee.capability:app_database_root}"
M.EXEC_PATH = "${env:bee.capability:exec_path}"
M.CONTRACT_CALL = "bee.gov:contract_call"
M.HTTP_REQUEST = "bee.gov:http_request"
M.GRANTED_RESOURCES = "bee.gov:granted_resources"
M.ELEVATION_REVISION = "bee.capability-request@1"
M.MAX_TTL_MS = 86400000
M.DEFAULT_TTL_MS = 3600000
M.MAX_BODY = 1048576
M.MAX_RESPONSE = 4194304

local PRIVATE_ROOT = ".wippy"
local PRIVATE_PREFIX = ".wippy/"
local DATABASE_FILE_PATTERN = "^" .. (M.DATABASE_ROOT:gsub("%p", "%%%0")) .. "/[0-9a-f]+%.db$"
local EXPRESSION_CAPABILITIES: {[string]: boolean} = {
    ["agents.launch"] = true, ["process.exec"] = true, ["workspace.files.watch"] = true,
}
local SESSIONS_EXPRESSION = '(action == "bee.sessions.remote") || (action == "funcs.call" && resource == "bee.hive.binding:call")'
    .. ' || (action == "contract.get" && resource in ["bee.threads.sessions:contract", "bee.threads.sessions:catalog"])'
    .. ' || (action == "contract.open" && resource in ["bee.threads.sessions:contract", "bee.threads.sessions:catalog", "bee.threads.sessions.binding:owner_binding", "bee.threads.sessions.binding:catalog_binding"])'
    .. ' || (action == "contract.call" && resource in ["open", "run", "send", "get", "list", "history", "await", "join", "cancel", "close"])'
    .. ' || (action == "funcs.call" && resource in ["bee.threads.sessions.binding:open", "bee.threads.sessions.binding:run", "bee.threads.sessions.binding:send", "bee.threads.sessions.binding:get", "bee.threads.sessions.binding:list", "bee.threads.sessions.binding:history", "bee.threads.sessions.binding:await", "bee.threads.sessions.binding:join", "bee.threads.sessions.binding:cancel", "bee.threads.sessions.binding:close", "bee.threads.sessions.binding:catalog"])'

type Object = {[string]: unknown}
type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown}
type FolderRoot = {root_ref: string, directory: string, base: string?, subpath: string}
type RequiredFolder = {root_ref: string, path: string, subpath: string}
type Caller = {actor_id: string, workspace_id: string, definition_id: string}
type Proposal = {
    capabilities: {capability_model.Grant}, policies: {Object},
    volumes: {Object}, databases: {Object}, executors: {Object},
    folder: FolderRoot?, thread_access: string, digest: string,
}
type Installed = {
    schema_revision: string, overlay_owner: string, workspace_id: string, application: string,
    capabilities: {capability_model.Grant}, policies: {Object}, thread_access: string,
    digest: string, approval_id: string, revision: integer, artifact_digest: string?,
    version: string?, volumes: {Object}?, databases: {Object}?, executors: {Object}?,
    folder: FolderRoot?, record_digest: string,
}
type Change = {before: capability_model.Grant?, after: capability_model.Grant?}
type DiffReview = {
    added: {Change}, widened: {Change}, narrowed: {Change}, removed: {Change}, changed: {Change},
    requires_approval: boolean, revocation: capability_model.Revocation,
    lines: {string}, resolved: {string}, delta: {string},
}
type ElevationRequest = {
    capability: string, template_revision: integer, parameters: capability_model.Parameters,
    parameters_digest: string, ttl_ms: integer, idempotency_key: string?,
    operations: {capability_model.Grant}, wording: string,
    thread_id: string, attempt_id: string, action_id: string,
    grant_source: string?, grant_access: string?, tools: {string},
}
type RequestItem = {
    application: string, package: string, capability: string,
    parameters: {[string]: string | {string}}, reason: string,
    catalog_revision: integer, template_revision: integer,
}

local function fail(code: string, message: string): Reply
    return {ok = false, error = {code = code, message = message}, value = nil}
end

local function succeed(value: unknown): Reply
    return {ok = true, error = nil, value = value}
end

local function digest_val(value: unknown): string?
    local bytes = canonical.encode(value)
    return bytes and hash.sha256(bytes) or nil
end

local function hex(value: string): (string?, string?)
    local d, err = hash.sha256(value)
    if not d then return nil, tostring(err or "measure grant identity") end
    return d, nil
end

function M.reserved(raw: unknown): boolean
    return type(raw) == "string" and raw:sub(1, #M.PREFIX) == M.PREFIX
end

function M.expression(capability: unknown): boolean
    return type(capability) == "string" and EXPRESSION_CAPABILITIES[capability] == true
end

function M.record_id(owner_raw: unknown): string?
    local owner = bounds.id(owner_raw)
    local suffix = owner and hash.sha256(owner) or nil
    return suffix and (M.PREFIX .. "record." .. suffix) or nil
end

-- Subpath and workspace folder derivation.
local function subpath_segments(value: unknown): ({string}?, string?)
    if type(value) ~= "string" or #value == 0 or #value > 160 or value:find("%c") then
        return nil, "workspace subpath is malformed"
    end
    if value == "." then return nil, "workspace subpath exposes private state" end
    local normalized = bounds.subpath(value, 160)
    if not normalized or normalized == "" then return nil, "workspace subpath is malformed" end
    local result: {string} = {}
    for seg in normalized:gmatch("[^/]+") do
        if not seg:match("^[A-Za-z0-9_.-]+$") then return nil, "workspace subpath is malformed" end
        result[#result + 1] = seg
    end
    if #result == 0 then return nil, "workspace subpath is malformed" end
    return result, nil
end

function M.verify_subpath(raw: unknown): (string?, string?)
    local parts, err = subpath_segments(raw)
    if not parts then return nil, err end
    local path = table.concat(parts, "/")
    if path == PRIVATE_ROOT or path:sub(1, #PRIVATE_PREFIX) == PRIVATE_PREFIX then
        return nil, "workspace subpath is private"
    end
    return path, nil
end

local function decode_folder(raw: unknown): (FolderRoot?, string?)
    local v = bounds.object(raw)
    if not v then return nil, "workspace folder is unavailable" end
    local root_ref, directory, base, subpath = v.root_ref, v.directory, v.base, v.subpath
    if type(root_ref) ~= "string" or type(directory) ~= "string" then return nil, "workspace folder is malformed" end
    if not root_ref:match("^[a-z][a-z0-9_.]*:[A-Za-z0-9_.-]+$") or #root_ref > 160
        or #directory == 0 or #directory > 512 or directory:find("%c")
        or directory:find("${", 1, true) or directory:find("\\", 1, true)
        or (base ~= nil and base ~= "project") or type(subpath) ~= "string" then
        return nil, "workspace folder is malformed"
    end
    for seg in directory:gmatch("[^/]+") do
        if seg == ".." or seg == PRIVATE_ROOT then return nil, "workspace folder is malformed" end
    end
    if subpath ~= "" then
        local parts = subpath_segments(subpath)
        if not parts then return nil, "workspace folder is malformed" end
        for _, seg in ipairs(parts) do
            if seg == PRIVATE_ROOT then return nil, "workspace folder is private" end
        end
    end
    local selected_base: string? = base == "project" and "project" or nil
    return {root_ref = root_ref, directory = directory, base = selected_base, subpath = subpath}, nil
end

local function workspace_prefix(root: FolderRoot): string
    local dir = ""
    if root.directory:sub(-1) == "/" then dir = root.directory
    elseif root.directory ~= "." then dir = root.directory .. "/" end
    return root.subpath == "" and dir or (dir .. root.subpath .. "/")
end

function M.rooted(requests: {unknown}): boolean
    for _, raw in ipairs(requests) do
        local req = bounds.object(raw)
        local cap = req and req.capability or nil
        if type(cap) == "string" and (cap:sub(1, 16) == "workspace.files." or cap == "process.exec") then
            return true
        end
    end
    return false
end

function M.folder_id(app_raw: unknown, subpath_raw: unknown): (string?, string?)
    local ns = type(app_raw) == "string" and (app_raw :: string):match("^([a-z][a-z0-9_.]*):[A-Za-z0-9_.-]+$") or nil
    if not ns or #(app_raw :: string) > 160 then return nil, "file grant application is invalid" end
    local subpath, err = M.verify_subpath(subpath_raw)
    if not subpath then return nil, err end
    return ns .. ":" .. subpath:gsub("/", "."), nil
end

function M.volume(app_raw: unknown, folder_raw: unknown, subpath_raw: unknown, writable_raw: unknown): (Object?, string?)
    local id, id_err = M.folder_id(app_raw, subpath_raw)
    if not id then return nil, id_err end
    local root, root_err = decode_folder(folder_raw)
    if not root then return nil, root_err end
    local subpath = assert(M.verify_subpath(subpath_raw))
    if writable_raw ~= nil and type(writable_raw) ~= "boolean" then return nil, "file grant mode is invalid" end
    local writable = writable_raw == true
    return {
        id = id, kind = "fs.directory", meta = {comment = "Host-created workspace file grant folder"},
        data = {directory = workspace_prefix(root) .. subpath, base = root.base, auto_init = writable, readonly = not writable, mode = writable and "0700" or "0500"},
    }, nil
end

function M.watch_volume_id(owner_raw: unknown, folder_raw: unknown, subpath_raw: unknown): (string?, string?)
    if type(owner_raw) ~= "string" or #owner_raw == 0 or #owner_raw > 160 then return nil, "file grant owner is invalid" end
    local root, root_err = decode_folder(folder_raw)
    if not root then return nil, root_err end
    local subpath, sub_err = M.verify_subpath(subpath_raw)
    if not subpath then return nil, sub_err end
    local rel = root.subpath == "" and subpath or (root.subpath .. "/" .. subpath)
    local suffix, err = hex("watch\n" .. owner_raw .. "\n" .. root.root_ref .. "\n" .. rel)
    if not suffix then return nil, err end
    return M.VOLUME_PREFIX .. suffix, nil
end

function M.watch_volume(app_raw: unknown, owner_raw: unknown, folder_raw: unknown, subpath_raw: unknown): (Object?, string?)
    local fid, ferr = M.folder_id(app_raw, subpath_raw)
    if not fid then return nil, ferr end
    local id, ierr = M.watch_volume_id(owner_raw, folder_raw, subpath_raw)
    if not id then return nil, ierr end
    local root = assert(decode_folder(folder_raw))
    local subpath = assert(M.verify_subpath(subpath_raw))
    return {
        id = id, kind = "fs.directory", meta = {comment = "Host-created workspace watch source", watch_for = fid},
        data = {directory = workspace_prefix(root) .. subpath, base = root.base, auto_init = false, readonly = false, mode = "0500"},
    }, nil
end

function M.required_folders(folder_raw: unknown, volumes: {unknown}): ({RequiredFolder}?, string?)
    local root, err = decode_folder(folder_raw)
    if not root then return nil, err end
    local prefix = workspace_prefix(root)
    local found: {RequiredFolder} = {}
    local seen: {[string]: boolean} = {}
    for _, raw in ipairs(volumes) do
        local vol = bounds.object(raw)
        local data = vol and bounds.object(vol.data) or nil
        local dir = data and data.directory or nil
        if not data or type(dir) ~= "string" or type(data.auto_init) ~= "boolean" then
            return nil, "generated capability volume is invalid"
        end
        if data.auto_init == false and not seen[dir] then
            local subpath = dir:sub(#prefix + 1)
            if dir:sub(1, #prefix) ~= prefix or M.verify_subpath(subpath) ~= subpath then
                return nil, "generated capability volume lies outside the workspace folder"
            end
            seen[dir] = true
            found[#found + 1] = {
                root_ref = root.root_ref,
                path = root.subpath == "" and subpath or (root.subpath .. "/" .. subpath),
                subpath = subpath,
            }
        end
    end
    return found, nil
end

local function process_relative(root: FolderRoot, subpath_raw: unknown): (string?, string?)
    if subpath_raw == "." then return root.subpath, nil end
    local subpath, err = M.verify_subpath(subpath_raw)
    if not subpath then return nil, err end
    return root.subpath == "" and subpath or (root.subpath .. "/" .. subpath), nil
end

local function literal_command(raw: unknown): string?
    if type(raw) ~= "string" or #raw == 0 or #raw > 160 or raw:find('["\\%c]') then return nil end
    return raw
end

function M.executor_id(owner_raw: unknown, folder_raw: unknown, subpath_raw: unknown, cmd_raw: unknown): (string?, string?)
    if type(owner_raw) ~= "string" or #owner_raw == 0 or #owner_raw > 160 then return nil, "process grant owner is invalid" end
    local root, rerr = decode_folder(folder_raw)
    if not root then return nil, rerr end
    local rel, rel_err = process_relative(root, subpath_raw)
    local cmd = literal_command(cmd_raw)
    if not rel or not cmd then return nil, rel_err or "process grant command is invalid" end
    local suffix, err = hex(owner_raw .. "\n" .. root.root_ref .. "\n" .. rel .. "\n" .. cmd)
    if not suffix then return nil, err end
    return M.EXECUTOR_PREFIX .. suffix, nil
end

function M.executor(owner_raw: unknown, folder_raw: unknown, subpath_raw: unknown, cmd_raw: unknown): (Object?, string?)
    local id, ierr = M.executor_id(owner_raw, folder_raw, subpath_raw, cmd_raw)
    if not id then return nil, ierr end
    local root = assert(decode_folder(folder_raw))
    local rel = assert(process_relative(root, subpath_raw))
    local dir = rel == "" and root.directory or (workspace_prefix({root_ref = root.root_ref, directory = root.directory, base = root.base, subpath = ""}) .. rel)
    return {
        id = id, kind = "exec.native", meta = {comment = "Host-created executor for one approved command"},
        data = {default_work_dir = dir, default_env = {PATH = M.EXEC_PATH}},
    }, nil
end

function M.database_file(file: unknown): boolean
    return type(file) == "string" and file:find(DATABASE_FILE_PATTERN) ~= nil
end

local function db_name(raw: unknown): (string?, string?)
    if type(raw) ~= "string" or not raw:match("^[A-Za-z][A-Za-z0-9_]*$") or #raw > 64 then
        return nil, "application database name is invalid"
    end
    return raw, nil
end

function M.database_id(owner_raw: unknown, name_raw: unknown): (string?, string?)
    if type(owner_raw) ~= "string" or #owner_raw == 0 or #owner_raw > 160 then return nil, "database grant owner is invalid" end
    local valid, err = db_name(name_raw)
    if not valid then return nil, err end
    local suffix, herr = hex(owner_raw .. "\n" .. valid)
    if not suffix then return nil, herr end
    return M.DATABASE_PREFIX .. suffix, nil
end

function M.database(owner_raw: unknown, name_raw: unknown): (Object?, string?)
    local id, ierr = M.database_id(owner_raw, name_raw)
    local valid, verr = db_name(name_raw)
    if not id or not valid then return nil, ierr or verr end
    local suffix, herr = hex(owner_raw .. "\n" .. valid)
    if not suffix then return nil, herr end
    return {
        id = id, kind = "db.sql.sqlite", meta = {comment = "Host-provisioned application database"},
        data = {file = M.DATABASE_ROOT .. "/" .. suffix .. ".db"},
    }, nil
end

local function plain_policy(id: string, actions: {string}, resources: unknown, comment: string): Object
    return {id = id, kind = "security.policy", meta = {comment = comment},
        data = {policy = {actions = actions, resources = resources, effect = "allow"}}}
end

function M.file_policy(app_raw: unknown, folder_raw: unknown, subpath_raw: unknown, writable_raw: unknown, pid: unknown): (Object?, string?)
    local vol, err = M.volume(app_raw, folder_raw, subpath_raw, writable_raw)
    local id = bounds.id(pid)
    if not vol or not id then return nil, err or "file grant policy identity is invalid" end
    return plain_policy(id, {"fs.get"}, {tostring(vol.id)}, "Host-generated workspace file grant"), nil
end

function M.watch_policy(app_raw: unknown, folder_raw: unknown, subpath_raw: unknown, pid: unknown): (Object?, string?)
    local vol, err = M.volume(app_raw, folder_raw, subpath_raw, false)
    local id = bounds.id(pid)
    if not vol or not id then return nil, err or "watch grant policy identity is invalid" end
    return plain_policy(id, {"fs.get", "ioevents.watch"}, {tostring(vol.id)}, "Host-generated workspace watch grant"), nil
end

function M.database_policy(owner_raw: unknown, name_raw: unknown, pid: unknown): (Object?, string?)
    local db, err = M.database(owner_raw, name_raw)
    local id = bounds.id(pid)
    if not db or not id then return nil, err or "database grant policy identity is invalid" end
    return plain_policy(id, {"db.get", "funcs.call"}, {tostring(db.id), M.GRANTED_RESOURCES}, "Host-generated isolated application database grant"), nil
end

function M.process_policy(owner_raw: unknown, folder_raw: unknown, subpath_raw: unknown, cmd_raw: unknown, pid: unknown): (Object?, string?)
    local ex, err = M.executor(owner_raw, folder_raw, subpath_raw, cmd_raw)
    local id, cmd = bounds.id(pid), literal_command(cmd_raw)
    if not ex or not id or not cmd then return nil, err or "process grant policy identity is invalid" end
    local expr = '(action == "funcs.call" && resource == "' .. M.GRANTED_RESOURCES .. '")'
        .. ' || (action == "exec.get" && resource == "' .. tostring(ex.id) .. '") || (action == "exec.run"'
        .. ' && meta.executor == "' .. tostring(ex.id) .. '" && meta.work_dir == "" && len(meta.env_names) == 0'
        .. ' && (resource == "' .. cmd .. '" || resource startsWith "' .. cmd .. ' "))'
    return {
        id = id, kind = "security.policy.expr", meta = {comment = "Host-generated approved command grant"},
        data = {policy = {actions = {"funcs.call", "exec.get", "exec.run"}, resources = "*", expression = expr, effect = "allow"}},
    }, nil
end

-- Realize one resolved capability grant into host entries.
type Generated = {policy: Object, volumes: {Object}?, database: Object?, executor: Object?}

local function realize_grant(owner: string, grant: capability_model.Grant, id: string, folder: unknown, app: string): (Generated?, string?)
    local scope = grant.scope
    local cap, op, res = grant.capability, grant.operation, grant.resource
    if cap == "threads.read" and op == "threads.read" and res == "threads" and scope.scope == "owned" then
        return {policy = plain_policy(id, {"funcs.call"}, {"bee.threads.binding:get", "bee.threads.binding:list", "bee.threads.binding:read_after"}, "Host-generated owned thread read grant")}, nil
    elseif (cap == "workspace.files.read" or cap == "workspace.files.write") and (op == "files.read" or op == "files.write") and res == "workspace" and type(scope.subpath) == "string" then
        local w = cap == "workspace.files.write"
        local vol, verr = M.volume(app, folder, scope.subpath, w)
        local pol, perr = vol and M.file_policy(app, folder, scope.subpath, w, id) or nil
        if not vol or not pol then return nil, verr or perr or "workspace file grant is not installable" end
        return {policy = pol, volumes = {vol}}, nil
    elseif cap == "workspace.files.watch" and op == "files.watch" and res == "workspace" and type(scope.subpath) == "string" then
        local vol, verr = M.volume(app, folder, scope.subpath, false)
        local wvol, werr = M.watch_volume(app, owner, folder, scope.subpath)
        local pol, perr = M.watch_policy(app, folder, scope.subpath, id)
        if not vol or not wvol or not pol then return nil, verr or werr or perr or "workspace watch grant is not installable" end
        return {policy = pol, volumes = {vol, wvol}}, nil
    elseif cap == "app.database" and op == "database.use" and res == scope.name and type(scope.name) == "string" then
        local db, derr = M.database(owner, scope.name)
        local pol, perr = db and M.database_policy(owner, scope.name, id) or nil
        if not db or not pol then return nil, derr or perr or "application database grant is not installable" end
        return {policy = pol, database = db}, nil
    elseif cap == "process.exec" and op == "process.exec" and type(scope.subpath) == "string" then
        local ex, eerr = M.executor(owner, folder, scope.subpath, res)
        local pol, perr = ex and M.process_policy(owner, folder, scope.subpath, res, id) or nil
        if not ex or not pol then return nil, eerr or perr or "process grant is not installable" end
        return {policy = pol, executor = ex}, nil
    elseif cap == "threads.message" and op == "threads.message" and res == "threads" and scope.scope == "children" then
        return {policy = plain_policy(id, {"funcs.call"}, {"bee.threads.binding:send", "bee.threads.binding:notify"}, "Host-generated child thread message grant")}, nil
    elseif cap == "agents.launch" and op == "agents.launch" and res == "managed_agents" then
        local defs = capability_model.strings(scope.definitions)
        if not defs then return nil, "resolved agent definition list is malformed" end
        local names: {string} = {}
        for _, ref in ipairs(defs) do
            if not ref:match("^[A-Za-z0-9_.:-]+$") then return nil, "resolved agent definition name is malformed" end
            names[#names + 1] = '"' .. ref .. '"'
        end
        table.sort(names)
        local expr = SESSIONS_EXPRESSION .. ' || (action == "bee.harness.launch" && resource in [' .. table.concat(names, ", ") .. '])'
        return {policy = {id = id, kind = "security.policy.expr", meta = {comment = "Host-generated managed agent session grant"},
            data = {policy = {actions = {"contract.get", "contract.open", "contract.call", "funcs.call", "bee.harness.launch", "bee.sessions.remote"}, resources = "*", expression = expr, effect = "allow"}}}}, nil
    elseif cap == "agent.tools" and op == "agent.tools" then
        local tools = capability_model.strings(scope.tools)
        if not tools then return nil, "resolved agent tool list is malformed" end
        return {policy = plain_policy(id, {"funcs.call"}, tools, "Host-generated agent tool grant")}, nil
    elseif cap == "contract.call" and op == "contract.call" then
        return {policy = plain_policy(id, {"funcs.call"}, {M.CONTRACT_CALL}, "Host-generated contract gateway grant")}, nil
    elseif cap == "http.api" and op == "http.request" then
        return {policy = plain_policy(id, {"funcs.call"}, {M.HTTP_REQUEST}, "Host-generated HTTP gateway grant")}, nil
    elseif cap == "hive.call" and op == "hive.call" then
        return {policy = plain_policy(id, {"funcs.call"}, {"bee.hive.binding:call"}, "Host-generated Hive call grant")}, nil
    elseif cap == "hive.expose" and op == "hive.expose" then
        local ops = capability_model.strings(scope.operations)
        if not ops then return nil, "resolved Hive operation list is malformed" end
        return {policy = {id = id, kind = "security.policy", meta = {comment = "Host-generated Hive operation exposure grant"},
            data = {groups = {"bee.security.hive:hive_exposure_scope"}, policy = {actions = {"hive.expose." .. res}, resources = ops, effect = "allow"}}}}, nil
    elseif next(scope) == nil then
        if cap == "hive.view" and op == "hive.view" and res == "cluster" then
            return {policy = plain_policy(id, {"system.read"}, {"cluster"}, "Host-generated Hive membership view grant")}, nil
        elseif cap == "desktop.application_stop" and op == "desktop.application_stop" and res == "applications" then
            return {policy = plain_policy(id, {"system.read"}, {"hosts", "memory", "goroutines", "supervisor"}, "Host-generated host process inspection grant")}, nil
        elseif cap == "hub.manage" and op == "hub.manage" and res == "components" then
            return {policy = plain_policy(id, {"bee.hub.read", "bee.hub.manage"}, "*", "Host-generated Hub management grant")}, nil
        elseif app == "bee.apps.library.app:app" and cap == "hub.self_update" and op == "hub.self_update" and res == "bee/bee" then
            return {policy = plain_policy(id, {"bee.hub.self_update"}, {"bee/bee"}, "Host-generated Bee deployment self-update grant")}, nil
        elseif cap == "gov.delivery.manage" and op == "gov.delivery.manage" and res == "overlays" then
            return {policy = plain_policy(id, {"bee.gov.delivery.manage"}, "*", "Host-generated delivery management grant")}, nil
        elseif cap == "gov.delivery.activate" and op == "gov.delivery.activate" and res == "overlays" then
            return {policy = plain_policy(id, {"bee.gov.delivery.activate"}, "*", "Host-generated delivery activation grant")}, nil
        end
    end
    return nil, "capability has no application-installable enforcement"
end

function M.installable(operations: {capability_model.Grant}): (boolean?, string?)
    if #operations ~= 1 then return nil, "capability template needs unsupported policy count" end
    local folder: FolderRoot = {root_ref = "bee.resources:capability_check", directory = ".", subpath = ""}
    local gen, err = realize_grant("capability_check", operations[1], M.PREFIX .. "policy.check", folder, "capability_check:app")
    if not gen then return nil, err or "capability has no application-installable enforcement" end
    return true, nil
end

local function policy_id(owner: string, app: string, cap: string, params: unknown): string?
    local suffix = digest_val({owner = owner, application = app, capability = cap, parameters = params})
    return suffix and (M.PREFIX .. "policy." .. suffix) or nil
end

local function digest_shape(caps: {Object}, pols: {Object}, vols: {Object}, dbs: {Object}, exs: {Object}, folder: unknown): Object
    local s: Object = {capabilities = caps, policies = pols, thread_access = "none"}
    if #vols > 0 then s.volumes = vols end
    if #exs > 0 then s.executors = exs end
    if #vols > 0 or #exs > 0 then s.folder = folder end
    if #dbs > 0 then s.databases = dbs end
    return s
end

-- Extract and validate meta.application.capabilities from artifact entries.
function M.extract_requests(vocabulary: capability_model.Vocabulary, entries: {{id: string, kind: string, meta: Object, data: Object}},
    pkg: string, lookup_fn: ((string) -> Object?)?): ({RequestItem}?, string?, {string}?)
    local by_id: {[string]: Object} = {}
    for _, entry in ipairs(entries) do by_id[entry.id] = entry end
    local requests: {RequestItem} = {}
    local unlocked_modules: {[string]: boolean} = {}
    local seen_keys: {[string]: boolean} = {}
    for _, entry in ipairs(entries) do
        local meta = bounds.object(entry.meta)
        local app_decl = meta and bounds.object(meta.application) or nil
        if entry.kind == "ns.requirement" and meta and meta.capability ~= nil then
            return nil, entry.id .. ": an ns.requirement has no meta.capability; list {capability, parameters, reason} in the application's meta.application.capabilities", nil
        end
        if app_decl and app_decl.capabilities ~= nil then
            if entry.kind ~= "process.lua" or meta.type ~= "bee.application" then
                return nil, entry.id .. " lists meta.application.capabilities on a non-application entry", nil
            end
            local rows = bounds.dense_list(app_decl.capabilities, 8, entry.id .. " meta.application.capabilities")
            if not rows then
                return nil, entry.id .. " meta.application.capabilities must be a list of at most 8 {capability, parameters, reason} objects", nil
            end
            for index, raw_req in ipairs(rows) do
                local req = bounds.object(raw_req)
                local label = entry.id .. " meta.application.capabilities[" .. tostring(index) .. "]"
                if not req then return nil, label .. " must be an object", nil end
                local extra = bounds.fields(req, {"capability", "parameters", "reason"})
                if extra then return nil, label .. ": " .. extra .. "; it takes capability, parameters and reason", nil end
                local cap_id = capability_model.identity(req.capability)
                local template, terr = cap_id and capability_model.template(vocabulary, cap_id) or nil, nil
                if not cap_id or not template then
                    return nil, label .. ".capability: " .. tostring(req.capability) .. " is not a host capability" .. (terr and (": " .. terr) or ""), nil
                end
                if cap_id == "hub.self_update" and entry.id ~= "bee.apps.library.app:app" then
                    return nil, label .. ".capability: hub.self_update is host-only", nil
                end
                local reason = bounds.line(req.reason, 512)
                if not reason or reason == "" then
                    return nil, label .. ".reason must be one line of 1 to 512 characters saying why the app needs " .. cap_id, nil
                end
                local params_raw = req.parameters == nil and {} or req.parameters
                local params, perr = capability_model.normalize(vocabulary, cap_id, params_raw)
                if not params then return nil, label .. ".parameters: " .. tostring(perr), nil end
                -- Package-scoped parameter validation for agent.tools, agents.launch, hive.expose.
                if cap_id == "agent.tools" then
                    for _, tool_id in ipairs((params.tools :: {string}) or {}) do
                        local te = by_id[tool_id]
                        if not te or te.kind ~= "function.lua" or not agent_tool.valid(te) then
                            return nil, label .. ".parameters.tools: " .. tool_id .. " is not a function.lua tool in package " .. pkg, nil
                        end
                    end
                elseif cap_id == "agents.launch" then
                    for _, def_id in ipairs((params.definitions :: {string}) or {}) do
                        local de = by_id[def_id] or (lookup_fn and lookup_fn(def_id))
                        local dmeta = de and bounds.object(de.meta) or nil
                        if not de or de.kind ~= "registry.entry" or not dmeta or dmeta.type ~= "bee.launch_definition" then
                            return nil, label .. ".parameters.definitions: " .. def_id .. " is not a registry.entry with meta.type bee.launch_definition", nil
                        end
                    end
                elseif cap_id == "hive.expose" then
                    local mode = params.mode
                    for _, op_id in ipairs((params.operations :: {string}) or {}) do
                        local oe = by_id[op_id]
                        local ometa = oe and bounds.object(oe.meta) or nil
                        if not oe or oe.kind ~= "function.lua" or not ometa or ometa.hive ~= mode then
                            return nil, label .. ".parameters.operations: " .. op_id .. " is not a function.lua in package " .. pkg .. " with meta.hive " .. tostring(mode), nil
                        end
                    end
                end
                local key = cap_id .. "\n" .. (canonical.encode(params) or "")
                if seen_keys[key] then return nil, label .. " repeats an earlier capability request", nil end
                seen_keys[key] = true
                local cat_rev, tmpl_rev = capability_model.revisions(vocabulary, cap_id)
                requests[#requests + 1] = {
                    application = entry.id, package = pkg, capability = cap_id,
                    parameters = params :: {[string]: string | {string}}, reason = reason,
                    catalog_revision = assert(cat_rev), template_revision = assert(tmpl_rev),
                }
                for _, mod in ipairs(template.modules or {}) do unlocked_modules[mod] = true end
            end
        end
    end
    local mod_list: {string} = {}
    for mod in pairs(unlocked_modules) do mod_list[#mod_list + 1] = mod end
    table.sort(mod_list)
    return requests, nil, mod_list
end

function M.propose(vocabulary: capability_model.Vocabulary, owner_raw: unknown, app_raw: unknown,
    requests_raw: unknown, folder: unknown?): (Proposal?, string?)
    local owner, app = bounds.id(owner_raw), bounds.id(app_raw)
    local rows = bounds.dense_list(requests_raw, 8, "capability requests")
    if not owner or not app or not rows then return nil, "capability proposal identity is invalid" end
    local pairs_by_id: {[string]: {grant: capability_model.Grant, policy: Object}} = {}
    local ids: {string} = {}
    local volumes: {Object}, databases: {Object}, executors: {Object} = {}, {}, {}
    local vol_idx: {[string]: integer}, db_seen: {[string]: boolean}, ex_seen: {[string]: boolean} = {}, {}, {}
    for _, raw in ipairs(rows) do
        local req = bounds.object(raw)
        if not req or req.application ~= app then return nil, "capability request does not belong to application " .. app end
        local cap = capability_model.identity(req.capability)
        if not cap then return nil, "capability request identity is invalid" end
        local cat_rev, tmpl_rev = capability_model.revisions(vocabulary, cap)
        local req_cat = bounds.integer(req.catalog_revision)
        if not cat_rev or not tmpl_rev or not req_cat or req_cat < 1 or req_cat > cat_rev or req.template_revision ~= tmpl_rev then
            return nil, "capability template changed since resolution"
        end
        local resolved, rerr = capability_model.resolve(vocabulary, cap, req.parameters)
        if not resolved or #resolved ~= 1 then return nil, rerr or "capability template needs unsupported policy count" end
        local pid = policy_id(owner, app, cap, resolved[1].parameters)
        if not pid then return nil, "measure generated policy identity" end
        if pairs_by_id[pid] then return nil, "application " .. app .. " lists capability " .. cap .. " twice with the same parameters" end
        local gen, gerr = realize_grant(owner, resolved[1], pid, folder, app)
        if not gen then return nil, gerr end
        pairs_by_id[pid] = {grant = resolved[1], policy = gen.policy}
        ids[#ids + 1] = pid
        for _, vol in ipairs(gen.volumes or {}) do
            local vid = tostring(vol.id)
            local existing = vol_idx[vid]
            local dir = (bounds.object(vol.data) or {}).directory
            if existing and (bounds.object(volumes[existing].data) or {}).directory ~= dir then
                return nil, "application " .. app .. " requests two folders named " .. vid
            end
            if not existing then
                volumes[#volumes + 1] = vol
                vol_idx[vid] = #volumes
            elseif (bounds.object(vol.data) or {}).readonly ~= true then
                volumes[existing] = vol
            end
        end
        if gen.database and not db_seen[tostring(gen.database.id)] then
            db_seen[tostring(gen.database.id)] = true
            databases[#databases + 1] = gen.database
        end
        if gen.executor and not ex_seen[tostring(gen.executor.id)] then
            ex_seen[tostring(gen.executor.id)] = true
            executors[#executors + 1] = gen.executor
        end
    end
    table.sort(ids)
    local caps: {capability_model.Grant}, pols: {Object} = {}, {}
    for index, pid in ipairs(ids) do
        caps[index] = pairs_by_id[pid].grant
        pols[index] = pairs_by_id[pid].policy
    end
    table.sort(volumes, function(a: Object, b: Object): boolean return tostring(a.id) < tostring(b.id) end)
    table.sort(databases, function(a: Object, b: Object): boolean return tostring(a.id) < tostring(b.id) end)
    table.sort(executors, function(a: Object, b: Object): boolean return tostring(a.id) < tostring(b.id) end)
    local rooted_folder: FolderRoot? = nil
    if #volumes > 0 or #executors > 0 then
        local f, ferr = decode_folder(folder)
        if not f then return nil, ferr end
        rooted_folder = f
    end
    local set_digest = digest_val(digest_shape(caps, pols, volumes, databases, executors, rooted_folder))
    if not set_digest then return nil, "measure capability proposal" end
    return {capabilities = caps, policies = pols, volumes = volumes, databases = databases,
        executors = executors, folder = rooted_folder, thread_access = "none", digest = set_digest}, nil
end

function M.record(owner_raw: unknown, workspace_raw: unknown, app_raw: unknown, proposal: Proposal,
    approval_raw: unknown, revision_raw: unknown, artifact_raw: unknown?, version_raw: unknown?): (Object?, string?)
    local owner, workspace, app = bounds.id(owner_raw), bounds.id(workspace_raw), bounds.id(app_raw)
    local approval_id, revision = bounds.id(approval_raw), bounds.count(revision_raw)
    local id = M.record_id(owner)
    if not owner or not workspace or not app or not approval_id or not revision or revision < 1
        or not id or not bounds.digest_hex(proposal.digest) then
        return nil, "capability grant record is invalid"
    end
    local stored: Object = {
        schema_revision = M.SCHEMA, overlay_owner = owner, workspace_id = workspace, application = app,
        capabilities = proposal.capabilities, policies = proposal.policies, thread_access = proposal.thread_access,
        digest = proposal.digest, approval_id = approval_id, revision = revision,
        artifact_digest = artifact_raw and bounds.digest_hex(artifact_raw) or nil,
        version = version_raw and bounds.id(version_raw) or nil,
    }
    if #proposal.volumes > 0 then stored.volumes = proposal.volumes end
    if #proposal.executors > 0 then stored.executors = proposal.executors end
    if #proposal.volumes > 0 or #proposal.executors > 0 then stored.folder = proposal.folder end
    if #proposal.databases > 0 then stored.databases = proposal.databases end
    return {id = id, kind = "registry.entry", meta = {type = M.SCHEMA}, data = stored}, nil
end

function M.decode_record(raw: unknown, owner_raw: unknown, workspace_raw: unknown, app_raw: unknown,
    vocabulary: capability_model.Vocabulary): (Installed?, string?)
    local item = bounds.object(raw)
    local owner, workspace, app = bounds.id(owner_raw), bounds.id(workspace_raw), bounds.id(app_raw)
    local data = item and bounds.object(item.data) or nil
    local meta = item and bounds.object(item.meta) or nil
    if not item or not data or not meta or not owner or not workspace or not app then
        return nil, "installed capability grant record is malformed"
    end
    if meta.type ~= M.SCHEMA or item.id ~= M.record_id(owner) or item.kind ~= "registry.entry"
        or data.schema_revision ~= M.SCHEMA or data.overlay_owner ~= owner or data.workspace_id ~= workspace
        or data.application ~= app or data.thread_access ~= "none" then
        return nil, "installed capability grant record is malformed"
    end
    local approval_id, revision = bounds.id(data.approval_id), bounds.count(data.revision)
    local stored_digest = bounds.digest_hex(data.digest)
    if not approval_id or not revision or revision < 1 or not stored_digest then
        return nil, "installed capability grant record is malformed"
    end
    local caps = bounds.dense_list(data.capabilities, 128, "capabilities")
    local pols = bounds.dense_list(data.policies, 128, "policies")
    local vols = bounds.dense_list(data.volumes or {}, 16, "volumes")
    local dbs = bounds.dense_list(data.databases or {}, 8, "databases")
    local exs = bounds.dense_list(data.executors or {}, 8, "executors")
    if not caps or not pols or not vols or not dbs or not exs or #caps ~= #pols then
        return nil, "installed capability grant set is malformed"
    end
    if digest_val(digest_shape(caps :: {Object}, pols :: {Object}, vols :: {Object}, dbs :: {Object}, exs :: {Object}, data.folder)) ~= stored_digest then
        return nil, "installed capability digest differs from the stored set"
    end
    local repro: {Object} = {}
    for idx, raw_g in ipairs(caps) do
        local g = bounds.object(raw_g)
        if not g then return nil, "installed capability grant is malformed" end
        repro[idx] = {application = app, capability = g.capability, parameters = g.parameters,
            template_revision = g.template_revision, catalog_revision = capability_model.revisions(vocabulary, g.capability)}
    end
    local resolved, rerr = M.propose(vocabulary, owner, app, repro, data.folder)
    if not resolved or resolved.digest ~= stored_digest then
        return nil, rerr or "installed capability digest differs from host templates"
    end
    local rec_digest = digest_val(data)
    if not rec_digest then return nil, "measure installed grant record" end
    return {
        schema_revision = M.SCHEMA, overlay_owner = owner, workspace_id = workspace, application = app,
        capabilities = resolved.capabilities, policies = resolved.policies, thread_access = "none",
        digest = stored_digest, approval_id = approval_id, revision = revision,
        artifact_digest = data.artifact_digest and bounds.digest_hex(data.artifact_digest) or nil,
        version = data.version and bounds.id(data.version) or nil,
        volumes = data.volumes ~= nil and resolved.volumes or nil,
        databases = data.databases ~= nil and resolved.databases or nil,
        executors = data.executors ~= nil and resolved.executors or nil,
        folder = data.folder ~= nil and resolved.folder or nil,
        record_digest = rec_digest,
    }, nil
end

function M.live(record: Object, lookup: (string) -> unknown): (boolean, string?)
    local function match_list(items: unknown, label: string): (boolean, string?)
        for _, raw_entry in ipairs((items or {}) :: {unknown}) do
            local expected = bounds.object(raw_entry)
            local id = expected and bounds.id(expected.id) or nil
            local current = id and bounds.object(lookup(id)) or nil
            if not expected or not current then return false, "installed grant " .. label .. " is absent" end
            local clean: Object = {}
            for k, v in pairs(current) do if k ~= "registry" then clean[k] = v end end
            if digest_val(clean) ~= digest_val(expected) then
                return false, "installed grant " .. label .. " differs from approval"
            end
        end
        return true, nil
    end
    local ok, err = match_list(record.policies, "policy")
    if not ok then return false, err end
    for _, field in ipairs({"volumes", "databases", "executors"}) do
        local fok, ferr = match_list(record[field], "resource")
        if not fok then return false, ferr end
    end
    return true, nil
end

function M.diff(vocabulary: capability_model.Vocabulary, prev_caps: {capability_model.Grant}?, next_caps: {capability_model.Grant}): (DiffReview?, string?)
    local compared, err = capability_model.compare(prev_caps or {}, next_caps)
    if not compared then return nil, err end
    local lines: {string} = {}
    for _, cat in ipairs({"added", "widened", "narrowed", "changed"}) do
        for _, change in ipairs((compared :: Object)[cat] :: {Change}) do
            local rendered, rerr = capability_model.render(vocabulary, {change.after})
            if not rendered then return nil, rerr end
            lines[#lines + 1] = cat .. ": " .. tostring(rendered[1])
        end
    end
    for _, grant in ipairs(compared.revocation.grants) do
        local scope, serr = canonical.encode(grant.scope)
        if not scope then return nil, tostring(serr) end
        lines[#lines + 1] = "revoked: " .. grant.capability .. " " .. grant.operation .. " on " .. grant.resource .. " " .. scope
    end
    local flows, ferr = capability_model.render(vocabulary, next_caps)
    if not flows then return nil, ferr end
    for _, line in ipairs(flows) do
        if line:find(" may be sent to ", 1, true) then lines[#lines + 1] = line end
    end
    return {
        added = compared.added, widened = compared.widened, narrowed = compared.narrowed,
        removed = compared.removed, changed = compared.changed,
        requires_approval = compared.requires_approval, revocation = compared.revocation,
        lines = lines, resolved = flows, delta = lines,
    }, nil
end

-- Runtime gateway checks and HTTP/contract execution.
function M.caller(actor_raw: unknown, meta_raw: unknown): (Caller?, string?)
    local meta = bounds.object(meta_raw)
    if type(actor_raw) ~= "string" or not meta then return nil, "caller is not an application" end
    local ws = (actor_raw :: string):match("^bee%.application:([0-9a-f]+):[^:]+$")
    local def = bounds.id(meta.definition_id)
    if not ws or #ws ~= 32 or not def or meta.workspace_id ~= ws then return nil, "caller is not an application" end
    return {actor_id = actor_raw, workspace_id = ws, definition_id = def}, nil
end

function M.own(record_raw: unknown, caller_raw: unknown, live: unknown): ({unknown}?, string?)
    local rec, cal = bounds.object(record_raw), bounds.object(caller_raw)
    if not rec or not cal or live ~= true then return nil, "no live grant authorizes this caller" end
    if rec.workspace_id ~= cal.workspace_id or rec.application ~= cal.definition_id then
        return nil, "the grant belongs to another application or workspace"
    end
    if type(rec.capabilities) ~= "table" then return nil, "the grant set is malformed" end
    return rec.capabilities :: {unknown}, nil
end

local function list_has(raw: unknown, target: string): boolean
    if type(raw) ~= "table" then return false end
    for _, item in ipairs(raw :: {unknown}) do if item == target then return true end end
    return false
end

function M.contract_allowed(record_raw: unknown, caller_raw: unknown, binding_raw: unknown, method_raw: unknown, live: unknown): (boolean?, string?)
    local caps, refusal = M.own(record_raw, caller_raw, live)
    if not caps then return nil, refusal end
    local binding = bounds.id(binding_raw)
    local method = type(method_raw) == "string" and (method_raw :: string):match("^[A-Za-z][A-Za-z0-9_]*$") or nil
    if not binding or not method then return nil, "contract call is malformed" end
    for _, raw_g in ipairs(caps) do
        local g = bounds.object(raw_g)
        local sc = g and bounds.object(g.scope) or nil
        if g and sc and g.capability == "contract.call" and g.operation == "contract.call"
            and g.resource == binding and list_has(sc.methods, method) then
            return true, nil
        end
    end
    return nil, "no grant covers binding " .. binding .. " method " .. method
end

local function http_target(url_raw: unknown): (string?, string?)
    if type(url_raw) ~= "string" or #url_raw > 2048 or url_raw:find("[%c%s\\]") then return nil, nil end
    local auth, rest = url_raw:match("^https://([^/?#]+)(.*)$")
    if not auth or not rest or auth:find("@", 1, true) then return nil, nil end
    local host, port = auth:match("^([A-Za-z0-9.-]+):([0-9]+)$")
    if not host then host = auth:match("^[A-Za-z0-9.-]+$") end
    if not host then return nil, nil end
    local origin = "https://" .. host:lower() .. (port and port ~= "443" and (":" .. tostring(tonumber(port))) or "")
    local path = rest:match("^([^?#]*)") or ""
    if path == "" then path = "/" end
    local lower = path:lower()
    if path:sub(1, 1) ~= "/" or path:find("//", 1, true) or lower:find("%2e", 1, true)
        or lower:find("%2f", 1, true) or lower:find("%5c", 1, true) then return nil, nil end
    for seg in path:gmatch("[^/]+") do if seg == "." or seg == ".." then return nil, nil end end
    return origin, path
end

local function matching_http(caps: {unknown}, origin: string, path: string): {Object}
    local matched: {Object} = {}
    for _, raw_g in ipairs(caps) do
        local g = bounds.object(raw_g)
        local sc = g and bounds.object(g.scope) or nil
        local pfx = sc and sc.path_prefix or nil
        if g and sc and g.capability == "http.api" and g.operation == "http.request"
            and g.resource == origin and type(pfx) == "string"
            and (pfx == "/" or path == pfx or path:sub(1, #pfx + 1) == pfx .. "/") then
            matched[#matched + 1] = sc
        end
    end
    return matched
end

function M.http_granted(caps: {unknown}, method_raw: unknown, url_raw: unknown): (boolean?, string?)
    local method = type(method_raw) == "string" and (method_raw :: string):upper() or nil
    local origin, path = http_target(url_raw)
    if not method or not origin or not path then return nil, "HTTP request target is malformed" end
    for _, sc in ipairs(matching_http(caps, origin, path)) do
        if list_has(sc.methods, method) then return true, nil end
    end
    return nil, "no grant covers " .. method .. " " .. origin .. path
end

function M.http_allowed(record_raw: unknown, caller_raw: unknown, method_raw: unknown, url_raw: unknown, live: unknown): (boolean?, string?)
    local caps, refusal = M.own(record_raw, caller_raw, live)
    if not caps then return nil, refusal end
    return M.http_granted(caps, method_raw, url_raw)
end

function M.located_in(caps: unknown, url_raw: unknown): (boolean?, string?)
    local origin, path = http_target(url_raw)
    if type(caps) ~= "table" or not origin or not path then return nil, "response location is malformed" end
    if #matching_http(caps :: {unknown}, origin, path) > 0 then return true, nil end
    return nil, "response arrived from outside the approved origin and path"
end

function M.located(record_raw: unknown, url_raw: unknown): (boolean?, string?)
    local rec = bounds.object(record_raw)
    return M.located_in(rec and rec.capabilities or nil, url_raw)
end

function M.http_perform(request_raw: unknown, grants_fn: () -> ({unknown}?, Reply?)): Reply
    local req = bounds.object(request_raw)
    if not req or bounds.fields(req, {"method", "url", "headers", "body", "timeout"}) then
        return fail("INVALID", "HTTP request is malformed")
    end
    local headers: {[string]: string} = {}
    if req.headers ~= nil then
        local sup = bounds.object(req.headers)
        if not sup then return fail("INVALID", "HTTP headers are malformed") end
        for k, v in pairs(sup) do
            if type(v) ~= "string" or #k > 128 or #v > 8192 or k:find("[%c:]") or v:find("[\r\n]") then
                return fail("INVALID", "HTTP headers are malformed")
            end
            headers[k] = v
        end
    end
    local body: string? = nil
    if req.body ~= nil then
        if type(req.body) ~= "string" or #req.body > M.MAX_BODY then return fail("INVALID", "HTTP body is malformed") end
        body = req.body
    end
    local timeout = req.timeout == nil and 30 or req.timeout
    if type(timeout) ~= "number" or timeout <= 0 or timeout > 60 then return fail("INVALID", "HTTP timeout is malformed") end
    local caps, refusal = grants_fn()
    if not caps then return refusal or fail("DENIED", "no grant authorizes this caller") end
    local allowed, denied = M.http_granted(caps, req.method, req.url)
    if not allowed then return fail("DENIED", tostring(denied)) end
    local resp, rerr = http_client.request((req.method :: string):upper(), req.url :: string,
        {headers = headers, body = body, timeout = timeout, max_response_body = M.MAX_RESPONSE})
    if not resp then return fail("FAILED", tostring(rerr)) end
    local ok_loc, loc_err = M.located_in(caps, resp.url or req.url)
    if not ok_loc then return fail("DENIED", tostring(loc_err)) end
    return succeed({status_code = resp.status_code, headers = resp.headers, body = resp.body})
end

function M.access_record(workspace_id: string, definition_id: string): (Installed?, Reply?)
    local voc, verr = capability_model.decode(registry.get("bee.capability:catalog"))
    if not voc then return nil, fail("UNAVAILABLE", tostring(verr)) end
    local entries, ferr = registry.find({[".kind"] = "registry.entry", ["meta.type"] = M.SCHEMA})
    if ferr then return nil, fail("UNAVAILABLE", tostring(ferr)) end
    local selected: Installed? = nil
    for _, entry in ipairs(entries) do
        local data = bounds.object(entry.data)
        local owner = data and bounds.id(data.overlay_owner) or nil
        if owner and data and data.workspace_id == workspace_id and data.application == definition_id then
            local rec, rerr = M.decode_record(entry, owner, workspace_id, definition_id, voc)
            if not rec then return nil, fail("DENIED", tostring(rerr)) end
            if M.live(rec, function(id: string): unknown return registry.get(id) end) then
                if selected then return nil, fail("DENIED", "multiple live grants claim the exact application") end
                selected = rec
            end
        end
    end
    return selected, nil
end

function M.access_granted(): (Caller?, Installed?, boolean, Reply?)
    local actor = security.actor()
    if not actor then return nil, nil, false, fail("UNAUTHENTICATED", "the caller is not authenticated") end
    local cal, cerr = M.caller(actor:id(), actor:meta())
    if not cal then return nil, nil, false, fail("DENIED", tostring(cerr)) end
    local sel, refusal = M.access_record(cal.workspace_id, cal.definition_id)
    if refusal then return nil, nil, false, refusal end
    if not sel then return nil, nil, false, fail("DENIED", "the caller holds no live installed application grants") end
    return cal, sel, true, nil
end

function M.contract_call(request_raw: unknown): Reply
    local req = bounds.object(request_raw)
    if not req or bounds.fields(req, {"binding", "method", "arguments"}) then return fail("INVALID", "contract call request is malformed") end
    local args = req.arguments or {}
    if type(args) ~= "table" or #(args :: {unknown}) > 16 then return fail("INVALID", "contract call arguments are malformed") end
    local cal, rec, live, refusal = M.access_granted()
    if refusal then return refusal end
    local allowed, denied = M.contract_allowed(rec, cal, req.binding, req.method, live)
    if not allowed then return fail("DENIED", tostring(denied)) end
    local bid, method = assert(bounds.id(req.binding)), req.method :: string
    local binding = registry.get(bid)
    local data = binding and bounds.object(binding.data) or nil
    local cid: string? = nil
    if binding and binding.kind == "contract.binding" and type(data and data.contracts) == "table" then
        for _, raw_c in ipairs(data.contracts :: {unknown}) do
            local c = bounds.object(raw_c)
            local methods = c and bounds.object(c.methods) or nil
            local ic = c and bounds.id(c.contract) or nil
            if methods and methods[method] ~= nil and ic then cid = ic end
        end
    end
    if not cid then return fail("NOT_FOUND", "binding " .. bid .. " implements no method " .. method) end
    local def, gerr = contract.get(cid)
    if not def then return fail("UNAVAILABLE", tostring(gerr)) end
    local scoped, serr = security.named_scope("bee.gov:gateway_callee_scope")
    if not scoped then return fail("UNAVAILABLE", tostring(serr)) end
    local as_caller = assert(def:with_actor(security.actor()))
    local confined = assert(as_caller:with_scope(scoped))
    local inst, oerr = confined:open(bid)
    if not inst then return fail("UNAVAILABLE", tostring(oerr)) end
    local fn = (inst :: Object)[method]
    if type(fn) ~= "function" then return fail("NOT_FOUND", "binding " .. bid .. " has no method " .. method) end
    local res, cerr = (fn :: (unknown, ...unknown) -> (unknown, unknown))(inst, table.unpack(args :: {unknown}))
    if cerr ~= nil then return fail("FAILED", tostring(cerr)) end
    return succeed(res)
end

function M.http_request(request_raw: unknown): Reply
    return M.http_perform(request_raw, function(): ({unknown}?, Reply?)
        local cal, rec, live, refusal = M.access_granted()
        if refusal then return nil, refusal end
        local caps, denied = M.own(rec, cal, live)
        if not caps then return nil, fail("DENIED", tostring(denied)) end
        return caps, nil
    end)
end

function M.granted_resources(_request: unknown): Reply
    local _, rec, live, refusal = M.access_granted()
    if refusal or not live or not rec then return refusal or fail("DENIED", "the caller holds no live application grants") end
    local databases: {[string]: string} = {}
    local executors: {[string]: {[string]: string}} = {}
    for _, grant in ipairs(rec.capabilities) do
        local sc = grant.scope
        if grant.capability == "app.database" and type(sc.name) == "string" then
            local id, err = M.database_id(rec.overlay_owner, sc.name)
            if not id then return fail("UNAVAILABLE", tostring(err)) end
            databases[sc.name] = id
        elseif grant.capability == "process.exec" and type(sc.subpath) == "string" then
            local id, err = M.executor_id(rec.overlay_owner, rec.folder, sc.subpath, grant.resource)
            if not id then return fail("UNAVAILABLE", tostring(err)) end
            executors[grant.resource] = executors[grant.resource] or {}
            executors[grant.resource][sc.subpath] = id
        end
    end
    return succeed({databases = databases, executors = executors})
end

-- Agent attempt capability elevation (used by gateway/security/elevation.lua).
local function grant_mapping(template: capability_model.Template, params: capability_model.Parameters): (string?, string?, string?)
    local res_list = template.resources
    if type(res_list) ~= "table" or #res_list ~= 1 then return nil, nil, "capability names no workspace resource grant" end
    local res = bounds.object(res_list[1])
    local pname = res and type(res.source) == "string" and (res.source :: string):match("^%$([a-z_]+)$") or nil
    local val = pname and params[pname] or nil
    local name = type(val) == "string" and bounds.id(val) or nil
    if not name then return nil, nil, "capability resource cannot be elevated as a workspace association" end
    local access = res.mode == "readonly" and "read" or ((res.mode == "readwrite" or res.mode == "write" or res.mode == "dedicated") and "write" or nil)
    if not access then return nil, nil, "capability resource mode is not grantable" end
    return name, access, nil
end

function M.request(entry_raw: unknown, ctx_raw: unknown, raw: unknown): (ElevationRequest?, string?)
    local obj = bounds.object(raw)
    if not obj then return nil, "capability request must be an object" end
    local extra = bounds.fields(obj, {"capability", "parameters", "ttl_ms", "idempotency_key"})
    if extra then return nil, "capability request: " .. extra end
    local name = capability_model.identity(obj.capability)
    if not name then return nil, "capability is not an identifier" end
    local raw_params = bounds.object(obj.parameters == nil and {} or obj.parameters)
    if not raw_params then return nil, "capability parameters must be an object" end
    local enc = canonical.encode(raw_params)
    if not enc or #enc > 16384 then return nil, "capability parameters exceed bound" end
    local ttl = M.DEFAULT_TTL_MS
    if obj.ttl_ms ~= nil then
        local d = bounds.integer(obj.ttl_ms)
        if not d or d < 1 or d > M.MAX_TTL_MS then return nil, "ttl_ms is out of range" end
        ttl = d
    end
    local key = obj.idempotency_key ~= nil and bounds.id(obj.idempotency_key) or nil
    if obj.idempotency_key ~= nil and not key then return nil, "idempotency_key is not an identifier" end
    local ctx = bounds.object(ctx_raw)
    local tid, aid, act = ctx and bounds.id(ctx.thread_id), ctx and bounds.id(ctx.attempt_id), ctx and bounds.id(ctx.action_id)
    if not tid or not aid or not act then return nil, "capability context needs thread_id, attempt_id and action_id" end
    local voc, verr = capability_model.decode(entry_raw)
    if not voc then return nil, verr end
    local tmpl, terr = capability_model.template(voc, name)
    if not tmpl then return nil, terr end
    local params = capability_model.normalize(voc, name, raw_params)
    if not params then return nil, "unknown capability or malformed parameters" end
    local ops, oerr = capability_model.resolve_normalized(voc, name, params)
    if not ops then return nil, oerr end
    local _, ierr = M.installable(ops)
    if ierr then return nil, ierr end
    local lines, lerr = capability_model.render(voc, ops)
    if not lines then return nil, lerr end
    local source: string?, access: string? = nil, nil
    if #tmpl.tools == 0 then
        local ms, ma, merr = grant_mapping(tmpl, params)
        if not ms or not ma then return nil, merr or "capability cannot be realized as a workspace resource grant" end
        source, access = ms, ma
    end
    local pdig = canonical.digest(params)
    if not pdig then return nil, "capability parameters are not measurable" end
    local wording = table.concat(lines, "\n") .. "\nFor attempt " .. aid .. " in thread " .. tid .. " for " .. tostring(ttl) .. "ms"
    return {
        capability = name, template_revision = tmpl.revision, parameters = params, parameters_digest = pdig,
        ttl_ms = ttl, idempotency_key = key, operations = ops, wording = wording,
        thread_id = tid, attempt_id = aid, action_id = act,
        grant_source = source, grant_access = access, tools = tmpl.tools,
    }, nil
end

function M.wording(req: ElevationRequest): string return req.wording end

function M.proposal(req: ElevationRequest): Object
    local payload: Object = {
        thread_id = req.thread_id, attempt_id = req.attempt_id, action_id = req.action_id,
        capability = req.capability, template_revision = req.template_revision,
        parameters = req.parameters, parameters_digest = req.parameters_digest,
        ttl_ms = req.ttl_ms, wording = req.wording,
    }
    payload.proposal_digest = canonical.digest(payload) or ""
    return {kind = "attempt", ref = req.attempt_id, action_id = req.action_id, revision = M.ELEVATION_REVISION,
        input_digest = req.parameters_digest, payload = payload}
end

local function elev_key(pfx: string, req: ElevationRequest): string
    return pfx .. "-" .. tostring(hash.sha256(pfx .. "\n" .. req.thread_id .. "\n" .. req.attempt_id .. "\n" .. req.capability .. "\n" .. req.parameters_digest))
end

function M.request_key(req: ElevationRequest): string return elev_key("capability-request", req) end
function M.effect_key(req: ElevationRequest): string return elev_key("capability-effect", req) end
function M.held_effect(approval_id: string): string return "capability:" .. approval_id end

function M.grant_write(req: ElevationRequest, ws_raw: unknown, actor_raw: unknown): (Object?, string?)
    if not req.grant_source or not req.grant_access then return nil, "capability names no workspace resource grant" end
    local ws, actor = bounds.id(ws_raw), bounds.id(actor_raw)
    if not ws or not actor then return nil, "grant workspace and thread actor are required" end
    return {workspace_id = ws, name = req.grant_source, access = req.grant_access, purpose = "session",
        audience = actor, subject = actor, thread_id = req.thread_id, attempt_id = req.attempt_id,
        ttl_ms = req.ttl_ms, idempotency_key = M.effect_key(req)}, nil
end

function M.check_consumption(req: ElevationRequest, appr_raw: unknown): (boolean?, string?)
    local a = bounds.object(appr_raw)
    if not a then return nil, "approval is invalid" end
    if a.thread_id ~= req.thread_id or a.attempt_id ~= req.attempt_id then
        return nil, "approval does not belong to this thread and attempt"
    end
    local expected = (bounds.object(M.proposal(req).payload) or {}).proposal_digest
    if a.capability ~= req.capability or a.template_revision ~= req.template_revision
        or a.parameters_digest ~= req.parameters_digest or a.proposal_digest ~= expected then
        return nil, "approval proposal differs from the requested capability"
    end
    return true, nil
end

function M.held(req: ElevationRequest, view_raw: unknown, subject: string, tool: string, now_ms: integer): (integer?, string?)
    local view = bounds.object(view_raw)
    local aid = view and bounds.id(view.approval_id) or nil
    if not view or not aid then return nil, "the approval is malformed" end
    if view.state ~= "decided" or view.decision ~= "approved" then return nil, "the capability is not approved" end
    if view.consumed_effect ~= M.held_effect(aid) or view.consumer_id ~= subject then
        return nil, "the approval is not consumed for this grant"
    end
    local ok_tool = false
    for _, t in ipairs(req.tools) do if t == tool then ok_tool = true end end
    if not ok_tool then return nil, "the approved capability is not exercised through " .. tool end
    local consumed = clock.parse(view.consumed_at)
    if not consumed then return nil, "the approval is not consumed for this grant" end
    local expires = math.floor(clock.epoch_seconds(consumed) * 1000) + req.ttl_ms
    if now_ms >= expires then return nil, "the approved capability has expired" end
    return expires, nil
end

return M

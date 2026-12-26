-- MIT. Launch definitions: registry entries of type bee.launch_definition
-- that name a driver profile, a launch policy, defaults and the overrides a
-- caller may make. Decoded exactly, measured by digest, never executed here.
local hash = require("hash")
local registry = require("registry")
local bounds = require("bounds")
local canonical = require("canonical")
local placement_types = require("placement_types")
local M = {}
M.SCHEMA = "bee.launch-definition@1"
M.TYPE = "bee.launch_definition"
M.MODES = {"window", "session", "batch"}
M.OVERRIDES = {"mode", "workdir", "thread", "brief", "placement"}
M.SESSION_RESOURCE = "session"
type WorkdirKind = "caller_workspace" | "declared_resource" | "required"
type ThreadKind = "new" | "caller" | "named"
type WorkdirPolicy = {kind: WorkdirKind, resource_ref: string?}
type ThreadPolicy = {kind: ThreadKind, thread_ref: string?}
type Definition = {
    ref: string,
    digest: string,
    launch_id: string,
    title: string,
    command_names: {string},
    binding_ref: string,
    profile_id: string,
    policy_ref: string,
    agent_ref: string?,
    default_mode: string,
    allowed_overrides: {string},
    workdir_policy: WorkdirPolicy,
    thread_policy: ThreadPolicy,
    session_resource: string?,
    credentials: {string},
    private_credentials: {string}?,
    -- A Docker placement projects these in place of credentials: the
    -- container shares no home with the host CLI login.
    docker_credentials: {string}?,
    presentation: {start_menu: boolean, fullscreen: boolean, reuse: string},
    -- The host explicitly admits this definition's gateway tools even where
    -- they exceed the launching parent's policy; without it a child launch is
    -- refused when its tools are not a subset of the parent's.
    allow_wider_tools: boolean,
    -- The host records that this definition's CLI runs without a usable
    -- workdir confinement: no sandbox or permission flag Bee can select
    -- restricts it.
    unconfined: boolean,
    options: placement_types.WorkdirOptions?,
}
function M.resource_name(value: unknown): string?
    local id = bounds.id(value)
    if not id or id:find("[/\\]") or id == "." or id == ".." then return nil end
    return id
end
local function decode_workdir(value: unknown): (WorkdirPolicy?, string?)
    local object = bounds.object(value == nil and {kind = "caller_workspace"} or value)
    if not object then return nil, "workdir_policy must be an object" end
    local unknown_field = bounds.fields(object, {"kind", "resource_ref"})
    if unknown_field then return nil, "workdir_policy: " .. unknown_field end
    local kind = bounds.member(object.kind, {"caller_workspace", "declared_resource", "required"})
    if kind ~= "caller_workspace" and kind ~= "declared_resource" and kind ~= "required" then return nil, "workdir_policy.kind is not caller_workspace, declared_resource or required" end
    local resource_ref: string? = nil
    if object.resource_ref ~= nil then
        resource_ref = M.resource_name(object.resource_ref)
        if not resource_ref then return nil, "workdir_policy.resource_ref is not an identifier" end
    end
    if kind == "declared_resource" and not resource_ref then return nil, "workdir_policy.declared_resource names a resource_ref" end
    local workdir_kind: "caller_workspace" | "declared_resource" | "required" = kind
    return {kind = workdir_kind, resource_ref = resource_ref}, nil
end
local function decode_thread(value: unknown): (ThreadPolicy?, string?)
    local object = bounds.object(value == nil and {kind = "new"} or value)
    if not object then return nil, "thread_policy must be an object" end
    local unknown_field = bounds.fields(object, {"kind", "thread_ref"})
    if unknown_field then return nil, "thread_policy: " .. unknown_field end
    local kind = bounds.member(object.kind, {"new", "caller", "named"})
    if kind ~= "new" and kind ~= "caller" and kind ~= "named" then return nil, "thread_policy.kind is not new, caller or named" end
    local thread_ref: string? = nil
    if object.thread_ref ~= nil then
        thread_ref = bounds.id(object.thread_ref)
        if not thread_ref then return nil, "thread_policy.thread_ref is not an identifier" end
    end
    if kind == "named" and not thread_ref then return nil, "thread_policy.named names a thread_ref" end
    local thread_kind: "new" | "caller" | "named" = kind
    return {kind = thread_kind, thread_ref = thread_ref}, nil
end
function M.decode(ref: string, entry: {[string]: unknown}): (Definition?, string?)
    local meta = bounds.object(entry.meta) or {}
    if meta.type ~= M.TYPE then return nil, ref .. " is not a launch definition" end
    local data = bounds.object(entry.data)
    if not data then return nil, ref .. " has no data" end
    local unknown_field = bounds.fields(data, {"schema_revision", "launch_id", "title", "command_names", "binding_ref", "profile_id", "policy_ref", "agent_ref", "default_mode",
        "allowed_overrides", "workdir_policy", "thread_policy", "session_resource", "credentials", "private_credentials", "docker_credentials", "presentation",
        "allow_wider_tools", "unconfined", "options", "worktree"})
    if unknown_field then return nil, ref .. ": " .. unknown_field end
    if data.schema_revision ~= nil and data.schema_revision ~= M.SCHEMA then return nil, ref .. ": schema_revision must be " .. M.SCHEMA end
    local launch_id = bounds.id(data.launch_id == nil and ref or data.launch_id)
    local binding_ref, profile_id, policy_ref = bounds.id(data.binding_ref), bounds.id(data.profile_id), bounds.id(data.policy_ref)
    if not launch_id then return nil, ref .. ": launch_id is not an identifier" end
    if not binding_ref then return nil, ref .. ": binding_ref is not an identifier" end
    if not profile_id then return nil, ref .. ": profile_id is not an identifier" end
    if not policy_ref then return nil, ref .. ": policy_ref is not an identifier" end
    local title = bounds.text(data.title, 256)
    if not title or title == "" then return nil, ref .. ": title must be nonempty text" end
    local agent_ref: string? = nil
    if data.agent_ref ~= nil then
        agent_ref = bounds.id(data.agent_ref)
        if not agent_ref then return nil, ref .. ": agent_ref is not an identifier" end
    end
    local commands, commands_error = bounds.ids(data.command_names == nil and {} or data.command_names, true)
    if not commands then return nil, ref .. ": command_names: " .. tostring(commands_error) end
    local mode = bounds.member(data.default_mode, M.MODES)
    if not mode then return nil, ref .. ": default_mode must be window, session or batch" end
    local overrides, overrides_error = bounds.ids(data.allowed_overrides == nil and {} or data.allowed_overrides, true)
    if not overrides then return nil, ref .. ": allowed_overrides: " .. tostring(overrides_error) end
    for _, override in ipairs(overrides) do
        if not bounds.member(override, M.OVERRIDES) then return nil, ref .. ": allowed_overrides names " .. override .. ", which is not an override" end
    end
    local workdir, workdir_error = decode_workdir(data.workdir_policy)
    if not workdir then return nil, ref .. ": " .. tostring(workdir_error) end
    local thread, thread_error = decode_thread(data.thread_policy)
    if not thread then return nil, ref .. ": " .. tostring(thread_error) end
    -- A window retains its session; the host's session resource holds it
    -- unless the definition names another.
    local session_resource: string? = mode == "window" and M.SESSION_RESOURCE or nil
    if data.session_resource ~= nil then
        session_resource = bounds.id(data.session_resource)
        if not session_resource then return nil, ref .. ": session_resource is not an identifier" end
    end
    local credentials, credentials_error = bounds.ids(data.credentials == nil and {} or data.credentials, true)
    if not credentials then return nil, ref .. ": credentials: " .. tostring(credentials_error) end
    local private_credentials: {string}? = nil
    if data.private_credentials ~= nil then
        local selected, selected_error = bounds.ids(data.private_credentials, true)
        if not selected then return nil, ref .. ": private_credentials: " .. tostring(selected_error) end
        private_credentials = selected
    end
    local docker_credentials: {string}? = nil
    if data.docker_credentials ~= nil then
        local selected, selected_error = bounds.ids(data.docker_credentials, true)
        if not selected then return nil, ref .. ": docker_credentials: " .. tostring(selected_error) end
        docker_credentials = selected
    end
    local presentation = bounds.object(data.presentation == nil and {} or data.presentation)
    if not presentation then return nil, ref .. ": presentation must be an object" end
    local presentation_field = bounds.fields(presentation, {"start_menu", "fullscreen", "reuse"})
    if presentation_field then return nil, ref .. ": presentation: " .. presentation_field end
    local reuse = bounds.member(presentation.reuse == nil and "never" or presentation.reuse, {"action", "never"})
    if not reuse then return nil, ref .. ": presentation.reuse must be action or never" end
    if data.allow_wider_tools ~= nil and type(data.allow_wider_tools) ~= "boolean" then
        return nil, ref .. ": allow_wider_tools must be a boolean"
    end
    if data.unconfined ~= nil and type(data.unconfined) ~= "boolean" then
        return nil, ref .. ": unconfined must be a boolean"
    end
    local options: placement_types.WorkdirOptions? = nil
    if data.options ~= nil then
        local declared = bounds.object(data.options)
        if not declared then return nil, ref .. ": options must be an object" end
        local extra = bounds.fields(declared, {"worktree"})
        if extra then return nil, ref .. ": options: " .. extra end
        if declared.worktree ~= nil and declared.worktree ~= "dedicated" then return nil, ref .. ": options.worktree must be dedicated" end
        options = declared.worktree == "dedicated" and {worktree = "dedicated"} or {}
    end
    if data.worktree ~= nil then
        if data.worktree ~= "dedicated" then return nil, ref .. ": worktree must be dedicated" end
        if options and options.worktree then return nil, ref .. ": duplicate worktree option" end
        options = {worktree = "dedicated"}
    end
    local encoded, encode_error = canonical.encode(data)
    if not encoded then return nil, ref .. ": " .. tostring(encode_error) end
    local digest, hash_error = hash.sha256(encoded)
    if hash_error or not digest then return nil, ref .. ": digest failed" end
    return {ref = ref, digest = digest, launch_id = launch_id, title = title, command_names = commands, binding_ref = binding_ref, profile_id = profile_id,
        policy_ref = policy_ref, agent_ref = agent_ref, default_mode = mode, allowed_overrides = overrides, workdir_policy = workdir, thread_policy = thread, session_resource = session_resource, credentials = credentials, private_credentials = private_credentials, docker_credentials = docker_credentials,
        presentation = {start_menu = presentation.start_menu == true, fullscreen = presentation.fullscreen == true, reuse = reuse},
        allow_wider_tools = data.allow_wider_tools == true, unconfined = data.unconfined == true, options = options}, nil
end
function M.credential_names(definition: Definition, placement_kind: string, private_home: boolean): {string}
    if placement_kind == "docker" and definition.docker_credentials then return definition.docker_credentials end
    if private_home and definition.private_credentials then return definition.private_credentials end
    return definition.credentials
end
function M.load(ref: string): (Definition?, string?)
    local entry, err = registry.get(ref)
    if err or not entry then return nil, "launch definition " .. ref .. " is not in the registry" end
    return M.decode(ref, entry)
end
function M.allows(definition: Definition, override: string): boolean
    for _, allowed in ipairs(definition.allowed_overrides) do
        if allowed == override then return true end
    end
    return false
end
-- policy_admits: whether a launch policy's allowed_overrides, as declared,
-- keep an override its definition allows. A policy that lists none leaves the
-- definition's overrides in force; a list restricts them to its members.
function M.policy_admits(allowed_overrides: unknown, override: string): boolean
    if allowed_overrides == nil then return true end
    return bounds.member(override, bounds.ids(allowed_overrides, true) or {}) ~= nil
end
local function normalize_path(path: string): string
    local separator = path:find("\\", 1, true) and not path:find("/", 1, true) and "\\" or "/"
    local prefix = ""
    local rest = path
    if path:match("^%a:[/\\]") then prefix, rest = path:sub(1, 2), path:sub(3)
    elseif path:sub(1, 2) == "\\\\" then prefix, rest = "\\\\", path:sub(3) end
    local parts: {string} = {}
    for part in rest:gmatch("[^/\\]+") do
        if part == ".." then
            if #parts > 0 then table.remove(parts) end
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    if prefix == "\\\\" then return prefix .. table.concat(parts, separator) end
    return prefix .. separator .. table.concat(parts, separator)
end
local function path_inside(base: string, target: string): string?
    local root, path = normalize_path(base), normalize_path(target)
    if path == root then return "" end
    local prefix = root:sub(-1) == "/" and root or root .. "/"
    if path:sub(1, #prefix) ~= prefix then return nil end
    return path:sub(#prefix + 1)
end
function M.join_subpath(base: string, subpath: string): string
    local root = normalize_path(base)
    if subpath == "" then return root end
    return root:sub(-1) == "/" and (root .. subpath) or (root .. "/" .. subpath)
end
function M.contains_path(base: string, target: string): boolean
    return path_inside(base, target) ~= nil
end
-- Resolve a workspace's authoritative registered directory via the node
-- workspace catalog owner. Missing or unauthorized workspaces fail closed.
function M.workspace_folder(workspace_id: string,
    read_workspace: (string) -> (unknown, string?),
    directory_of: (string) -> (string?, string?)): (string?, string?)
    local raw, read_error = read_workspace(workspace_id)
    local reply = bounds.object(raw)
    if read_error or not reply then
        return nil, "workspace folder unavailable: " .. tostring(read_error or "invalid reply")
    end
    if reply.ok ~= true then
        local fault = bounds.object(reply.error)
        return nil, "workspace folder unavailable: " .. tostring(fault and fault.message or "workspace lookup refused")
    end
    local value = bounds.object(reply.value)
    local row = value and bounds.object(value.workspace)
    if not row or row.workspace_id ~= workspace_id then
        return nil, "workspace folder unavailable: owner returned the wrong workspace"
    end
    local root_ref = bounds.id(row.root_ref)
    local subpath, subpath_error = bounds.subpath(row.subpath)
    if not root_ref or not subpath then
        return nil, "workspace folder unavailable: " .. tostring(subpath_error or "invalid workspace location")
    end
    local root_dir, dir_error = directory_of(root_ref)
    if not root_dir or root_dir:sub(1, 1) ~= "/" then
        return nil, "workspace folder unavailable: " .. tostring(dir_error or "root directory is not absolute")
    end
    return M.join_subpath(root_dir, subpath), nil
end
function M.workspace_subpath(workspace_dir: string, root_ref: string,
    directory_of: (string) -> (string?, string?)): (string?, string?)
    local base_dir, base_error = directory_of(root_ref)
    if not base_dir or base_dir:sub(1, 1) ~= "/" then
        return nil, "project root " .. root_ref .. " unavailable: " .. tostring(base_error or "directory is not absolute")
    end
    local subpath = path_inside(base_dir, workspace_dir)
    if not subpath then
        return nil, "workspace folder " .. workspace_dir .. " is outside host project root " .. root_ref
    end
    local checked, subpath_error = bounds.subpath(subpath)
    if not checked then return nil, "workspace subpath invalid: " .. tostring(subpath_error) end
    return checked, nil
end
return M

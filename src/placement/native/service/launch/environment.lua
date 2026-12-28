-- MIT. Launch environment resolution: environment values, working directory and admitted write roots.
local env = require("env")
local fs = require("fs")
local sql = require("sql")
local resources = require("resources")
local spec_codec = require("spec")
local types = require("types")
local paths = require("paths")
local private_check = require("private_check")
local workdir_preparers = require("workdir_preparers")
local writable_roots = require("writable_roots")
local homes = require("homes")
local M = {}
local function resolve_environment(request: types.Spec, home: string): ({[string]: string}?, string?)
    local values: {[string]: string} = {}
    for name, value in pairs(request.environment) do values[name] = value end
    for name, ref in pairs(request.environment_refs) do
        local value, err = env.get(ref)
        if err or type(value) ~= "string" then return nil, "environment " .. name .. " unavailable from " .. ref end
        values[name] = value
    end
    if request.environment_refs.HOME == "bee.env:machine_home" then
        local selected = values.HOME
        if not selected or selected:sub(1, 1) ~= "/" or selected:find("[%z\r\n]") then
            return nil, "host user home is unavailable"
        end
    else
        values.HOME = home
    end
    local provider_home = request.launch.provider_home
    if provider_home and provider_home.private and provider_home.variable and provider_home.directory then
        values[provider_home.variable] = home .. "/" .. provider_home.directory
    end
    if provider_home and provider_home.private then
        for _, item in ipairs(provider_home.extra_variables or {}) do values[item.variable] = home .. "/" .. item.directory end
    end
    return values, nil
end
-- folder_of is the directory a place names, physically inside its root.
local function folder_of(place: types.Place, executor: string): (types.FolderIdentity?, string?)
    local root, root_error = resources.directory(place.root_ref)
    if not root then return nil, root_error or "granted root unavailable" end
    return paths.identity(place.subpath == "" and root or root .. "/" .. place.subpath, executor, root)
end
-- own_session_homes narrows every session resource on the placement root to
-- the home of this session, which Bee creates, and answers the grants that
-- name it. Any other session grant there stays as asked and is refused.
local function own_session_homes(request: types.Spec, own: string?): ({[types.ResourceGrant]: boolean}?, string?)
    local found: {[types.ResourceGrant]: boolean} = {}
    local session = request.session_ref
    if not session or not own then return found, nil end
    local key, key_error = homes.session_key(request.owner_id, session)
    if not key then return nil, key_error end
    local home = homes.SESSIONS .. "/" .. key
    for _, grant in ipairs(request.resources) do
        if grant.purpose == "session" and grant.root_ref == own and (grant.subpath == "" or grant.subpath == home) then
            local _, ensure_error = homes.ensure_session(key)
            if ensure_error then return nil, ensure_error end
            grant.subpath = home
            found[grant] = true
        end
    end
    return found, nil
end
-- mounted names the resources a container placement mounts.
local function mounted(request: types.Spec): {[string]: boolean}
    local found: {[string]: boolean} = {}
    local profile = request.placement_profile
    for _, mount in ipairs(profile and profile.profile.mounts or {}) do found[mount.resource] = true end
    return found
end
-- record_folders fixes which directories a spec names, for the grants that
-- give them. It answers with the refusal's code and reason.
--
-- No folder of an attempt is, or lies in, Bee's private state, except the home
-- of its own session. A folder a container mounts holds the state only where a
-- mask can hide it. Every other folder that holds it is refused, but the native
-- child's working folder: a native child runs as the person, whom the state
-- folder does not exclude.
type Refusal = {code: string, reason: string}
-- judged is why one of the folders may not be used as mode says.
local function judged(paths: {string}, names: {string}, mode: "inside" | "tree" | "mask"): Refusal?
    local answers, answer_error = private_check.answers(paths, mode)
    if not answers then return {code = "UNAVAILABLE", reason = answer_error or "private state check failed"} end
    for index, answer in ipairs(answers) do
        if not answer.allowed then return {code = "DENIED", reason = "folder " .. names[index] .. ": " .. tostring(answer.reason)} end
    end
    return nil
end
-- record_folders fixes which directories a spec names, for the grants that
-- give them. It answers with the refusal's code and reason.
--
-- No folder of an attempt is, or lies in, Bee's private state, except the home
-- of its own session. A folder that holds the state is refused unless the
-- placement masks it (a container) or it is the native child's working folder:
-- a native child runs as the person, whom the state folder does not exclude.
function M.record_folders(request: types.Spec): (string?, string?)
    if #spec_codec.held(request) == 0 then return nil, nil end
    local executor, executor_error = resources.executor()
    if not executor then return "UNAVAILABLE", executor_error or "placement executor unavailable" end
    local own = resources.root()
    local session_homes, session_error = own_session_homes(request, own)
    if not session_homes then return "UNAVAILABLE", session_error end
    local held = spec_codec.held(request)
    local working_paths: {string}, working_names: {string} = {}, {}
    local exposed_paths: {string}, exposed_names: {string} = {}, {}
    local mount_paths: {string}, mount_names: {string} = {}, {}
    local container = request.placement_binding.placement_kind == "docker"
    local mounts = container and mounted(request) or {}
    for _, item in ipairs(held) do
        local place = item.place
        -- Bee's own root exists once its volume is opened.
        if own and place.root_ref == own then fs.get(own) end
        local folder, folder_error = folder_of(place, executor)
        if not folder then return "DENIED", "folder " .. place.name .. ": " .. tostring(folder_error) end
        place.folder = folder
        if not session_homes[place] then
            local working = not item.file and place.name == request.launch.working_directory_ref
            if container and not item.file and mounts[place.name] then
                mount_paths[#mount_paths + 1], mount_names[#mount_names + 1] = folder.path, place.name
            elseif container or working then
                working_paths[#working_paths + 1], working_names[#working_names + 1] = folder.path, place.name
            else
                exposed_paths[#exposed_paths + 1], exposed_names[#exposed_names + 1] = folder.path, place.name
            end
        end
    end
    local refusal = judged(working_paths, working_names, "inside") or judged(exposed_paths, exposed_names, "tree")
        or judged(mount_paths, mount_names, "mask")
    if refusal then return refusal.code, refusal.reason end
    return nil, nil
end
-- folders_changed is why a child may not start in the folders its spec
-- records. It runs directly before the child exists; a swap after it is not
-- observed.
function M.folders_changed(request: types.Spec): string?
    local held = spec_codec.held(request)
    if #held == 0 then return nil end
    local executor, executor_error = resources.executor()
    if not executor then return executor_error or "placement executor unavailable" end
    for _, item in ipairs(held) do
        local place = item.place
        local recorded, current = place.folder, folder_of(place, executor)
        if not recorded or not current or recorded.path ~= current.path or recorded.dev ~= current.dev or recorded.ino ~= current.ino then
            return "folder " .. place.name .. " was replaced after this launch was admitted; start again to use the folder that is there now"
        end
    end
    return nil
end
local function resolve_work_dir(request: types.Spec, home: string): (string?, string?)
    local ref = request.launch.working_directory_ref
    if not ref then return home, nil end
    for _, grant in ipairs(request.resources) do
        if grant.name == ref then
            local directory, err = resources.directory(grant.root_ref)
            if not directory then return nil, err end
            if grant.subpath == "" then return directory, nil end
            return directory .. "/" .. grant.subpath, nil
        end
    end
    return nil, "working directory grant is missing"
end
local function admitted_roots(request: types.Spec, executor: string, write_only: boolean): ({string}?, string?)
    local roots: {string} = {}
    for _, grant in ipairs(request.resources) do
        if not write_only or grant.access == "write" then
            local root, root_error = resources.directory(grant.root_ref)
            if not root then return nil, root_error or "write-granted root unavailable" end
            if grant.subpath == "" then
                roots[#roots + 1] = root
            else
                local granted, granted_error = paths.admit(root .. "/" .. grant.subpath, {root}, executor)
                if not granted then return nil, "write grant " .. grant.name .. ": " .. tostring(granted_error) end
                roots[#roots + 1] = granted
            end
        end
    end
    return roots, nil
end
function M.write_roots(request: types.Spec, executor: string): ({string}?, string?)
    return admitted_roots(request, executor, true)
end
-- prepare_workdir_and_arguments answers the working folder, the arguments that
-- name further writable roots and the roots they name.
local function prepare_workdir_and_arguments(db: sql.DB, request: types.Spec, attempt_id: string, initial_work_dir: string): (string?, {string}?, string?, {string}?)
    local executor, executor_error = resources.executor()
    if not executor then return nil, nil, executor_error or "placement executor unavailable" end
    local write_roots, roots_error = M.write_roots(request, executor)
    if not write_roots then return nil, nil, roots_error or "write-granted root unavailable" end
    local work_dir, extra_roots, preparer_error = workdir_preparers.setup(db, request, attempt_id, initial_work_dir, write_roots)
    if not work_dir or not extra_roots or preparer_error then
        return nil, nil, preparer_error or "workdir preparation failed"
    end
    local delivery = request.delivery
    local declared = delivery and delivery.git_writable_roots or nil
    if not declared or #extra_roots == 0 then
        return work_dir, {}, nil, {}
    end
    local writable_workdir = false
    for _, grant in ipairs(request.resources) do
        if grant.name == request.launch.working_directory_ref and grant.access == "write" then writable_workdir = true end
    end
    if not writable_workdir or not writable_roots.enabled(declared, request.launch.argv) then
        return work_dir, {}, nil, {}
    end
    local sandbox_args, args_error = writable_roots.arguments(declared, extra_roots)
    if not sandbox_args then
        return nil, nil, args_error or "render writable roots arguments"
    end
    return work_dir, sandbox_args, nil, extra_roots
end
M.resolve_environment = resolve_environment
M.resolve_work_dir = resolve_work_dir
M.admitted_roots = admitted_roots
M.prepare_workdir_and_arguments = prepare_workdir_and_arguments
return M

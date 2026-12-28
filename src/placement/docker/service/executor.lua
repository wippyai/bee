-- SPDX-License-Identifier: MIT
-- The executor of a container placement.
local exec = require("exec")
local registry = require("registry")
local json = require("json")
local sql = require("sql")
local bounds = require("bounds")
local types = require("types")
local materialization = require("materialization")
local executors = require("executor")
local resources = require("resources")
local homes = require("homes")
local profile_home = require("profile_home")
local service = require("service")
local spec_codec = require("spec")
local store = require("store")
local paths = require("paths")
local private_check = require("private_check")
local quote = require("quote")
local function path_under(path: string, root: string): string?
    if path == root then return "" end
    if path:sub(1, #root + 1) == root .. "/" then return path:sub(#root + 1) end
    return nil
end
local function route(spec: spec_codec.Spec): (string?, string?)
    if not spec.interactive_route_ref then return nil, "placement profile has no interactive executor route" end
    local route, route_error = registry.get(spec.interactive_route_ref)
    if not route then return nil, "interactive route unavailable: " .. tostring(route_error) end
    local meta, data = bounds.object(route.meta), bounds.object(route.data)
    if route.kind ~= "registry.entry" or not meta or meta.type ~= "docker.interactive_executor" or not data then return nil, "interactive route has the wrong type" end
    local ref = bounds.id(data.executor_ref)
    if not ref or data.image_ref ~= spec.image then return nil, "interactive route does not bind the admitted image" end
    local executor, executor_error = registry.get(ref)
    local config = executor and bounds.object(executor.data) or nil
    if not executor or executor.kind ~= "exec.docker" or not config then return nil, "interactive executor unavailable: " .. tostring(executor_error) end
    if config.host ~= "unix:///var/run/docker.sock" or config.image ~= spec.image or config.user ~= spec.user or config.network_mode ~= spec.network
        or config.memory_limit ~= spec.limits.memory or config.cpu_quota ~= spec.limits.cpu or config.pids_limit ~= spec.limits.pids
        or config.read_only_rootfs ~= true or config.no_new_privileges ~= true or config.auto_remove ~= false then
        return nil, "interactive executor differs from the admitted isolation specification"
    end
    local ambient = bounds.object(config.default_env or {})
    if not ambient or next(ambient) ~= nil then return nil, "interactive executor has an ambient environment" end
    local drops = bounds.array(config.cap_drop, 1)
    local volumes = bounds.array(config.volumes or {}, 0)
    local additions = bounds.array(config.cap_add or {}, 0)
    if not drops or #drops ~= 1 or drops[1] ~= "ALL" or not volumes or not additions then return nil, "interactive executor has ambient capabilities or mounts" end
    local tmpfs = bounds.object(config.tmpfs)
    if not tmpfs or tmpfs["/tmp"] ~= "rw,nosuid,nodev,size=128m" then return nil, "interactive executor requires bounded tmpfs" end
    for key in pairs(tmpfs) do if key ~= "/tmp" then return nil, "interactive executor has an unadmitted tmpfs" end end
    return ref, nil
end
local function prepare(db: sql.DB, request: types.Spec, prepared: materialization.Prepared, _: boolean): (executors.Ready?, string?)
    local loaded, load_error = service.load({attempt_id = request.attempt_id})
    if not loaded then return nil, load_error end
    local ref, route_error = route(loaded.spec)
    if not ref then return nil, route_error end
    local available, image_error = service.ensure_image(loaded.spec)
    if not available then return nil, image_error end
    local mounts: {executors.Mount} = {}
    local mappings: {{host: string, guest: string}} = {}
    local host_executor, host_error = resources.executor()
    if not host_executor then return nil, host_error end
    for _, mount in ipairs(loaded.spec.mounts) do
        local grant: types.ResourceGrant? = nil
        for _, item in ipairs(request.resources) do if item.name == mount.resource then grant = item end end
        if not grant then return nil, "mount grant is unavailable" end
        local directory, directory_error = resources.directory(grant.root_ref)
        if not directory then return nil, directory_error end
        local source, source_error = paths.admit(directory .. (grant.subpath == "" and "" or "/" .. grant.subpath), {directory}, host_executor)
        if not source then return nil, source_error end
        mounts[#mounts + 1] = {source = source, target = mount.target, read_only = mount.access == "read"}
        mappings[#mappings + 1] = {host = source, guest = mount.target}
    end
    -- The folders given to the container, judged before Bee's own mounts join.
    local masks: {executors.Mount} = {}
    if #mounts > 0 then
        local volume, volume_error = homes.private_volume()
        if not volume then return nil, volume_error end
        local empty_path = prepared.home_path .. "/mask"
        local ensure_error = homes.ensure(volume, empty_path)
        if ensure_error then return nil, ensure_error end
        local empty_os, empty_error = homes.os_path(empty_path)
        if not empty_os then return nil, empty_error end
        local empty, resolve_error = paths.resolve(empty_os, host_executor)
        if not empty then return nil, resolve_error end
        local hidden, private_error = private_check.masks(mounts, empty)
        if not hidden then return nil, private_error end
        for _, item in ipairs(hidden) do
            masks[#masks + 1] = {source = item.source, target = item.target, read_only = true}
        end
    end
    if loaded.spec.hook_source then
        mounts[#mounts + 1] = {source = loaded.spec.hook_source, target = spec_codec.HOOK_COMMAND, read_only = true}
    end
    local raw_home, raw_home_error = homes.os_path(prepared.home_path .. "/home")
    if not raw_home then return nil, raw_home_error end
    local home, home_error = paths.resolve(raw_home, host_executor)
    if not home then return nil, home_error end
    mappings[#mappings + 1] = {host = home, guest = spec_codec.HOME}
    local function translate(path: string): string?
        for _, mapping in ipairs(mappings) do
            local suffix = path_under(path, mapping.host)
            if suffix then return mapping.guest .. suffix end
        end
        return nil
    end
    local physical_workdir, workdir_error = paths.resolve(prepared.working_directory, host_executor)
    if not physical_workdir then return nil, workdir_error end
    local workdir = translate(physical_workdir)
    if not workdir then return nil, "RESOURCE_NOT_LOCAL: working directory has no admitted container mount" end
    local argv: {string} = {request.launch.executable}
    for _, argument in ipairs(prepared.arguments) do argv[#argv + 1] = translate(argument) or argument end
    local stdin_materialized = request.launch.stdin ~= nil and request.launch.stdin_eof == true
    if stdin_materialized then
        local input = "/dev/null"
        if request.launch.stdin ~= "" then
            local written, write_error = homes.write_protected(prepared.home_path, ".bee-stdin", request.launch.stdin or "")
            if not written then return nil, write_error end
            input = spec_codec.HOME .. "/.bee-stdin"
        end
        argv = {"/bin/sh", "-c", "exec " .. quote.line(argv) .. " < " .. quote.posix(input)}
    end
    local name = loaded.spec.home_volume
    if name then
        local selected, selected_error = profile_home.selected(db, request)
        if selected ~= name then return nil, selected_error or "Saved profile home changed" end
        local failure = profile_home.ensure(name)
        if failure then return nil, failure end
        local logins: {string} = {}
        local states: {string} = {}
        for _, file in ipairs(request.launch.provider_home and request.launch.provider_home.files or {}) do
            if file.kind == "login" then logins[#logins + 1] = file.path
            elseif file.kind == "state" and not file.source_path and not file.write_back then
                local delivered = false
                for _, generated in ipairs(loaded.request.delivery and loaded.request.delivery.files or {}) do
                    if generated.path == file.path then delivered = true end
                end
                if not delivered then states[#states + 1] = file.path end
            end
        end
        local files, files_error, seeds = profile_home.files(prepared.home_path, logins, states)
        if not files then return nil, files_error end
        local initialized = profile_home.initialize(name, loaded.spec.image, loaded.spec.user, files, seeds or {})
        if initialized then return nil, initialized end
        for _, path in ipairs(files) do
            mounts[#mounts + 1] = {source = home .. "/" .. path, target = spec_codec.HOME .. "/" .. path, read_only = true}
        end
        local selected_ref, select_error = profile_home.executor(ref, name)
        if not selected_ref then return nil, select_error end
        ref = selected_ref
    else
        mounts[#mounts + 1] = {source = home, target = spec_codec.HOME, read_only = false}
    end
    -- Masks are the last mounts, so no other one exposes a folder they cover.
    local masked: {string} = {}
    for _, mask in ipairs(masks) do
        mounts[#mounts + 1] = mask
        masked[#masked + 1] = mask.target
    end
    prepared.environment[spec_codec.MASKS] = #masked > 0 and assert(json.encode(masked)) or nil
    local executor, executor_error = exec.get(ref)
    if not executor then return nil, "Docker executor unavailable: " .. tostring(executor_error) end
    prepared.environment.BEE_ATTEMPT_ID = request.attempt_id
    local gateway_host = request.gateway and spec_codec.hook_gateway(request.gateway.endpoint) or nil
    if gateway_host then prepared.environment[spec_codec.HOOK_GATEWAY] = gateway_host end
    return {runtime = executor, argv = argv, options = {work_dir = workdir, env = prepared.environment, mounts = mounts}, input_given = stdin_materialized}, nil
end
local function outcome(reply: service.Reply): (boolean, string?) return reply.ok, reply.error and reply.error.message or nil end
local M: executors.Executor = {
    kind = "docker", binding = spec_codec.BINDING, home = spec_codec.HOME, prepare = prepare,
    identify = function(request: types.Spec, _: integer?, _group: boolean): (store.Facts?, string?)
        local loaded, load_error = service.load({attempt_id = request.attempt_id})
        if not loaded then return nil, load_error end
        local found, find_error = service.find(loaded)
        if not found then return nil, find_error or "container identity was not observed after start" end
        return {identity_json = assert(json.encode(found))}, nil
    end,
    gone = function(request: types.Spec): (boolean, string?)
        local loaded, load_error = service.load({attempt_id = request.attempt_id})
        if not loaded then return false, load_error end
        local found, find_error, absent = service.find(loaded)
        if find_error then return false, find_error end
        return absent == true or (found ~= nil and (found.state == "exited" or found.state == "stopped")), nil
    end,
    stop = function(attempt: types.Attempt): (boolean, string?) return outcome(service.stop({attempt_id = attempt.attempt_id, mode = "forced"})) end,
    cleanup = function(attempt: types.Attempt, whole: boolean): (boolean, string?)
        return outcome((whole and service.cleanup or service.cleanup_preparers)({attempt_id = attempt.attempt_id}))
    end,
}
return M

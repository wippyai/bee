-- MIT. A hook reader's read of one file a native attempt's CLI wrote under
-- its HOME. The caller is the hook endpoint's reader for that same attempt.
-- The attempt's CLI descriptor declares, in hook_files, the directories under
-- HOME whose files a hook reader may read; a path outside them, or outside
-- the attempt's own HOME, is refused, and so is a link inside an isolated
-- HOME that leads out of it. An isolated HOME is read through the placement
-- root, a machine HOME through a read-only volume rooted at it; neither
-- volume follows a link out of its root.
local ctx = require("ctx")
local fs = require("fs")
local security = require("security")
local env = require("env")
local bounds = require("bounds")
local store = require("store")
local homes = require("homes")
local accounts = require("accounts")
local resolver = require("resolver")
local descriptors = require("descriptors")
local paths = require("paths")
local resources = require("resources")
local M = {}
type Object = {[string]: unknown}
type Reply = {ok: boolean, value: Object?, error: {code: string, message: string}?}
type Home = {volume: fs.FS, base: string, directory: string}
M.MACHINE_HOME = "bee.env:machine_home"
M.MACHINE_FILES = "bee.placement.native.env:machine_home_files"
M.MAX_CHUNK_BYTES = 1048576
-- The hook endpoint lends this action to the reader it calls, and names the
-- attempt the hook came from in the call's gateway binding.
M.READ_ACTION = "bee.placement.hook_file.read"
M.BINDING_KEY = "bee.gateway.binding"

local function fail(code: string, message: string): Reply return {ok = false, error = {code = code, message = message}} end

-- canonical: an absolute path with no empty, dot or dot-dot component.
local function canonical(path: string): boolean
    if path:sub(1, 1) ~= "/" or path == "/" or path:sub(-1) == "/" or path:find("//", 1, true) then return false end
    for part in path:gmatch("[^/]+") do
        if part == "." or part == ".." then return false end
    end
    return true
end

local function home_of(request: Object): (Home?, string?)
    local refs = bounds.object(request.environment_refs) or {}
    local launch = bounds.object(request.launch) or {}
    if refs.HOME == M.MACHINE_HOME then
        local directory = env.get(M.MACHINE_HOME)
        local volume = fs.get(M.MACHINE_FILES)
        if type(directory) ~= "string" or not canonical(directory) or not volume then return nil, "machine HOME is unavailable" end
        return {volume = volume, base = "", directory = directory}, nil
    end
    if refs.HOME ~= nil then return nil, "attempt HOME is not one placement owns" end
    local owner, attempt = bounds.id(request.owner_id), bounds.id(request.attempt_id)
    local session = bounds.id(request.session_ref)
    if not owner or not attempt then return nil, "attempt request has no identity" end
    local key: string?
    local kind = homes.ATTEMPTS
    if launch.home_ref ~= nil and session then
        key, kind = homes.session_key(owner, session), homes.SESSIONS
    else
        key = homes.attempt_key(owner, attempt)
    end
    if not key then return nil, "attempt HOME key is unavailable" end
    local base = "/" .. kind .. "/" .. key .. "/home"
    local directory, directory_error = homes.os_path(base)
    if not directory then return nil, directory_error end
    local volume, volume_error = homes.private_volume()
    if not volume then return nil, volume_error end
    return {volume = volume, base = base, directory = directory}, nil
end

-- declared: the descriptor's hook_files directory a path relative to HOME
-- lies under.
local function declared(relative: string, directories: {string}): string?
    for _, directory in ipairs(directories) do
        if relative:sub(1, #directory + 1) == directory .. "/" then return directory end
    end
    return nil
end

local function under_hook_dirs(relative: string, directories: {string}): (string?, string?)
    if declared(relative, directories) then return relative, nil end
    return nil, "path is outside the hook files the attempt's CLI declares under its HOME"
end

local function admitted(path: string, home: Home, directories: {string}): (string?, string?)
    local prefix = home.directory .. "/"
    if not canonical(path) or path:sub(1, #prefix) ~= prefix then return nil, "path is outside the attempt's HOME" end
    return under_hook_dirs(path:sub(#prefix + 1), directories)
end

-- resolve_account_relative maps a canonical path that lies under either the
-- attached account's .gemini/antigravity-cli directory or (for host profiles
-- whose brain/ subdir symlinks to ~/.gemini/antigravity-cli/brain) the host's
-- shared ~/.gemini/antigravity-cli directory back into a hook_files-admitted
-- relative path.
local function resolve_account_relative(path: string, resolved: {kind: string, os_cli_path: string}, directories: {string}): string?
    if not canonical(path) then return nil end
    local cli_prefix = resolved.os_cli_path .. "/"
    if path:sub(1, #cli_prefix) == cli_prefix then
        return under_hook_dirs(accounts.AGY_CLI_DIR .. "/" .. path:sub(#cli_prefix + 1), directories)
    end
    if resolved.kind == "host" then
        local user_home = env.get(accounts.USER_HOME_ENV)
        if type(user_home) ~= "string" or user_home:sub(1, 1) ~= "/" then
            user_home = env.get(accounts.MACHINE_HOME_ENV)
        end
        if type(user_home) == "string" and user_home:sub(1, 1) == "/" then
            local shared_prefix = user_home:gsub("/+$", "") .. "/" .. accounts.AGY_CLI_DIR .. "/"
            if path:sub(1, #shared_prefix) == shared_prefix then
                return under_hook_dirs(accounts.AGY_CLI_DIR .. "/" .. path:sub(#shared_prefix + 1), directories)
            end
        end
    end
    return nil
end

-- read: {attempt_id, path, offset, length} -> {size, data}; length 0 reads
-- only the file's size.
function M.read(raw: unknown): Reply
    local item = bounds.object(raw)
    if not item or bounds.fields(item, {"attempt_id", "path", "offset", "length"}) then return fail("INVALID", "request names attempt_id, path, offset and length") end
    local attempt_id, path = bounds.id(item.attempt_id), bounds.line(item.path, 4096)
    local offset, length = bounds.count(item.offset), bounds.count(item.length)
    if not attempt_id or not path or not offset or not length or length > M.MAX_CHUNK_BYTES then return fail("INVALID", "request names attempt_id, path, offset and length") end
    local binding_context = bounds.object(ctx.get(M.BINDING_KEY))
    if not security.can(M.READ_ACTION, attempt_id) or not binding_context or binding_context.attempt_id ~= attempt_id then
        return fail("DENIED", "only the attempt's own hook reader reads its hook files")
    end
    local db, open_error = store.open()
    if not db then return fail("STORAGE", tostring(open_error)) end
    local row = store.row(db, attempt_id)
    db:release()
    if not row then return fail("NOT_FOUND", "attempt is not recorded") end
    local request, request_error = store.request(row)
    if not request then return fail("STORAGE", tostring(request_error)) end
    local pinned, pin_error = resolver.pin()
    if not pinned then return fail("UNAVAILABLE", tostring(pin_error)) end
    local binding, binding_error = resolver.binding(pinned, request.binding_ref)
    local descriptor_ref = binding and bounds.id((bounds.object(binding.meta) or {}).descriptor_ref)
    if not descriptor_ref then return fail("UNAVAILABLE", binding_error or "attempt driver names no CLI descriptor") end
    local descriptor, descriptor_error = descriptors.load_from(pinned, descriptor_ref)
    if not descriptor then return fail("UNAVAILABLE", tostring(descriptor_error)) end
    local directories = descriptor.hook_files
    local home, home_error = home_of(request)
    if not home then return fail("DENIED", tostring(home_error)) end
    local account_ref = accounts.validate_name(request.account_ref)
    local resolved_account: {kind: "bee" | "host", volume_ref: string, cli_rel: string, os_cli_path: string, signed_in: boolean}? = nil
    local relative, outside = admitted(path, home, directories)
    if not relative and account_ref then
        local resolved, resolve_error = accounts.resolve("agy", account_ref)
        if not resolved then return fail("UNAVAILABLE", tostring(resolve_error)) end
        resolved_account = resolved
        relative = resolve_account_relative(path, resolved, directories)
    end
    if not relative then return fail("DENIED", tostring(outside)) end
    local volume = home.volume
    local target = home.base .. "/" .. relative
    if account_ref and relative:sub(1, #accounts.AGY_CLI_DIR + 1) == accounts.AGY_CLI_DIR .. "/" then
        local resolved = resolved_account
        if not resolved then
            local found, resolve_error = accounts.resolve("agy", account_ref)
            if not found then return fail("UNAVAILABLE", tostring(resolve_error)) end
            resolved = found
        end
        local account_vol, account_error = fs.get(resolved.volume_ref)
        if not account_vol then return fail("UNAVAILABLE", tostring(account_error)) end
        local sub = relative:sub(#accounts.AGY_CLI_DIR + 2)
        volume = account_vol
        target = resolved.cli_rel .. "/" .. sub
        local primary = volume:stat(target)
        if (not primary or primary.type ~= "file") and resolved.kind == "host" and resolved.cli_rel ~= "/" .. accounts.AGY_CLI_DIR then
            local shared = "/" .. accounts.AGY_CLI_DIR .. "/" .. sub
            local fallback = volume:stat(shared)
            if fallback and fallback.type == "file" then target = shared end
        end
    elseif home.base ~= "" then
        local executor_ref, executor_error = resources.executor()
        if not executor_ref then return fail("UNAVAILABLE", tostring(executor_error)) end
        local escape = paths.regular_file(home.directory .. "/" .. tostring(declared(relative, directories)), home.directory .. "/" .. relative, executor_ref)
        if escape then return fail("DENIED", escape) end
    end
    local info = volume:stat(target)
    if not info or info.type ~= "file" then return fail("NOT_FOUND", "hook file is not a regular file") end
    local size = math.floor(tonumber(info.size) or 0)
    if length == 0 then return {ok = true, value = {size = size, data = ""}} end
    if offset > size then return fail("INVALID", "offset is past the end of the file") end
    local file, file_error = volume:open(target, "r")
    if not file then return fail("NOT_FOUND", tostring(file_error)) end
    local _, seek_error = file:seek("set", offset)
    local wanted = math.min(length, size - offset)
    local data: unknown = wanted > 0 and file:read(wanted) or ""
    file:close()
    if seek_error or type(data) ~= "string" or #data ~= wanted then return fail("STORAGE", "hook file is unreadable") end
    return {ok = true, value = {size = size, data = data}}
end

return M

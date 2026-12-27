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

-- declared: the hook_files directory a path relative to HOME lies under.
local function declared(relative: string, directories: {string}): string?
    for _, directory in ipairs(directories) do
        if relative:sub(1, #directory + 1) == directory .. "/" then return directory end
    end
    return nil
end

local function below(path: string, directory: string): string?
    return path:sub(1, #directory + 1) == directory .. "/" and path:sub(#directory + 2) or nil
end

-- shared_place finds the path in what the attempt's named account shares: the
-- paths its descriptor declares, under the names the session, the account and
-- the disk itself give them.
local function shared_place(path: string, home: Home, account_ref: string, shared: {accounts.Shared}, executor: string): (string?, Home?, string?)
    local account, account_error = accounts.resolve("agy", account_ref)
    if not account then return nil, nil, tostring(account_error) end
    local volume, volume_error = fs.get(account.volume_ref)
    if not volume then return nil, nil, tostring(volume_error) end
    local suffix = #accounts.AGY_CLI_DIR + 2
    local root = account.os_cli_path:sub(1, -suffix)
    for _, item in ipairs(shared) do
        if item.kind == "directory" then
            local rest = below(path, home.directory .. "/" .. item.path) or below(path, root .. "/" .. item.path)
            local physical = not rest and paths.resolve(root .. "/" .. item.path, executor) or nil
            if physical then rest = below(path, physical) end
            if rest then return item.path .. "/" .. rest, {volume = volume, base = account.cli_rel:sub(1, -suffix), directory = root}, nil end
        end
    end
    return nil, nil, nil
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
    local request, request_error = store.spec(row)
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
    local executor, executor_error = resources.executor()
    if not executor then return fail("UNAVAILABLE", tostring(executor_error)) end
    if not canonical(path) then return fail("DENIED", "path is not a plain absolute path") end
    local relative, place = below(path, home.directory), home
    local account_ref = accounts.validate_name(request.account_ref)
    if account_ref then
        local shared, shared_error = accounts.shared(descriptor)
        if not shared then return fail("UNAVAILABLE", shared_error or "shared account paths are unavailable") end
        local found, account, account_error = shared_place(path, home, account_ref, shared, executor)
        if account_error then return fail("UNAVAILABLE", account_error) end
        if found and account then relative, place = found, account end
    end
    if not relative then return fail("DENIED", "path is outside the attempt's HOME") end
    local directory = declared(relative, directories)
    if not directory then return fail("DENIED", "path is outside the hook files the attempt's CLI declares under its HOME") end
    local escape = paths.regular_file(place.directory .. "/" .. directory, place.directory .. "/" .. relative, executor)
    if escape then return fail("DENIED", escape) end
    local volume, target = place.volume, place.base .. "/" .. relative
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

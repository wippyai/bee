-- MIT. Machine-level official provider account homes and scoped single-conversation
-- adoption for isolated providers (Antigravity / agy).
--
-- Each named account lives under bee.placement.native.env:account_homes
-- (~/.config/bee/accounts/<provider>/<name>/, mode 0700) and is signed in
-- through the official CLI (`bee account login agy NAME`). Bee never proxies,
-- pools, rotates, or copies live OAuth refresh tokens out of host homes.
-- Per-session Bee config (.gemini/config/{mcp_config,hooks}.json and
-- .agents/AGENTS.md) stays isolated inside the session home while only
-- .gemini/antigravity-cli attaches to the selected account home.
local fs = require("fs")
local exec = require("exec")
local bounds = require("bounds")
local homes = require("homes")
local resources = require("resources")
local quote = require("quote")
local M = {}

M.ACCOUNT_HOMES = "bee.placement.native.env:account_homes"
M.HOST_SOURCE = "bee.env:machine_login_source"
M.AGY_CLI_DIR = ".gemini/antigravity-cli"
M.MAX_ADOPT_FILE_BYTES = 134217728
M.MAX_ADOPT_TOTAL_BYTES = 268435456
M.MAX_ADOPT_FILES = 2048
M.MAX_ADOPT_DEPTH = 8
M.CHUNK_BYTES = 65536

type AccountInfo = {name: string, signed_in: boolean}
type AdoptResult = {adopted: boolean, retained: boolean, files: integer, bytes: integer}

function M.validate_name(value: unknown): string?
    local name = bounds.id(value)
    if not name or name == "default" or #name > 32 or not name:match("^[a-z0-9][a-z0-9._-]*$") then return nil end
    return name
end

function M.validate_resume_id(value: unknown): string?
    local id = bounds.id(value)
    if not id or #id > 128 or not id:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") or id:find("..", 1, true) then return nil end
    return id
end

local function account_volume(): (fs.FS?, string?)
    local vol, err = fs.get(M.ACCOUNT_HOMES)
    if not vol then return nil, "account homes unavailable: " .. tostring(err) end
    return vol, nil
end

local function agy_token_present(vol: fs.FS, base: string): boolean
    local standard = base .. "/antigravity-oauth-token"
    local unified = base .. "/antigravity-oauth-token-unified"
    if vol:exists(standard) == true and not vol:isdir(standard) then return true end
    if vol:exists(unified) == true and not vol:isdir(unified) then return true end
    return false
end

function M.signed_in(provider: string, name: string): boolean
    if provider ~= "agy" or not M.validate_name(name) then return false end
    local vol = account_volume()
    if not vol then return false end
    return agy_token_present(vol, "/agy/" .. name .. "/" .. M.AGY_CLI_DIR)
end

function M.list(provider: string): ({AccountInfo}, string?)
    if provider ~= "agy" then return {}, nil end
    local vol, vol_error = account_volume()
    if not vol then return {}, vol_error end
    local dir = "/agy"
    if vol:exists(dir) ~= true then return {}, nil end
    local iterator, state, first = vol:readdir(dir)
    if not iterator then return {}, nil end
    local items: {AccountInfo} = {}
    for entry in iterator, state, first do
        local name = M.validate_name(entry.name)
        if name and entry.type == "directory" then
            items[#items + 1] = {name = name, signed_in = agy_token_present(vol, dir .. "/" .. name .. "/" .. M.AGY_CLI_DIR)}
        end
    end
    table.sort(items, function(a: AccountInfo, b: AccountInfo): boolean return a.name < b.name end)
    return items, nil
end

local function ensure_parents(vol: fs.FS, path: string): string?
    local current = ""
    for segment in path:gmatch("[^/]+") do
        current = current .. "/" .. segment
        local err = homes.ensure(vol, current)
        if err then return err end
    end
    return nil
end

local function account_cli_os_path(provider: string, name: string): (string?, string?)
    if provider ~= "agy" then return nil, "named accounts are supported for agy only" end
    if not M.validate_name(name) then return nil, "invalid account name" end
    local vol, vol_error = account_volume()
    if not vol then return nil, vol_error end
    local rel = "/" .. provider .. "/" .. name .. "/" .. M.AGY_CLI_DIR
    local ensure_error = ensure_parents(vol, rel)
    if ensure_error then return nil, ensure_error end
    local root_dir, dir_error = resources.directory(M.ACCOUNT_HOMES)
    if not root_dir then return nil, dir_error or "account homes directory unavailable" end
    return root_dir .. rel, nil
end

local function run_sh(executor_ref: string, script: string, arg1: string, arg2: string?): (boolean, string?)
    local executor, exec_error = exec.get(executor_ref)
    if not executor then return false, tostring(exec_error) end
    local argv: {string} = {"sh", "-c", script, "bee-account", arg1}
    if arg2 ~= nil then argv[#argv + 1] = arg2 end
    local proc, cmd_error = executor:exec(quote.line(argv))
    if not proc then executor:release(); return false, tostring(cmd_error) end
    local stderr = proc:stderr_stream()
    local started, start_error = proc:start()
    if not started then executor:release(); return false, tostring(start_error) end
    local detail = stderr:read(4096)
    stderr:close()
    local code, wait_error = proc:wait()
    executor:release()
    if code ~= 0 or wait_error then
        local text = type(detail) == "string" and detail:gsub("%s+$", "") or ""
        return false, text ~= "" and text or tostring(wait_error or ("exit " .. tostring(code)))
    end
    return true, nil
end

-- Attach <session_home_os>/.gemini/antigravity-cli to the named account's
-- .gemini/antigravity-cli directory while leaving .gemini/config per-session.
function M.attach(provider: string, name: string, session_home_os: string, executor_ref: string): string?
    if session_home_os:sub(1, 1) ~= "/" or session_home_os:find("[%c]") then return "invalid session home path" end
    local target, target_error = account_cli_os_path(provider, name)
    if not target then return target_error end
    local link_path = session_home_os .. "/" .. M.AGY_CLI_DIR
    local script = [[
set -eu
target=$1
link=$2
mkdir -p "$(dirname "$link")"
if [ -L "$link" ]; then
    current=$(readlink "$link")
    if [ "$current" = "$target" ]; then exit 0; fi
    echo "session home is already attached to a different account" >&2
    exit 1
fi
if [ -e "$link" ]; then
    echo "session home already contains a local provider state directory" >&2
    exit 1
fi
ln -s "$target" "$link"
]]
    local ok, err = run_sh(executor_ref, script, target, link_path)
    if not ok then return "attach account " .. name .. ": " .. tostring(err) end
    return nil
end

-- Unlink <session_home_os>/.gemini/antigravity-cli only if it is a symlink so
-- session removal never touches the machine-level account directory.
function M.detach(session_home_os: string, executor_ref: string): string?
    if session_home_os:sub(1, 1) ~= "/" or session_home_os:find("[%c]") then return "invalid session home path" end
    local link_path = session_home_os .. "/" .. M.AGY_CLI_DIR
    local ok, err = run_sh(executor_ref, 'set -eu; if [ -L "$1" ]; then rm -f -- "$1"; fi', link_path)
    if not ok then return "detach account link: " .. tostring(err) end
    return nil
end

type CopyBudget = {files: integer, bytes: integer}

local function copy_file(src_vol: fs.FS, src_path: string, dst_vol: fs.FS, dst_path: string, budget: CopyBudget): string?
    local info, stat_error = src_vol:stat(src_path)
    if not info then return "stat " .. src_path .. ": " .. tostring(stat_error) end
    if info.type ~= "file" then return src_path .. " is not a regular file" end
    local size = tonumber(info.size) or 0
    if size > M.MAX_ADOPT_FILE_BYTES then return src_path .. " exceeds single-file adoption limit" end
    if budget.files + 1 > M.MAX_ADOPT_FILES then return "conversation exceeds adopted file count limit" end
    if budget.bytes + size > M.MAX_ADOPT_TOTAL_BYTES then return "conversation exceeds total adoption size limit" end
    local parent = dst_path:match("^(.*)/[^/]+$")
    if parent then
        local parent_error = ensure_parents(dst_vol, parent)
        if parent_error then return parent_error end
    end
    local reader, open_error = src_vol:open(src_path, "r")
    if not reader then return "open source " .. src_path .. ": " .. tostring(open_error) end
    if dst_vol:exists(dst_path) == true then dst_vol:remove(dst_path) end
    local writer, create_error = dst_vol:open(dst_path, "wx")
    if not writer then
        reader:close()
        return "create destination " .. dst_path .. ": " .. tostring(create_error)
    end
    local copied = 0
    local copy_error: string? = nil
    while true do
        local chunk, read_error = reader:read(M.CHUNK_BYTES)
        if chunk == nil then
            if read_error and tostring(read_error) ~= "EOF" then copy_error = "read " .. src_path .. ": " .. tostring(read_error) end
            break
        end
        if type(chunk) ~= "string" or chunk == "" then break end
        copied = copied + #chunk
        if copied > M.MAX_ADOPT_FILE_BYTES or budget.bytes + copied > M.MAX_ADOPT_TOTAL_BYTES then
            copy_error = src_path .. " exceeds adoption size limit"
            break
        end
        local written, write_error = writer:write(chunk)
        if written ~= true then
            copy_error = "write " .. dst_path .. ": " .. tostring(write_error)
            break
        end
    end
    reader:close()
    local closed, close_error = writer:close()
    if not copy_error and closed == false then copy_error = "close " .. dst_path .. ": " .. tostring(close_error) end
    if copy_error then
        dst_vol:remove(dst_path)
        return copy_error
    end
    budget.files = budget.files + 1
    budget.bytes = budget.bytes + copied
    return nil
end

local function copy_tree(src_vol: fs.FS, src_dir: string, dst_vol: fs.FS, dst_dir: string, budget: CopyBudget, depth: integer): string?
    if depth > M.MAX_ADOPT_DEPTH then return "conversation brain directory exceeds nesting limit" end
    local ensure_error = ensure_parents(dst_vol, dst_dir)
    if ensure_error then return ensure_error end
    local iterator, state, first = src_vol:readdir(src_dir)
    if not iterator then return "read " .. src_dir .. ": " .. tostring(state) end
    for entry in iterator, state, first do
        local name = tostring(entry.name)
        if name ~= "." and name ~= ".." and not name:find("/", 1, true) then
            local child_src = src_dir .. "/" .. name
            local child_dst = dst_dir .. "/" .. name
            if entry.type == "directory" then
                local nested = copy_tree(src_vol, child_src, dst_vol, child_dst, budget, depth + 1)
                if nested then return nested end
            elseif entry.type == "file" then
                local file_error = copy_file(src_vol, child_src, dst_vol, child_dst, budget)
                if file_error then return file_error end
            end
        end
    end
    return nil
end

-- Scoped single-conversation adoption for agy: copies only the requested
-- conversation (<ID>.db, optional -wal/-shm, optional annotations/<ID>.pbtxt,
-- and optional brain/<ID>/) from the host's ~/.gemini/antigravity-cli into the
-- target Bee account home (or session home) once. Never overwrites an existing
-- conversation DB already present in the target home.
function M.adopt_conversation(provider: string, account_ref: string?, session_home_path: string, resume_ref: string): (AdoptResult?, string?)
    if provider ~= "agy" then return {adopted = false, retained = false, files = 0, bytes = 0}, nil end
    local id = M.validate_resume_id(resume_ref)
    if not id then return nil, "resume_ref is not a safe conversation identifier" end
    local dst_vol: fs.FS? = nil
    local dst_base: string
    if account_ref then
        if not M.validate_name(account_ref) then return nil, "invalid account name" end
        local vol, vol_error = account_volume()
        if not vol then return nil, vol_error end
        dst_vol = vol
        dst_base = "/agy/" .. account_ref .. "/" .. M.AGY_CLI_DIR
    else
        local vol, vol_error = homes.private_volume()
        if not vol then return nil, vol_error end
        dst_vol = vol
        dst_base = session_home_path .. "/home/" .. M.AGY_CLI_DIR
    end
    local target_vol = assert(dst_vol)
    local target_db = dst_base .. "/conversations/" .. id .. ".db"
    if target_vol:exists(target_db) == true then
        return {adopted = false, retained = true, files = 0, bytes = 0}, nil
    end
    local src_vol, src_error = fs.get(M.HOST_SOURCE)
    if not src_vol then return nil, "host home unavailable for conversation adoption: " .. tostring(src_error) end
    local src_base = "/" .. M.AGY_CLI_DIR
    local src_db = src_base .. "/conversations/" .. id .. ".db"
    if src_vol:exists(src_db) ~= true then
        return nil, "Antigravity conversation " .. id .. " was not found in ~/.gemini/antigravity-cli/conversations/"
    end
    local budget: CopyBudget = {files = 0, bytes = 0}
    local src_annotation = src_base .. "/annotations/" .. id .. ".pbtxt"
    if src_vol:exists(src_annotation) == true then
        local err = copy_file(src_vol, src_annotation, target_vol, dst_base .. "/annotations/" .. id .. ".pbtxt", budget)
        if err then return nil, err end
    end
    local src_brain = src_base .. "/brain/" .. id
    if src_vol:exists(src_brain) == true and src_vol:isdir(src_brain) then
        local err = copy_tree(src_vol, src_brain, target_vol, dst_base .. "/brain/" .. id, budget, 0)
        if err then return nil, err end
    end
    for _, suffix in ipairs({"-wal", "-shm"}) do
        local sidecar = src_db .. suffix
        if src_vol:exists(sidecar) == true then
            local err = copy_file(src_vol, sidecar, target_vol, target_db .. suffix, budget)
            if err then return nil, err end
        end
    end
    -- Copy the main .db file last so an interrupted adoption leaves target_db
    -- absent and allows a clean retry.
    local db_error = copy_file(src_vol, src_db, target_vol, target_db, budget)
    if db_error then return nil, db_error end
    return {adopted = true, retained = false, files = budget.files, bytes = budget.bytes}, nil
end

return M

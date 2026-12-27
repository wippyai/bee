-- MIT. Machine-level official provider account homes and scoped single-conversation
-- adoption for isolated providers (Antigravity / agy).
--
-- Supports both:
--   1. Existing official host agy accounts without re-authentication:
--      - ~/.agy-profiles/<name>/.gemini/antigravity-cli (e.g. b, c, zen)
--      - ~/.gemini/antigravity-cli (for account "a" when no ~/.agy-profiles/a exists)
--   2. Bee-managed isolated accounts under ~/.config/bee/accounts/agy/<name>/
--      signed in via `bee account login agy NAME`.
--
-- Bee never proxies, pools, rotates, or copies live OAuth refresh tokens.
-- A session's home stays its own, settings and configuration included; only the
-- login and conversation paths the driver's descriptor declares are links to
-- the selected account.
local env = require("env")
local fs = require("fs")
local exec = require("exec")
local bounds = require("bounds")
local homes = require("homes")
local resources = require("resources")
local quote = require("quote")
local M = {}

M.ACCOUNT_HOMES = "bee.placement.native.env:account_homes"
M.USER_HOME_FILES = "bee.placement.native.env:user_home_files"
M.USER_HOME_ENV = "bee.env:user_home"
M.HOST_SOURCE = "bee.env:machine_login_source"
M.MACHINE_HOME_ENV = "bee.env:machine_home"
M.AGY_CLI_DIR = ".gemini/antigravity-cli"
M.MAX_ADOPT_FILE_BYTES = 134217728
M.MAX_ADOPT_TOTAL_BYTES = 268435456
M.MAX_ADOPT_FILES = 2048
M.MAX_ADOPT_DEPTH = 8
M.CHUNK_BYTES = 65536

type AccountInfo = {name: string, signed_in: boolean, source: string?}
type ResolvedAccount = {kind: "bee" | "host", volume_ref: string, cli_rel: string, os_cli_path: string, signed_in: boolean}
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

local function host_user_home(): (fs.FS?, string?, string?)
    local configured = env.get(M.USER_HOME_ENV)
    if type(configured) == "string" and configured:sub(1, 1) == "/" then
        local vol = fs.get(M.USER_HOME_FILES)
        if vol then return vol, M.USER_HOME_FILES, configured:gsub("/+$", "") end
    end
    local machine = env.get(M.MACHINE_HOME_ENV)
    if type(machine) == "string" and machine:sub(1, 1) == "/" then
        local vol = fs.get(M.HOST_SOURCE)
        if vol then return vol, M.HOST_SOURCE, machine:gsub("/+$", "") end
    end
    return nil, nil, nil
end

local function agy_token_present(vol: fs.FS, base: string): boolean
    local standard = base .. "/antigravity-oauth-token"
    local unified = base .. "/antigravity-oauth-token-unified"
    if vol:exists(standard) == true and not vol:isdir(standard) then return true end
    if vol:exists(unified) == true and not vol:isdir(unified) then return true end
    return false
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

-- Resolve an agy account name without copying tokens:
-- 1. Already signed-in Bee-managed account (~/.config/bee/accounts/agy/<name>)
-- 2. Existing host ~/.agy-profiles/<name>/.gemini/antigravity-cli (zero re-auth)
-- 3. Existing host ~/.gemini/antigravity-cli for "a" (zero re-auth)
-- 4. Unsigned Bee-managed account directory (prompts `bee account login agy <name>`)
function M.resolve(provider: string, name: string): (ResolvedAccount?, string?)
    if provider ~= "agy" then return nil, "named accounts are supported for agy only" end
    if not M.validate_name(name) then return nil, "invalid account name" end
    local acct_vol, acct_err = account_volume()
    if not acct_vol then return nil, acct_err end
    local acct_root, root_err = resources.directory(M.ACCOUNT_HOMES)
    if not acct_root then return nil, root_err or "account homes directory unavailable" end
    local bee_rel = "/agy/" .. name .. "/" .. M.AGY_CLI_DIR
    if agy_token_present(acct_vol, bee_rel) then
        return {kind = "bee", volume_ref = M.ACCOUNT_HOMES, cli_rel = bee_rel, os_cli_path = acct_root .. bee_rel, signed_in = true}, nil
    end
    local host_vol, host_ref, host_root = host_user_home()
    if host_vol and host_ref and host_root then
        local profile_rel = "/.agy-profiles/" .. name .. "/" .. M.AGY_CLI_DIR
        if host_vol:exists(profile_rel) == true and host_vol:isdir(profile_rel) and agy_token_present(host_vol, profile_rel) then
            return {kind = "host", volume_ref = host_ref, cli_rel = profile_rel, os_cli_path = host_root .. profile_rel, signed_in = true}, nil
        end
        if name == "a" then
            local default_rel = "/" .. M.AGY_CLI_DIR
            if host_vol:exists(default_rel) == true and host_vol:isdir(default_rel) and agy_token_present(host_vol, default_rel) then
                return {kind = "host", volume_ref = host_ref, cli_rel = default_rel, os_cli_path = host_root .. default_rel, signed_in = true}, nil
            end
        end
    end
    return {kind = "bee", volume_ref = M.ACCOUNT_HOMES, cli_rel = bee_rel, os_cli_path = acct_root .. bee_rel, signed_in = false}, nil
end

function M.signed_in(provider: string, name: string): boolean
    local resolved = M.resolve(provider, name)
    return resolved ~= nil and resolved.signed_in == true
end

function M.list(provider: string): ({AccountInfo}, string?)
    if provider ~= "agy" then return {}, nil end
    local by_name: {[string]: AccountInfo} = {}
    local host_vol, _, host_root = host_user_home()
    if host_vol and host_root then
        if agy_token_present(host_vol, "/" .. M.AGY_CLI_DIR) then
            by_name["a"] = {name = "a", signed_in = true, source = "host:" .. host_root}
        end
        if host_vol:exists("/.agy-profiles") == true and host_vol:isdir("/.agy-profiles") then
            local iterator, state, first = host_vol:readdir("/.agy-profiles")
            if iterator then
                for entry in iterator, state, first do
                    local name = M.validate_name(entry.name)
                    if name and entry.type == "directory" then
                        local cli_rel = "/.agy-profiles/" .. name .. "/" .. M.AGY_CLI_DIR
                        if host_vol:exists(cli_rel) == true and host_vol:isdir(cli_rel) then
                            by_name[name] = {name = name, signed_in = agy_token_present(host_vol, cli_rel), source = "host:" .. host_root .. "/.agy-profiles/" .. name}
                        end
                    end
                end
            end
        end
    end
    local vol, vol_error = account_volume()
    if vol and vol:exists("/agy") == true then
        local iterator, state, first = vol:readdir("/agy")
        if iterator then
            for entry in iterator, state, first do
                local name = M.validate_name(entry.name)
                if name and entry.type == "directory" then
                    local signed = agy_token_present(vol, "/agy/" .. name .. "/" .. M.AGY_CLI_DIR)
                    local prior = by_name[name]
                    if not prior or signed or not prior.signed_in then
                        by_name[name] = {name = name, signed_in = signed, source = "bee"}
                    end
                end
            end
        end
    elseif not vol and next(by_name) == nil then
        return {}, vol_error
    end
    local items: {AccountInfo} = {}
    for _, item in pairs(by_name) do items[#items + 1] = item end
    table.sort(items, function(a: AccountInfo, b: AccountInfo): boolean return a.name < b.name end)
    return items, nil
end

local function account_cli_os_path(provider: string, name: string): (string?, string?)
    local resolved, resolve_error = M.resolve(provider, name)
    if not resolved then return nil, resolve_error end
    if resolved.kind == "bee" then
        local vol, vol_error = account_volume()
        if not vol then return nil, vol_error end
        local ensure_error = ensure_parents(vol, resolved.cli_rel)
        if ensure_error then return nil, ensure_error end
    end
    return resolved.os_cli_path, nil
end

local function run_sh(executor_ref: string, script: string, arguments: {string}): (boolean, string?)
    local executor, exec_error = exec.get(executor_ref)
    if not executor then return false, tostring(exec_error) end
    local argv: {string} = {"sh", "-c", script, "bee-account"}
    for _, argument in ipairs(arguments) do argv[#argv + 1] = argument end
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

-- shared reads what a driver's CLI declares that the sessions of one named
-- account share.
type Shared = {path: string, kind: string}
function M.shared(descriptor: {provider_home: {[string]: unknown}}?): ({Shared}?, string?)
    local declared = descriptor and bounds.array(descriptor.provider_home.shared, 16)
    if not declared or #declared == 0 then return nil, "this driver declares nothing the sessions of a named account share" end
    local found: {Shared} = {}
    for index, raw in ipairs(declared) do
        local item = bounds.object(raw)
        local path, kind = item and bounds.subpath(item.path), item and bounds.member(item.kind, {"file", "directory"})
        if not path or path == "" or not kind then return nil, "the driver's shared account paths are malformed" end
        found[index] = {path = path, kind = kind}
    end
    return found, nil
end

-- attach links each declared path of the account into the session's home, and
-- nothing else of it. A login file the CLI replaced with one of its own is
-- the account's newer login: it goes back to the account first, when it is a
-- plain file of the user Bee runs as, held under no other name, and neither it
-- nor its directories lead anywhere else.
function M.attach(provider: string, name: string, session_home_os: string, executor_ref: string, shared: {Shared}): string?
    if session_home_os:sub(1, 1) ~= "/" or session_home_os:find("[%c]") then return "invalid session home path" end
    local target, target_error = account_cli_os_path(provider, name)
    if not target then return target_error end
    local arguments: {string} = {target:sub(1, #target - #M.AGY_CLI_DIR - 1), session_home_os}
    for _, item in ipairs(shared) do arguments[#arguments + 1], arguments[#arguments + 2] = item.kind, item.path end
    local ok, err = run_sh(executor_ref, [[
set -eu
umask 077
account=$1
home=$2
held=$(CDPATH= cd -P -- "$home" && pwd -P)
shift 2
while [ $# -gt 0 ]; do
    kind=$1
    target=$account/$2
    link=$home/$2
    shift 2
    mkdir -p "$(dirname "$link")" "$(dirname "$target")"
    if [ "$(CDPATH= cd -P -- "$(dirname "$link")" && pwd -P)/" != "$held/$(dirname "${link#"$home"/}")/" ]; then echo "session home leads elsewhere at ${link#"$home"/}" >&2; exit 1; fi
    if [ "$kind" = directory ]; then mkdir -p "$target"; fi
    if [ -L "$link" ]; then
        if [ "$(readlink "$link")" = "$target" ]; then continue; fi
        echo "session home is already attached to a different account" >&2
        exit 1
    fi
    if [ -e "$link" ]; then
        if [ "$kind" != file ] || [ ! -f "$link" ]; then echo "session home already contains its own ${link#"$home"/}" >&2; exit 1; fi
        if [ -z "$(find "$link" -prune -type f -user "$(id -u)" -links 1)" ] || [ -L "$target" ]; then echo "session home holds a login that is not this account's own file: ${link#"$home"/}" >&2; exit 1; fi
        copy=$(mktemp "$target.XXXXXX")
        cp -P "$link" "$copy"
        mv -f "$copy" "$target"
        rm -f "$link"
    fi
    ln -s "$target" "$link"
done
]], arguments)
    if not ok then return "attach account " .. name .. ": " .. tostring(err) end
    return nil
end

-- detach removes the links of a session's home, so removing the session never
-- touches its account.
function M.detach(session_home_os: string, executor_ref: string): string?
    if session_home_os:sub(1, 1) ~= "/" or session_home_os:find("[%c]") then return "invalid session home path" end
    local ok, err = run_sh(executor_ref, 'set -eu; if [ -d "$1" ]; then find "$1" -maxdepth 2 -type l -exec rm -f -- {} +; fi', {session_home_os .. "/" .. M.AGY_CLI_DIR})
    if not ok then return "detach account links: " .. tostring(err) end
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

-- Scoped single-conversation adoption for agy:
-- For host-attached accounts (~/.agy-profiles/<name> or ~/.gemini/antigravity-cli),
-- conversations are already live in place (zero copy) — just verify the DB exists.
-- For Bee-managed or isolated session homes, copy only the requested conversation
-- once from the host ~/.gemini/antigravity-cli without overwriting existing copies.
function M.adopt_conversation(provider: string, account_ref: string?, session_home_path: string, resume_ref: string): (AdoptResult?, string?)
    if provider ~= "agy" then return {adopted = false, retained = false, files = 0, bytes = 0}, nil end
    local id = M.validate_resume_id(resume_ref)
    if not id then return nil, "resume_ref is not a safe conversation identifier" end
    local dst_vol: fs.FS? = nil
    local dst_base: string
    if account_ref then
        local resolved, resolve_error = M.resolve("agy", account_ref)
        if not resolved then return nil, resolve_error end
        if resolved.kind == "host" then
            local host_vol, vol_err = fs.get(resolved.volume_ref)
            if not host_vol then return nil, "host account home unavailable: " .. tostring(vol_err) end
            local live_db = resolved.cli_rel .. "/conversations/" .. id .. ".db"
            if host_vol:exists(live_db) == true then
                return {adopted = false, retained = true, files = 0, bytes = 0}, nil
            end
            return nil, "Antigravity conversation " .. id .. " was not found in " .. resolved.os_cli_path .. "/conversations/"
        end
        local vol, vol_error = account_volume()
        if not vol then return nil, vol_error end
        dst_vol = vol
        dst_base = resolved.cli_rel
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
    local src_vol = host_user_home()
    if not src_vol then return nil, "host home unavailable for conversation adoption" end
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
    local db_error = copy_file(src_vol, src_db, target_vol, target_db, budget)
    if db_error then return nil, db_error end
    return {adopted = true, retained = false, files = budget.files, bytes = budget.bytes}, nil
end

return M

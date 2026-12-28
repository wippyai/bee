-- SPDX-License-Identifier: MIT
-- The folders that hold this node's own state, and where a folder stands to
-- them. No grant, mount or working folder is inside one, and a mechanism that
-- reaches a whole tree masks them or refuses a folder that contains one.
local env = require("env")
local exec = require("exec")
local registry = require("registry")
local system = require("system")
local bounds = require("bounds")
local folders = require("folders")
local quote = require("quote")
local M = {}

M.EXECUTOR = "bee.node:path_executor"
-- The node's state folder is the folder its database and environment file lie
-- in; the built application and a source run both bind them there.
M.STATE_FILES = {"bee:db_path", "bee:env_path"}
-- Folders of Bee's own that a host may place outside the state folder.
M.STATE_FOLDERS = {"bee.capability:app_databases", "bee.placement.native.env:account_homes"}
M.PLACEMENT_ROOT_REF = "bee.placement.native.env:root_ref"
M.HOME = "bee.env:machine_home"
M.CONFIG_HOME = "bee.env:machine_config_home"

type Relation = {inside: string?, contains: {string}}
M.Relation = Relation

local function value_of(id: string): (string?, string?)
    local value, err = env.get(id)
    if err then return nil, "private state variable " .. id .. " is unavailable: " .. tostring(err) end
    if type(value) ~= "string" then return nil, nil end
    return value, nil
end

-- absolute places a relative path below the working folder.
function M.absolute(path: string, cwd: string): string
    if path:sub(1, 1) == "/" then return path end
    local relative = path:gsub("^%./", "")
    if relative == "" or relative == "." then return cwd end
    return cwd .. "/" .. relative
end

local function parent(path: string): string
    local found = path:match("^(.*)/[^/]*$")
    if not found or found == "" then return "/" end
    return found
end

-- node answers this node's private folders as absolute paths.
function M.node(): ({string}?, string?)
    local cwd, cwd_error = system.process.cwd()
    if cwd_error or type(cwd) ~= "string" or cwd == "" then return nil, "the node's working folder is unavailable" end
    local found: {string} = {}
    for _, id in ipairs(M.STATE_FILES) do
        local file, file_error = value_of(id)
        if not file or file == "" then return nil, file_error or ("private state variable " .. id .. " is unset") end
        found[#found + 1] = parent(M.absolute(file, cwd))
    end
    local roots: {string} = {}
    for _, id in ipairs(M.STATE_FOLDERS) do roots[#roots + 1] = id end
    local placement = registry.get(M.PLACEMENT_ROOT_REF)
    local data = placement and bounds.object(placement.data) or nil
    local placement_root = data and bounds.id(data.resource_ref) or nil
    if not placement_root then return nil, "the placement root is not linked" end
    roots[#roots + 1] = placement_root
    for _, root in ipairs(roots) do
        local directory, directory_error = folders.directory(root)
        if not directory then return nil, directory_error end
        found[#found + 1] = directory
    end
    -- The machine's Bee configuration holds the hive's keys and accounts.
    local home, home_error = value_of(M.HOME)
    if home_error then return nil, home_error end
    local config, config_error = value_of(M.CONFIG_HOME)
    if config_error then return nil, config_error end
    if config and config:sub(1, 1) == "/" then found[#found + 1] = config .. "/bee" end
    if home and home:sub(1, 1) == "/" then
        if not config or config:sub(1, 1) ~= "/" then found[#found + 1] = home .. "/.config/bee" end
        found[#found + 1] = home .. "/Library/Application Support/bee"
    end
    return found, nil
end

-- physical resolves every link of a path, keeping the names that do not exist
-- yet. Directories compare by device and inode, so another spelling or case of
-- one directory is that directory.
local SCRIPT = [[
set -eu
physical() {
    p=$1; hops=0
    while [ -L "$p" ]; do
        hops=$((hops + 1)); [ "$hops" -le 40 ] || return 1
        t=$(readlink "$p") || return 1
        case $t in /*) p=$t ;; *) p=$(dirname "$p")/$t ;; esac
    done
    if [ -d "$p" ]; then (CDPATH= cd -P -- "$p" && pwd -P); return; fi
    name=$(basename "$p")
    case $name in .|..) return 1 ;; esac
    above=$(physical "$(dirname "$p")") || return 1
    printf '%s/%s\n' "${above%/}" "$name"
}
same() { [ "$1" = "$2" ] || [ "$1" -ef "$2" ]; }
candidate=$(physical "$1"); shift
for entry in "$@"; do
    private=$(physical "$entry")
    at=$candidate
    while :; do
        if same "$at" "$private"; then printf 'inside\t%s\n' "$private"; break; fi
        [ "$at" != / ] || break
        at=$(dirname "$at")
    done
    at=$private; below=
    while [ "$at" != / ]; do
        below=$(basename "$at")${below:+/$below}
        at=$(dirname "$at")
        if same "$at" "$candidate"; then printf 'contains\t%s\n' "$below"; break; fi
    done
done
echo end
]]

local function run(script: string, arguments: {string}, executor_ref: string): (string?, string?)
    local argv: {string} = {"sh", "-c", script, "bee-private"}
    for _, item in ipairs(arguments) do
        if item:sub(1, 1) ~= "/" or #item > 8192 or item:find("%c") then return nil, "invalid absolute directory" end
        argv[#argv + 1] = item
    end
    local executor, err = exec.get(executor_ref)
    if not executor then return nil, tostring(err) end
    local proc, command_error = executor:exec(quote.line(argv))
    if not proc then executor:release(); return nil, tostring(command_error) end
    local stdout = proc:stdout_stream()
    local started, start_error = proc:start()
    if not started then executor:release(); return nil, tostring(start_error) end
    local chunks: {string} = {}
    local size = 0
    while size <= 262144 do
        local chunk = stdout:read(8192)
        if not chunk or chunk == "" then break end
        size = size + #tostring(chunk)
        chunks[#chunks + 1] = tostring(chunk)
    end
    stdout:close()
    local code, wait_error = proc:wait()
    executor:release()
    local output = table.concat(chunks)
    if code ~= 0 or wait_error or not (output == "end\n" or output:sub(-5) == "\nend\n") then
        return nil, "the folder could not be resolved"
    end
    return output, nil
end

-- A mask needs a folder to lie on, so a private folder that is about to be
-- masked exists first, owned by Bee. One whose parent is absent holds nothing
-- and is left out.
local HOLD = [[
set -eu
for folder in "$@"; do
    [ -d "$folder" ] || { [ -d "$(dirname "$folder")" ] && mkdir -m 700 "$folder"; } || continue
    printf 'held\t%s\n' "$folder"
done
echo end
]]

-- hold answers which of the folders, named relative to path, exist to be
-- masked, creating those of them that can be.
function M.hold(path: string, below: {string}, executor_ref: string): ({string}?, string?)
    local folders_below: {string} = {}
    local prefix = path == "/" and "/" or path .. "/"
    for _, item in ipairs(below) do folders_below[#folders_below + 1] = prefix .. item end
    local output, err = run(HOLD, folders_below, executor_ref)
    if not output then return nil, err end
    local held: {string} = {}
    for value in output:gmatch("held\t([^\n]*)\n") do held[#held + 1] = value:sub(#prefix + 1) end
    return held, nil
end

-- relation is where path stands to the private folders: inside names the one
-- it is or lies in, contains lists those below it, relative to it.
function M.relation(path: string, private: {string}, executor_ref: string): (Relation?, string?)
    local output, err = run(SCRIPT, {path, table.unpack(private)}, executor_ref)
    if not output then return nil, tostring(err) .. ": " .. path end
    local found: Relation = {inside = nil, contains = {}}
    local below: {string} = {}
    for kind, value in output:gmatch("(%a+)\t([^\n]*)\n") do
        if kind == "inside" then found.inside = value else below[#below + 1] = value end
    end
    -- A private folder below another one is covered by it.
    table.sort(below)
    for _, item in ipairs(below) do
        local covered = false
        for _, kept in ipairs(found.contains) do
            if item == kept or item:sub(1, #kept + 1) == kept .. "/" then covered = true end
        end
        if not covered then found.contains[#found.contains + 1] = item end
    end
    return found, nil
end

return M

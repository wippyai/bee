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
-- The state directory the host runs this node in.
M.STATE_DIR = "bee.env:state_dir"
-- The database and the environment file are Bee's own wherever they are
-- placed, with the database's journal files.
M.STATE_FILES = {"bee:db_path", "bee:env_path"}
M.DATABASE_SUFFIXES = {"-wal", "-shm", "-journal"}
-- Folders of Bee's own that a host may place outside the state directory.
M.STATE_FOLDERS = {"bee.capability:app_databases", "bee.placement.native.env:account_homes"}
M.PLACEMENT_ROOT_REF = "bee.placement.native.env:root_ref"
M.HOME = "bee.env:machine_home"
M.CONFIG_HOME = "bee.env:machine_config_home"
-- The names of Bee's own state folders: a source run's and the application's.
M.OWNED = {".bee", ".wippy"}

M.INSIDE = "the folder is Bee's private state"
M.REACHES = "the folder reaches Bee's private state"
M.UNMASKABLE = "the folder holds Bee's private state where it cannot be hidden"

type Relation = {inside: string?, contains: {string}, present: {[string]: boolean}}
M.Relation = Relation
-- Mode is what a caller does with a folder: work in it, expose its whole tree,
-- or expose its tree with Bee's folders masked.
type Mode = "inside" | "tree" | "mask"
M.Mode = Mode
-- masks name folders directly below the asked one.
type Answer = {allowed: boolean, reason: string?, masks: {string}?}
M.Answer = Answer

local function value_of(id: string): (string?, string?)
    local value, err = env.get(id)
    if err and not errors.is(err, errors.NOT_FOUND) then return nil, "Bee cannot read " .. id .. ": " .. tostring(err) end
    if type(value) ~= "string" or value == "" then return nil, nil end
    return value, nil
end

-- absolute places a relative path below the working folder.
function M.absolute(path: string, cwd: string): string
    if path:sub(1, 1) == "/" then return path end
    local relative = path:gsub("^%./", "")
    if relative == "" or relative == "." then return cwd end
    return cwd .. "/" .. relative
end

-- machine_config is the folders the machine's Bee configuration may lie in:
-- the hive's keys and the accounts.
function M.machine_config(home: string?, config: string?): ({string}?, string?)
    if not home or home:sub(1, 1) ~= "/" then
        return nil, "Bee cannot locate its private configuration: HOME names no absolute folder; set HOME and start Bee again"
    end
    local found: {string} = {}
    if config and config ~= "" then
        if config:sub(1, 1) ~= "/" then
            return nil, "Bee cannot locate its private configuration: XDG_CONFIG_HOME is not an absolute folder; unset it or make it absolute and start Bee again"
        end
        found[#found + 1] = config .. "/bee"
    end
    found[#found + 1] = home .. "/.config/bee"
    found[#found + 1] = home .. "/Library/Application Support/bee"
    return found, nil
end

-- node answers this node's private folders as absolute paths, or why one of
-- them cannot be located.
function M.node(): ({string}?, string?)
    local cwd, cwd_error = system.process.cwd()
    if cwd_error or type(cwd) ~= "string" or cwd == "" then return nil, "the node's working folder is unavailable" end
    local state, state_error = value_of(M.STATE_DIR)
    if not state or state:sub(1, 1) ~= "/" then
        return nil, state_error or "Bee cannot locate its state directory: this Bee executable names none; build it again from this source"
    end
    local found: {string} = {state}
    for _, id in ipairs(M.STATE_FILES) do
        local file, file_error = value_of(id)
        if not file then return nil, file_error or ("Bee cannot locate its private state: " .. id .. " is unset") end
        local placed = M.absolute(file, cwd)
        found[#found + 1] = placed
        if id == "bee:db_path" then
            for _, suffix in ipairs(M.DATABASE_SUFFIXES) do found[#found + 1] = placed .. suffix end
        end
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
    local home, home_error = value_of(M.HOME)
    if home_error then return nil, home_error end
    local config, config_error = value_of(M.CONFIG_HOME)
    if config_error then return nil, config_error end
    local machine, machine_error = M.machine_config(home, config)
    if not machine then return nil, machine_error end
    for _, folder in ipairs(machine) do found[#found + 1] = folder end
    return found, nil
end

-- physical resolves every link of a path, keeping the names that do not exist
-- yet. Directories compare by device and inode, so another spelling or case of
-- one directory is that directory.
local SCRIPT = [[
set -eu
trim() { p=$1; while :; do case $p in ?*/) p=${p%/} ;; *) break ;; esac; done; }
up() { u=${1%/*}; [ -n "$u" ] || u=/; }
physical() {
    trim "$1"; hops=0
    while [ -L "$p" ]; do
        hops=$((hops + 1)); [ "$hops" -le 40 ] || return 1
        t=$(readlink "$p") || return 1
        case $t in /*) trim "$t" ;; *) up "$p"; trim "$u/$t" ;; esac
    done
    if [ -d "$p" ]; then CDPATH= cd -P -- "$p" && pwd -P; return; fi
    name=${p##*/}
    up "$p"
    above=$(physical "$u") || return 1
    case $name in
        .) printf '%s\n' "$above" ;;
        ..) up "$above"; printf '%s\n' "$u" ;;
        *) printf '%s/%s\n' "${above%/}" "$name" ;;
    esac
}
same() { [ "$1" = "$2" ] || [ "$1" -ef "$2" ]; }
candidate=$(physical "$1"); shift
for entry in "$@"; do
    private=$(physical "$entry")
    at=$candidate
    while :; do
        if same "$at" "$private"; then printf 'inside\t%s\n' "$private"; break; fi
        [ "$at" != / ] || break
        up "$at"; at=$u
    done
    at=$private; below=
    while [ "$at" != / ]; do
        below=${at##*/}${below:+/$below}
        up "$at"; at=$u
        if same "$at" "$candidate"; then
            printf 'contains\t%s\n' "$below"
            if [ -d "${candidate%/}/${below%%/*}" ]; then printf 'present\t%s\n' "${below%%/*}"; fi
            break
        fi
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

-- relation is where path stands to the private folders: inside names the one
-- it is or lies in, contains lists those below it, relative to it, and present
-- marks which of their first folders below path exist.
function M.relation(path: string, private: {string}, executor_ref: string): (Relation?, string?)
    local output, err = run(SCRIPT, {path, table.unpack(private)}, executor_ref)
    if not output then return nil, tostring(err) .. ": " .. path end
    local found: Relation = {inside = nil, contains = {}, present = {}}
    local below: {string} = {}
    for kind, value in output:gmatch("(%a+)\t([^\n]*)\n") do
        if kind == "inside" then found.inside = value
        elseif kind == "present" then found.present[value] = true
        else below[#below + 1] = value end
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

-- masks are the folders directly below path that hide every private folder in
-- it. A mask holds only where a container cannot move it: on a folder that is
-- private itself or one of Bee's own, directly below the mount.
local function masks(relation: Relation): {string}?
    local private: {[string]: boolean} = {}
    for _, item in ipairs(relation.contains) do private[item] = true end
    local found: {string} = {}
    local seen: {[string]: boolean} = {}
    for _, item in ipairs(relation.contains) do
        local first = item:match("^[^/]+") or item
        local owned = private[first] == true
        for _, name in ipairs(M.OWNED) do owned = owned or first == name end
        if not owned or not relation.present[first] then return nil end
        if not seen[first] then seen[first] = true; found[#found + 1] = first end
    end
    return found
end

-- answer is whether a caller may use path as mode says.
function M.answer(path: string, private: {string}, mode: Mode, executor_ref: string): (Answer?, string?)
    local relation, err = M.relation(path, private, executor_ref)
    if not relation then return nil, err end
    if relation.inside then return {allowed = false, reason = M.INSIDE}, nil end
    if mode == "inside" or #relation.contains == 0 then return {allowed = true}, nil end
    if mode == "tree" then return {allowed = false, reason = M.REACHES}, nil end
    local hidden = masks(relation)
    if not hidden then return {allowed = false, reason = M.UNMASKABLE}, nil end
    return {allowed = true, masks = hidden}, nil
end

return M

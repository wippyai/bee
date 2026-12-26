-- MIT. Physical directory containment at the native filesystem boundary.
local exec = require("exec")
local quote = require("quote")
local M = {}

-- run executes one shell script with positional arguments and returns what it
-- wrote when it succeeds.
local function run(script: string, arguments: {string}, executor_ref: string): (string?, string?)
    local executor, err = exec.get(executor_ref)
    if not executor then return nil, tostring(err) end
    local argv: {string} = {"sh", "-c", script, "bee-path"}
    for _, argument in ipairs(arguments) do argv[#argv + 1] = argument end
    local proc, command_error = executor:exec(quote.line(argv))
    if not proc then executor:release(); return nil, tostring(command_error) end
    local stdout = proc:stdout_stream()
    local started, start_error = proc:start()
    if not started then executor:release(); return nil, tostring(start_error) end
    local output = stdout:read(8194)
    stdout:close()
    local code, wait_error = proc:wait()
    executor:release()
    if code ~= 0 or wait_error then return nil, tostring(wait_error or "exit " .. tostring(code)) end
    return type(output) == "string" and output or "", nil
end

local function absolute(path: string): boolean
    return path:sub(1, 1) == "/" and #path <= 8192 and not path:find("[%c]")
end

function M.resolve(path: string, executor_ref: string): (string?, string?)
    if not absolute(path) then return nil, "invalid absolute directory" end
    local output = run('CDPATH= cd -P -- "$1" && pwd -P', {path}, executor_ref)
    if not output then return nil, "cannot resolve directory " .. path end
    local physical = output:gsub("\n$", "")
    if physical:sub(1, 1) ~= "/" or physical:find("[%c]") then return nil, "invalid physical directory" end
    return physical, nil
end

type Identity = {path: string, dev: string?, ino: string?}
-- identity names the directory a path leads to: its physical path and, where
-- the system's stat reports them, its device and inode. It is refused when
-- that directory lies outside root, however the path is spelled.
function M.identity(path: string, executor_ref: string, root: string): (Identity?, string?)
    if not absolute(path) or not absolute(root) then return nil, "invalid absolute directory" end
    local output = run([[
set -eu
CDPATH= cd -P -- "$1"
identity=$({ stat -c '%d %i' . || stat -f '%d %i' . || :; } 2>/dev/null)
held=$(pwd -P)
CDPATH= cd -P -- "$2"
printf '%s\n%s\n%s\n' "$identity" "$held" "$(pwd -P)"]], {path, root}, executor_ref)
    local measured, physical, bound = (output or ""):match("^([^\n]*)\n(/[^%c]*)\n(/[^%c]*)\n$")
    if not measured or not physical or not bound then return nil, "cannot resolve directory " .. path end
    if not M.contains(bound, physical) then return nil, "the directory lies outside its root: " .. physical end
    local dev, ino = measured:match("^(%d+) (%d+)$")
    return {path = physical, dev = dev, ino = ino}, nil
end

-- owned reports why the user Bee runs as does not own the directory at path
-- itself, or why that path is a link to another.
function M.owned(path: string, executor_ref: string): string?
    if not absolute(path) then return "invalid absolute directory" end
    return run('[ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]', {path}, executor_ref) == nil and "it is a link or belongs to another user" or nil
end

-- regular_file reports why path is not a regular file physically below root:
-- the file itself is no link and no directory on its way leaves root.
function M.regular_file(root: string, path: string, executor_ref: string): string?
    if not absolute(root) or not absolute(path) then return "invalid absolute path" end
    local output = run([[
set -eu
[ -f "$2" ] && [ ! -L "$2" ]
root=$(CDPATH= cd -P -- "$1" && pwd -P)
held=$(CDPATH= cd -P -- "${2%/*}" && pwd -P)
case "$held/" in "$root"/*) ;; *) exit 1 ;; esac]], {root, path}, executor_ref)
    return output == nil and "the file is not a regular file below its declared directory" or nil
end

function M.contains(root: string, path: string): boolean
    return root == "/" or path == root or path:sub(1, #root + 1) == root .. "/"
end

function M.admit(path: string, roots: {string}, executor_ref: string): (string?, string?)
    local physical, err = M.resolve(path, executor_ref)
    if not physical then return nil, err end
    for _, root in ipairs(roots) do
        local admitted, root_error = M.resolve(root, executor_ref)
        if not admitted then return nil, root_error end
        if M.contains(admitted, physical) then return physical, nil end
    end
    return nil, "directory is outside write-granted roots: " .. physical
end
return M

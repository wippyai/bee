local bounds = require("bounds")
local json = require("json")
local toml = require("toml")
local canonical = require("canonical")
local paths = require("paths")
local exec = require("exec")
local quote = require("quote")
local hash = require("hash")
local utf8_text = require("utf8_text")
local M = {}
type Object = {[string]: unknown}
local ASK = "set the profile's folder trust to ask"
-- The most project configuration a person can be shown for one approval,
-- measured as the request records it.
M.MAX_PROJECT_CONFIG_BYTES = 6144
type ConfigFile = {root: string?, path: string, sha256: string, content: string}
type Approved = {root: string?, path: string, sha256: string}
type ConfigChange = {root: string?, path: string, change: "added" | "changed" | "removed"}
type ProjectConfig = {files: {ConfigFile}, changes: {ConfigChange}}
local function output_of(executor_ref: string, argv: {string}, limit: integer): (string?, string?)
    local executor, executor_error = exec.get(executor_ref)
    if not executor then return nil, tostring(executor_error) end
    local proc, command_error = executor:exec(quote.line(argv))
    if not proc then executor:release(); return nil, tostring(command_error) end
    local output = proc:stdout_stream()
    local started, start_error = proc:start()
    if not started then executor:release(); return nil, tostring(start_error) end
    local chunks: {string} = {}
    local size = 0
    local failed: string? = nil
    while size <= limit do
        local chunk, read_error = output:read(limit + 1)
        if read_error and tostring(read_error) ~= "EOF" then failed = tostring(read_error); break end
        if type(chunk) ~= "string" or chunk == "" then break end
        chunks[#chunks + 1] = chunk
        size = size + #chunk
    end
    output:close()
    local code, wait_error = proc:wait()
    executor:release()
    if failed or code ~= 0 or wait_error then return nil, failed or tostring(wait_error or code) end
    return table.concat(chunks), nil
end
-- Prints nothing for an absent file, else one letter: L a symbolic link on the
-- path, N not a regular file, U unreadable, F followed by the content.
local PROBE = [[root=$1 name=$2 limit=$3
IFS=/; set -f
p=$root link=
for part in $name; do
  if [ -d "$p" ] && [ ! -x "$p" ]; then printf U; exit 0; fi
  p=$p/$part
  if [ -z "$link" ] && [ -L "$p" ]; then link=${p#"$root/"}; fi
done
[ -e "$p" ] || [ -L "$p" ] || exit 0
if [ -n "$link" ]; then printf 'L%s' "$link"; exit 0; fi
[ -f "$p" ] || { printf N; exit 0; }
[ -r "$p" ] || { printf U; exit 0; }
printf F; exec head -c "$limit" -- "$p"]]
local function label(item: {root: string?, path: string}): string
    local root = item.root
    return root and (root .. "/" .. item.path) or item.path
end
local function unshowable(name: string, reason: string): string
    return "Folder trust cannot cover " .. name .. ": " .. reason .. ". Replace it with a regular readable text file, or " .. ASK
end
local function too_large(): string
    return "The folder's agent configuration is more than Needs you can show for approval (" .. tostring(M.MAX_PROJECT_CONFIG_BYTES)
        .. " bytes). Make it smaller, or " .. ASK
end
local function read_config(executor_ref: string, root: string, path: string, named: string): (string?, string?)
    local limit = M.MAX_PROJECT_CONFIG_BYTES + 1
    local output, err = output_of(executor_ref, {"sh", "-c", PROBE, "bee-trust-config", root, path, tostring(limit)}, limit + 4096)
    if not output then return nil, "Cannot inspect " .. named .. " for folder trust: " .. tostring(err) .. ". Try again, or " .. ASK end
    if output == "" then return nil, nil end
    local kind, rest = output:sub(1, 1), output:sub(2)
    if kind == "F" then
        if #rest > M.MAX_PROJECT_CONFIG_BYTES then return nil, too_large() end
        if rest:find("\0", 1, true) or utf8_text.valid(rest) ~= rest then return nil, unshowable(named, "it is not UTF-8 text") end
        return rest, nil
    end
    if kind == "L" then return nil, unshowable(named, (rest == path and "it" or rest) .. " is a symbolic link") end
    if kind == "N" then return nil, unshowable(named, "it is not a regular file") end
    return nil, unshowable(named, "it cannot be read")
end
-- How the present files differ from the approved set.
local function changes(approved: {Approved}, files: {ConfigFile}): {ConfigChange}
    local before: {[string]: string} = {}
    for _, item in ipairs(approved) do before[label(item)] = item.sha256 end
    local result: {ConfigChange} = {}
    local present: {[string]: boolean} = {}
    for _, file in ipairs(files) do
        local name = label(file)
        present[name] = true
        if before[name] ~= file.sha256 then
            result[#result + 1] = {root = file.root, path = file.path, change = before[name] and "changed" or "added"}
        end
    end
    for _, item in ipairs(approved) do
        if not present[label(item)] then result[#result + 1] = {root = item.root, path = item.path, change = "removed"} end
    end
    return result
end
-- The project configuration trust in folder and the further writable roots
-- activates, and its differences from the approved set; none means equal.
function M.project_config(executor_ref: string, folder: string, names: {string}?, extra_roots: {string}?, approved: {Approved}): (ProjectConfig?, string?)
    local files: {ConfigFile} = {}
    local size = 0
    local function inspect(root: string, further: string?): string?
        for _, path in ipairs(names or {}) do
            local named = label({root = further, path = path})
            local content, err = read_config(executor_ref, root, path, named)
            if err then return err end
            if content then
                local encoded = canonical.encode(content)
                local digest = hash.sha256(content)
                if not encoded or not digest then return "Cannot measure " .. named .. " for folder trust. Try again, or " .. ASK end
                size = size + #encoded
                if size > M.MAX_PROJECT_CONFIG_BYTES then return too_large() end
                files[#files + 1] = {root = further, path = path, sha256 = digest, content = content}
            end
        end
        return nil
    end
    local err = inspect(folder, nil)
    for _, root in ipairs(extra_roots or {}) do err = err or inspect(root, root) end
    if err then return nil, err end
    return {files = files, changes = changes(approved, files)}, nil
end
-- Why a start is refused for one difference from the approved set.
function M.refusal(change: ConfigChange): string
    if change.root then
        return "A further writable folder holds agent configuration that cannot be approved: " .. label(change)
            .. ". Remove that file, or " .. ASK
    end
    return "the folder's agent configuration changed since you approved it: " .. change.path
        .. ". Start it from Agents to review it again, or " .. ASK
end
function M.admit(workdir: string, roots: {string}, executor_ref: string, repository_root: boolean): (string?, string?)
    local physical, err = paths.admit(workdir, roots, executor_ref)
    if not physical then return nil, err end
    if repository_root then
        local command = 'p="$1"; while :; do if [ -e "$p/.git" ]; then printf "%s" "$p"; exit 0; fi; [ "$p" = / ] && exit 0; p=${p%/*}; [ -n "$p" ] || p=/; done'
        local root = output_of(executor_ref, {"sh", "-c", command, "bee-trust-root", physical}, 8192)
        if not root then return nil, "Cannot establish folder trust scope. Try again, or " .. ASK end
        if root ~= "" and root ~= physical then
            return nil, "CLI folder trust would widen to repository root outside approved workdir: " .. root
                .. ". Start the agent in that folder, or " .. ASK
        end
    end
    return physical, nil
end
-- json-path-list keeps canonical paths; keyed formats set one key per project.
local PATH_LIST = "json-path-list"
-- Trusts workdir alone, or nothing without it.
function M.render(mapping: Object, workdir: string?, source: string?): (string?, string?)
    local parsed: unknown = json.decode("{}")
    if source and source ~= "" then
        if mapping.format == "json" or mapping.format == PATH_LIST then parsed = json.decode(source)
        elseif mapping.format == "toml" then parsed = toml.decode(source)
        else return nil, "Unsupported trust configuration format" end
    end
    local document = bounds.object(parsed)
    if not document then return nil, "Isolated trust configuration is invalid" end
    local key = bounds.id(mapping.key)
    if not key then return nil, "Invalid trust key" end
    if mapping.format == PATH_LIST then
        document[key] = workdir and {workdir} or nil
        return canonical.encode(document)
    end
    local projects = document.projects == nil and bounds.object(json.decode("{}")) or bounds.object(document.projects)
    if not projects then return nil, "Isolated trust projects must be an object" end
    for _, raw in pairs(projects) do
        local project = bounds.object(raw)
        if not project then return nil, "Isolated trust project must be an object" end
        project[key] = nil
    end
    if workdir then
        local project = projects[workdir] == nil and {} or bounds.object(projects[workdir])
        if not project then return nil, "Isolated trust project must be an object" end
        project[key] = mapping.value
        projects[workdir] = project
    end
    document.projects = projects
    if mapping.format == "json" then return canonical.encode(document) end
    return toml.encode(document)
end
-- Sets the CLI allow list to exactly tools in the driver's form.
function M.allow_tools(declaration: {file: string, path: {string}, entry: string}, tools: {string}, source: string?): (string?, string?)
    local document = bounds.object((json.decode(source and source ~= "" and source or "{}")))
    if not document then return nil, "Isolated tool permission configuration is invalid" end
    local holder: Object = document
    for index = 1, #declaration.path - 1 do
        local key = declaration.path[index]
        local child = holder[key] == nil and {} or bounds.object(holder[key])
        if not child then return nil, "Isolated tool permission " .. key .. " must be an object" end
        holder[key], holder = child, child
    end
    local names: {string} = {}
    for _, tool in ipairs(tools) do names[#names + 1] = tool end
    table.sort(names)
    local entries: {string} = {}
    for _, name in ipairs(names) do entries[#entries + 1] = declaration.entry:gsub("{tool}", function(): string return name end) end
    holder[declaration.path[#declaration.path]] = entries
    return canonical.encode(document)
end
return M

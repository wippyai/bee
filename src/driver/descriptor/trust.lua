local bounds = require("bounds")
local json = require("json")
local toml = require("toml")
local canonical = require("canonical")
local paths = require("paths")
local exec = require("exec")
local quote = require("quote")
local M = {}
type Object = {[string]: unknown}
local PROJECT_CONFIG = "Folder trust would activate project configuration outside the host ceiling: "
-- project_file answers the first configuration path root holds, or "".
local function project_file(executor_ref: string, root: string, project_config: {string}): (string?, string?)
    local executor, executor_error = exec.get(executor_ref)
    if not executor then return nil, tostring(executor_error) end
    local argv = {"sh", "-c", 'root="$1"; shift; for path do if [ -e "$root/$path" ]; then printf "%s" "$path"; exit 0; fi; done', "bee-trust-config", root}
    for _, path in ipairs(project_config) do argv[#argv + 1] = path end
    local proc, command_error = executor:exec(quote.line(argv))
    if not proc then executor:release(); return nil, tostring(command_error) end
    local output = proc:stdout_stream()
    local started, start_error = proc:start()
    if not started then executor:release(); return nil, tostring(start_error) end
    local found, read_error = output:read(8194)
    output:close()
    local code, wait_error = proc:wait()
    executor:release()
    if read_error and tostring(read_error) ~= "EOF" then return nil, "Cannot inspect project configuration trust" end
    if found == nil then found = "" end
    if code ~= 0 or wait_error or type(found) ~= "string" then return nil, "Cannot inspect project configuration trust" end
    return found, nil
end
-- extra_roots are the further writable roots the launch hands to the driver.
function M.admit(workdir: string, roots: {string}, executor_ref: string, repository_root: boolean, project_config: {string}?, extra_roots: {string}?): (string?, string?)
    local physical, err = paths.admit(workdir, roots, executor_ref)
    if not physical then return nil, err end
    if repository_root then
        local executor, executor_error = exec.get(executor_ref)
        if not executor then return nil, tostring(executor_error) end
        local command = 'p="$1"; while :; do if [ -e "$p/.git" ]; then printf "%s" "$p"; exit 0; fi; [ "$p" = / ] && exit 0; p=${p%/*}; [ -n "$p" ] || p=/; done'
        local proc, command_error = executor:exec(quote.line({"sh", "-c", command, "bee-trust-root", physical}))
        if not proc then executor:release(); return nil, tostring(command_error) end
        local output = proc:stdout_stream()
        local started, start_error = proc:start()
        if not started then executor:release(); return nil, tostring(start_error) end
        local root = output:read(8194)
        output:close()
        local code, wait_error = proc:wait()
        executor:release()
        if code ~= 0 or wait_error or type(root) ~= "string" then return nil, "Cannot establish folder trust scope" end
        if root ~= "" and root ~= physical then return nil, "CLI folder trust would widen to repository root outside approved workdir: " .. root end
    end
    if project_config and #project_config > 0 then
        local found, inspect_error = project_file(executor_ref, physical, project_config)
        if not found then return nil, inspect_error end
        if found ~= "" then return nil, PROJECT_CONFIG .. found end
        for _, root in ipairs(extra_roots or {}) do
            found, inspect_error = project_file(executor_ref, root, project_config)
            if not found then return nil, inspect_error end
            if found ~= "" then return nil, PROJECT_CONFIG .. root .. "/" .. found end
        end
    end
    return physical, nil
end
-- A json-path-list mapping keeps trusted folders as a list of canonical paths
-- under its key; the keyed formats set a key on one project per folder.
local PATH_LIST = "json-path-list"
-- render is source trusting workdir and no other folder, or none without it.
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
-- allow_tools is source with the CLI's allow list naming exactly tools, each in
-- the form the driver declares for a tool of the Bee server.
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

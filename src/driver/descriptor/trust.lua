local bounds = require("bounds")
local json = require("json")
local toml = require("toml")
local canonical = require("canonical")
local paths = require("paths")
local exec = require("exec")
local quote = require("quote")
local M = {}
type Object = {[string]: unknown}
function M.admit(workdir: string, roots: {string}, executor_ref: string, repository_root: boolean, project_config: {string}?): (string?, string?)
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
        local executor, executor_error = exec.get(executor_ref)
        if not executor then return nil, tostring(executor_error) end
        local argv = {"sh", "-c", 'root="$1"; shift; for path do if [ -e "$root/$path" ]; then printf "%s" "$path"; exit 0; fi; done', "bee-trust-config", physical}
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
        if found ~= "" then return nil, "Folder trust would activate project configuration outside the host ceiling: " .. found end
    end
    return physical, nil
end
-- A json-path-list mapping keeps trusted folders as a list of canonical paths
-- under its key; the keyed formats set a key on one project per folder.
local PATH_LIST = "json-path-list"
local MAX_PATHS = 4096
local function decode(mapping: Object, source: string?): (Object?, string?)
    local parsed: unknown = json.decode("{}")
    if source and source ~= "" then
        if mapping.format == "json" or mapping.format == PATH_LIST then parsed = json.decode(source)
        elseif mapping.format == "toml" then parsed = toml.decode(source)
        else return nil, "Unsupported trust configuration format" end
    end
    local document = bounds.object(parsed)
    if not document then return nil, "Isolated trust configuration is invalid" end
    return document, nil
end
local function encode(mapping: Object, document: Object): (string?, string?)
    if mapping.format == "toml" then return toml.encode(document) end
    return canonical.encode(document)
end
local function render_list(mapping: Object, source: string?, workdir: string, keep: boolean): (string?, string?)
    local document, invalid = decode(mapping, source)
    if not document then return nil, invalid end
    local key = bounds.id(mapping.key)
    if not key then return nil, "Invalid trust key" end
    local rows: {unknown} = {}
    if document[key] ~= nil then
        local listed = bounds.array(document[key], MAX_PATHS)
        if not listed then return nil, "Isolated trusted folders must be a list" end
        rows = listed
    end
    local paths: {string} = {}
    local present = false
    for _, raw in ipairs(rows) do
        if type(raw) ~= "string" then return nil, "Isolated trusted folder must be a path" end
        if raw ~= workdir then paths[#paths + 1] = raw
        else
            present = true
            if keep then paths[#paths + 1] = raw end
        end
    end
    if keep and not present then paths[#paths + 1] = workdir end
    document[key] = #paths > 0 and paths or nil
    return encode(mapping, document)
end
-- render trusts workdir in source. Without a workdir the keyed formats drop
-- every trust key and a path list stays as it is.
function M.render(mapping: Object, workdir: string?, source: string?): (string?, string?)
    if mapping.format == PATH_LIST then
        if workdir then return render_list(mapping, source, workdir, true) end
        return source or "{}", nil
    end
    local document, invalid = decode(mapping, source)
    if not document then return nil, invalid end
    local projects = document.projects == nil and bounds.object(json.decode("{}")) or bounds.object(document.projects)
    if not projects then return nil, "Isolated trust projects must be an object" end
    local key = bounds.id(mapping.key)
    if not key then return nil, "Invalid trust key" end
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
    return encode(mapping, document)
end
-- remove ends the trust of workdir: a path list loses exactly that entry, the
-- keyed formats every trust key.
function M.remove(mapping: Object, workdir: string?, source: string): (string?, string?)
    if mapping.format ~= PATH_LIST then return M.render(mapping, nil, source) end
    if not workdir then return nil, "Recorded folder trust names no folder" end
    return render_list(mapping, source, workdir, false)
end
-- overlay sets the delivered settings on the retained ones. A delivered
-- configuration carries no trusted folder list.
function M.overlay(mapping: Object, delivered: string, retained: string?): (string?, string?)
    local document, invalid = decode(mapping, retained)
    if not document then return nil, invalid end
    local settings, settings_invalid = decode(mapping, delivered)
    if not settings then return nil, settings_invalid end
    for key, value in pairs(settings) do
        if mapping.format ~= PATH_LIST or key ~= mapping.key then document[key] = value end
    end
    return encode(mapping, document)
end
return M

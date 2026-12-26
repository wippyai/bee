-- MIT. A driver's prepare reply: the declarative launch it describes, decoded
-- once with exact shapes and bounded sizes before the host fixes its spec.
local login_evidence_types = require("login_evidence_types")
local bounds = require("bounds")
local types = require("types")
local driver_types = require("driver_types")
local login_evidence = require("login_evidence")
local M = {}
M.MAX_ARGV = 128
M.MAX_ARGUMENT_BYTES = 16384
M.MAX_ARGV_ITEM_BYTES = 65536
M.MAX_STDIN_BYTES = 65536
M.MAX_REQUIRED_FILES = 8
M.MAX_REQUIRED_PATH_BYTES = 512
-- How a launch declares its session ends once the turn is settled.
M.SESSION_ENDS = {"stdin_close"}
local ENVIRONMENT_NAME = "^[A-Z_][A-Z0-9_]*$"
local function safe_relative(value: string): boolean
    local path = bounds.subpath(value, nil, {nonempty = true, no_control = true})
    return path ~= nil
end
local function decode_files(value: unknown, field: string, nonempty: boolean): ({driver_types.RequiredFile}?, string?)
    local raw, array_error = bounds.array(value, M.MAX_REQUIRED_FILES)
    if not raw then
        if type(value) ~= "table" then return nil, field .. " must be a list" end
        return nil, field .. " must be a dense list: " .. tostring(array_error)
    end
    if #raw > M.MAX_REQUIRED_FILES or (nonempty and #raw == 0) then
        if nonempty then return nil, field .. " must contain 1 to " .. tostring(M.MAX_REQUIRED_FILES) .. " paths" end
        return nil, field .. " exceeds " .. tostring(M.MAX_REQUIRED_FILES) .. " entries"
    end
    local files: {driver_types.RequiredFile} = {}
    local seen: {[string]: boolean} = {}
    for index, item in ipairs(raw) do
        local entry = bounds.object(item)
        if not entry then return nil, field .. "[" .. tostring(index) .. "] must be an object" end
        local entry_field = bounds.fields(entry, {"variable", "path", "default_directory"})
        if entry_field then return nil, field .. "[" .. tostring(index) .. "]: " .. entry_field end
        local variable = bounds.id(entry.variable)
        if not variable or not variable:match(ENVIRONMENT_NAME) then
            return nil, field .. "[" .. tostring(index) .. "].variable must be an environment name"
        end
        local path = bounds.text(entry.path, M.MAX_REQUIRED_PATH_BYTES)
        if not path or not safe_relative(path) then
            return nil, field .. "[" .. tostring(index) .. "].path must be a safe relative path"
        end
        local directory: string? = nil
        if entry.default_directory ~= nil then
            directory = bounds.text(entry.default_directory, M.MAX_REQUIRED_PATH_BYTES)
            if not directory or not safe_relative(directory) then
                return nil, field .. "[" .. tostring(index) .. "].default_directory must be a safe relative path"
            end
        end
        local identity = variable .. "/" .. path
        if seen[identity] then return nil, field .. " repeats " .. identity end
        seen[identity] = true
        files[index] = {variable = variable, path = path, default_directory = directory}
    end
    return files, nil
end
local function decode_provider_home(value: unknown): (driver_types.ProviderHome?, string?)
    local object = bounds.object(value)
    if not object then return nil, "launch.provider_home must be an object" end
    local unknown = bounds.fields(object, {"provider", "private", "variable", "directory", "extra_variables", "files"})
    if unknown then return nil, "launch.provider_home: " .. unknown end
    local provider = bounds.id(object.provider)
    if not provider then return nil, "launch.provider_home.provider is not an identifier" end
    local private: boolean
    if object.private == true then private = true
    elseif object.private == false then private = false
    else return nil, "launch.provider_home.private must be a boolean" end
    local variable: string? = nil
    if object.variable ~= nil then
        variable = bounds.id(object.variable)
        if not variable or not variable:match(ENVIRONMENT_NAME) then return nil, "launch.provider_home.variable must be an environment name" end
    end
    local directory: string? = nil
    if object.directory ~= nil then
        directory = bounds.text(object.directory, M.MAX_REQUIRED_PATH_BYTES)
        if not directory or not safe_relative(directory) then return nil, "launch.provider_home.directory must be a safe relative path" end
    end
    if (variable == nil) ~= (directory == nil) then return nil, "launch.provider_home.variable and directory must be supplied together" end
    local extra_variables: {driver_types.ProviderHomeEnvironment} = {}
    if object.extra_variables ~= nil then
        local raw_variables, variables_error = bounds.array(object.extra_variables, 4)
        if not raw_variables then return nil, "launch.provider_home.extra_variables must be a dense list: " .. tostring(variables_error) end
        local seen_variables: {[string]: boolean} = {}
        if variable then seen_variables[variable] = true end
        for index, raw in ipairs(raw_variables) do
            local item = bounds.object(raw)
            if not item then return nil, "launch.provider_home.extra_variables[" .. tostring(index) .. "] must be an object" end
            local item_unknown = bounds.fields(item, {"variable", "directory"})
            if item_unknown then return nil, "launch.provider_home.extra_variables[" .. tostring(index) .. "]: " .. item_unknown end
            local item_variable = bounds.id(item.variable)
            if not item_variable or not item_variable:match(ENVIRONMENT_NAME) or seen_variables[item_variable] then
                return nil, "launch.provider_home.extra_variables contains an invalid or duplicate variable"
            end
            local item_directory = bounds.text(item.directory, M.MAX_REQUIRED_PATH_BYTES)
            if not item_directory or not safe_relative(item_directory) then
                return nil, "launch.provider_home.extra_variables[" .. tostring(index) .. "].directory must be a safe relative path"
            end
            seen_variables[item_variable] = true
            extra_variables[index] = {variable = item_variable, directory = item_directory}
        end
    end
    local raw_files, files_error = bounds.array(object.files, M.MAX_REQUIRED_FILES)
    if not raw_files then return nil, "launch.provider_home.files must be a dense list: " .. tostring(files_error) end
    local files: {driver_types.ProviderHomeFile} = {}
    local seen: {[string]: boolean} = {}
    for index, raw in ipairs(raw_files) do
        local file = bounds.object(raw)
        if not file then return nil, "launch.provider_home.files[" .. tostring(index) .. "] must be an object" end
        local file_unknown = bounds.fields(file, {"source_path", "path", "kind", "optional", "write_back", "container_content", "container_omit"})
        if file_unknown then return nil, "launch.provider_home.files[" .. tostring(index) .. "]: " .. file_unknown end
        local path = bounds.text(file.path, M.MAX_REQUIRED_PATH_BYTES)
        if not path or not safe_relative(path) then return nil, "launch.provider_home.files[" .. tostring(index) .. "].path must be a safe relative path" end
        if seen[path] then return nil, "launch.provider_home.files contains a duplicate destination" end
        seen[path] = true
        local source_path: string? = nil
        if file.source_path ~= nil then
            source_path = bounds.text(file.source_path, M.MAX_REQUIRED_PATH_BYTES)
            if not source_path or not safe_relative(source_path) then return nil, "launch.provider_home.files[" .. tostring(index) .. "].source_path must be a safe relative path" end
        end
        local kind = bounds.member(file.kind, {"login", "config", "state"})
        if not kind then return nil, "launch.provider_home.files[" .. tostring(index) .. "].kind is unsupported" end
        local optional = true
        if file.optional ~= nil then
            if type(file.optional) ~= "boolean" then return nil, "launch.provider_home.files[" .. tostring(index) .. "].optional must be a boolean" end
            optional = file.optional
        end
        local container_omit: {string}? = nil
        if file.container_omit ~= nil then
            container_omit = bounds.ids(file.container_omit, true)
            if kind ~= "config" or not container_omit or #container_omit > 16 then return nil, "container_omit requires bounded config keys" end
        end
        local container_content: string? = nil
        if file.container_content ~= nil then
            container_content = bounds.text(file.container_content, 8192)
            if kind ~= "config" or not container_content then return nil, "container_content requires bounded config text" end
        end
        local write_back = false
        if file.write_back ~= nil then
            if type(file.write_back) ~= "boolean" then return nil, "launch.provider_home.files[" .. tostring(index) .. "].write_back is only valid for login files" end
            write_back = file.write_back
        end
        if kind == "login" then
            if not source_path then return nil, "ambient provider files need a source path" end
            files[index] = {source_path = source_path, path = path, kind = "login", optional = optional, write_back = write_back}
        elseif kind == "config" then
            if not source_path then return nil, "ambient provider files need a source path" end
            if write_back then return nil, "launch.provider_home.files[" .. tostring(index) .. "].write_back is only valid for login files" end
            files[index] = {source_path = source_path, path = path, kind = "config", optional = optional, write_back = false, container_content = container_content, container_omit = container_omit}
        else
            if source_path ~= nil then return nil, "generated provider state cannot name a source file" end
            if write_back then return nil, "launch.provider_home.files[" .. tostring(index) .. "].write_back is only valid for login files" end
            files[index] = {source_path = nil, path = path, kind = "state", optional = optional, write_back = false}
        end
    end
    if variable and directory then
        return {provider = provider, private = private, variable = variable, directory = directory,
            extra_variables = extra_variables, files = files}, nil
    end
    return {provider = provider, private = private, variable = nil, directory = nil,
        extra_variables = extra_variables, files = files}, nil
end
function M.launch(value: unknown): (driver_types.Launch?, string?)
    local object = bounds.object(value)
    if not object then return nil, "launch must be an object" end
    local unknown_field = bounds.fields(object, {"executable", "argv", "stdin", "stdin_eof", "session_end", "environment", "working_directory_ref", "home_ref", "required_files", "login", "provider_home", "readiness"})
    if unknown_field then return nil, "launch: " .. unknown_field end
    local executable = bounds.text(object.executable, M.MAX_ARGUMENT_BYTES)
    if not executable or executable == "" or executable:find("\0", 1, true) then return nil, "launch.executable must be nonempty text" end
    local raw_argv, argv_error = bounds.array(object.argv, M.MAX_ARGV)
    if not raw_argv then
        if type(object.argv) ~= "table" then return nil, "launch.argv must be a list" end
        return nil, "launch.argv must be a dense list: " .. tostring(argv_error)
    end
    local argv: {string} = {}
    if #raw_argv > M.MAX_ARGV then return nil, "launch.argv exceeds " .. tostring(M.MAX_ARGV) .. " items" end
    for index, item in ipairs(raw_argv) do
        local argument = bounds.text(item, M.MAX_ARGV_ITEM_BYTES)
        if not argument or argument:find("\0", 1, true) then return nil, "launch.argv[" .. tostring(index) .. "] must be bounded text" end
        argv[index] = argument
    end
    local stdin: string? = nil
    if object.stdin ~= nil then
        stdin = bounds.text(object.stdin, M.MAX_STDIN_BYTES)
        if not stdin then return nil, "launch.stdin must be bounded text" end
    end
    local names, names_error = bounds.ids(object.environment == nil and {} or object.environment, true)
    if not names then return nil, "launch.environment: " .. tostring(names_error) end
    for _, name in ipairs(names) do
        if not name:match(ENVIRONMENT_NAME) then return nil, "launch.environment names " .. name .. ", not a variable name" end
    end
    local working: string? = nil
    if object.working_directory_ref ~= nil then
        working = bounds.id(object.working_directory_ref)
        if not working then return nil, "launch.working_directory_ref is not an identifier" end
    end
    local home: string? = nil
    if object.home_ref ~= nil then
        home = bounds.id(object.home_ref)
        if not home then return nil, "launch.home_ref is not an identifier" end
    end
    -- A required file is a host file the launch needs before it starts. Bee
    -- checks existence only; it never reads contents and never copies one.
    local required: {driver_types.RequiredFile} = {}
    if object.required_files ~= nil then
        local files, files_error = decode_files(object.required_files, "launch.required_files", false)
        if not files then return nil, files_error end
        required = files
    end
    local login: driver_types.LoginEvidence? = nil
    if object.login ~= nil then
        local declared = bounds.object(object.login)
        if not declared then return nil, "launch.login must be an object" end
        local login_field = bounds.fields(declared, {"provider", "command", "files", "any_of"})
        if login_field then return nil, "launch.login: " .. login_field end
        local provider = bounds.id(declared.provider)
        if not provider then return nil, "launch.login.provider must be an identifier" end
        local command = bounds.line(declared.command, 128)
        if not command or command == "" then return nil, "launch.login.command must be a bounded single line" end
        local files, files_error = decode_files(declared.files, "launch.login.files", declared.any_of == nil)
        if not files then return nil, files_error end
        local alternatives: {login_evidence_types.Evidence}? = nil
        if declared.any_of ~= nil then
            local evidence, evidence_error = login_evidence.decode({command = command, any_of = declared.any_of})
            if not evidence then return nil, evidence_error end
            alternatives = evidence.any_of
        end
        login = {provider = provider, command = command, files = files, any_of = alternatives}
    end
    local provider_home: driver_types.ProviderHome? = nil
    if object.provider_home ~= nil then
        local decoded, provider_home_error = decode_provider_home(object.provider_home)
        if not decoded then return nil, provider_home_error end
        provider_home = decoded
    end
    local readiness = bounds.text(object.readiness, 256)
    if not readiness or readiness == "" then return nil, "launch.readiness must be nonempty text" end
    local stdin_eof: boolean? = nil
    if object.stdin_eof ~= nil then
        if type(object.stdin_eof) ~= "boolean" then return nil, "launch.stdin_eof must be a boolean" end
        if object.stdin_eof == true and not stdin then return nil, "launch.stdin_eof needs launch.stdin" end
        stdin_eof = object.stdin_eof
    end
    local session_end: string? = nil
    if object.session_end ~= nil then
        session_end = bounds.member(object.session_end, M.SESSION_ENDS)
        if not session_end then return nil, "launch.session_end must be stdin_close" end
        if stdin_eof == true then return nil, "launch.session_end names a closed stdin" end
    end
    local launch: driver_types.Launch = {executable = executable, argv = argv, stdin = stdin, stdin_eof = stdin_eof, session_end = session_end, environment = names, working_directory_ref = working, home_ref = home, readiness = readiness}
    if #required > 0 then launch.required_files = required end
    launch.login = login
    launch.provider_home = provider_home
    return launch, nil
end
-- unsupplied is what the launch declares and the host did not supply: its
-- folders among the granted resources and its environment names.
function M.unsupplied(launch: driver_types.Launch, resources: {types.ResourceGrant}, environment: {[string]: string}, refs: {[string]: string}): string?
    local by_name: {[string]: types.ResourceGrant} = {}
    for _, grant in ipairs(resources) do
        if by_name[grant.name] then return "resources name " .. grant.name .. " twice" end
        by_name[grant.name] = grant
    end
    if launch.working_directory_ref and not by_name[launch.working_directory_ref] then return "launch.working_directory_ref names no resource" end
    if launch.home_ref then
        local grant = by_name[launch.home_ref]
        if not grant or grant.purpose ~= "session" or grant.access ~= "write" then return "launch.home_ref must name a writable session resource" end
    end
    for name in pairs(environment) do if not name:match(ENVIRONMENT_NAME) then return "environment names " .. name .. ", not a variable name" end end
    for name in pairs(refs) do if environment[name] ~= nil then return "environment and environment_refs both set " .. name end end
    for _, name in ipairs(launch.environment) do
        if environment[name] == nil and refs[name] == nil then return "launch.environment requires " .. name .. " and nothing supplies it" end
    end
    return nil
end
return M

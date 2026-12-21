-- MIT. Launch request decoding: exact shapes, bounded sizes, every reference
-- an identifier, every resource named once, the launch's directory
-- references resolved against the grants. The digest covers the canonical
-- request so a retry with different content is a conflict, not a replay.
local login_evidence_types = require("login_evidence_types")
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local types = require("types")
local placement_decode = require("placement_decode")
local driver_types = require("driver_types")
local preferences = require("preferences")
local login_evidence = require("login_evidence")
local hook_catalog = require("hook_catalog")
local M = {}
M.MAX_RESOURCES = 16
M.MAX_PROJECTIONS = 8
M.MAX_GATEWAY_TOOLS = 32
M.MAX_ENVIRONMENT = 64
M.MAX_ARGV = 128
M.MAX_ARGUMENT_BYTES = 16384
M.MAX_ARGV_ITEM_BYTES = 65536
M.MAX_STDIN_BYTES = 65536
M.MAX_REQUIRED_FILES = 8
M.MAX_REQUIRED_PATH_BYTES = 512
-- How a launch declares its session ends once the turn is settled.
M.SESSION_ENDS = {"stdin_close"}
M.MAX_STOP_GRACE_MS = 60000
M.DEFAULT_STOP_GRACE_MS = 5000
M.DEFAULT_RETAIN_MS = 30000
M.MAX_RETAIN_MS = 600000
M.DEFAULT_DRAIN_MS = 5000
M.MAX_DRAIN_MS = 600000
local ENVIRONMENT_NAME = "^[A-Z_][A-Z0-9_]*$"
local function safe_relative(value: string): boolean
    local path = bounds.subpath(value, nil, {nonempty = true, no_control = true})
    return path ~= nil
end
local digest_hex = bounds.digest_hex

function M.subpath(value: unknown): (string?, string?)
    return bounds.subpath(value)
end
local function decode_grant(value: unknown, index: integer): (types.ResourceGrant?, string?)
    local object = bounds.object(value)
    if not object then return nil, "resources[" .. tostring(index) .. "] must be an object" end
    local unknown_field = bounds.fields(object, {"name", "grant_ref", "root_ref", "subpath", "access", "purpose"})
    if unknown_field then return nil, "resources[" .. tostring(index) .. "]: " .. unknown_field end
    local name = bounds.id(object.name)
    if not name then return nil, "resources[" .. tostring(index) .. "].name is not an identifier" end
    local grant_ref = bounds.id(object.grant_ref)
    if not grant_ref then return nil, "resources[" .. tostring(index) .. "].grant_ref is not an identifier" end
    local root_ref = bounds.id(object.root_ref)
    if not root_ref then return nil, "resources[" .. tostring(index) .. "].root_ref is not an identifier" end
    local subpath, subpath_error = M.subpath(object.subpath == nil and "" or object.subpath)
    if not subpath then return nil, "resources[" .. tostring(index) .. "]: " .. tostring(subpath_error) end
    local access = bounds.member(object.access, types.ACCESS)
    if access ~= "read" and access ~= "write" then return nil, "resources[" .. tostring(index) .. "].access must be read or write" end
    local purpose = bounds.member(object.purpose, types.PURPOSES)
    if purpose ~= "project" and purpose ~= "output" and purpose ~= "cache" and purpose ~= "session" then return nil, "resources[" .. tostring(index) .. "].purpose is not one placement knows" end
    return {name = name, grant_ref = grant_ref, root_ref = root_ref, subpath = subpath, access = access, purpose = purpose}, nil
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
local function decode_environment(value: unknown, field: string, values: boolean): ({[string]: string}?, string?)
    local result: {[string]: string} = {}
    if value == nil then return result, nil end
    local object = bounds.object(value)
    if not object then return nil, field .. " must be an object" end
    local count = 0
    for name, item in pairs(object) do
        count = count + 1
        if count > M.MAX_ENVIRONMENT then return nil, field .. " exceeds " .. tostring(M.MAX_ENVIRONMENT) .. " variables" end
        if not name:match(ENVIRONMENT_NAME) then return nil, field .. " names " .. name .. ", not a variable name" end
        if values then
            local text = bounds.text(item, M.MAX_ARGUMENT_BYTES)
            if not text or text:find("\0", 1, true) then return nil, field .. "." .. name .. " must be bounded text" end
            result[name] = text
        else
            local ref = bounds.id(item)
            if not ref then return nil, field .. "." .. name .. " is not an identifier" end
            result[name] = ref
        end
    end
    return result, nil
end
local function decode_timeouts(value: unknown): (types.Timeouts?, string?)
    local result: types.Timeouts = {stop_grace_ms = M.DEFAULT_STOP_GRACE_MS, drain_ms = M.DEFAULT_DRAIN_MS, retain_ms = M.DEFAULT_RETAIN_MS}
    if value == nil then return result, nil end
    local object = bounds.object(value)
    if not object then return nil, "timeouts must be an object" end
    local unknown_field = bounds.fields(object, {"stop_grace_ms", "drain_ms", "retain_ms"})
    if unknown_field then return nil, "timeouts: " .. unknown_field end
    if object.drain_ms ~= nil then
        local drain = bounds.integer(object.drain_ms)
        if not drain or drain < 100 or drain > M.MAX_DRAIN_MS then return nil, "timeouts.drain_ms must be between 100 and " .. tostring(M.MAX_DRAIN_MS) end
        result.drain_ms = drain
    end
    if object.retain_ms ~= nil then
        local retain = bounds.integer(object.retain_ms)
        if not retain or retain < 100 or retain > M.MAX_RETAIN_MS then return nil, "timeouts.retain_ms must be between 100 and " .. tostring(M.MAX_RETAIN_MS) end
        result.retain_ms = retain
    end
    if object.stop_grace_ms ~= nil then
        local grace = bounds.integer(object.stop_grace_ms)
        if not grace or grace < 0 or grace > M.MAX_STOP_GRACE_MS then return nil, "timeouts.stop_grace_ms must be between 0 and " .. tostring(M.MAX_STOP_GRACE_MS) end
        result.stop_grace_ms = grace
    end
    return result, nil
end
function M.decode_options(value: unknown): (types.WorkdirOptions?, string?)
    if value == nil then return nil, nil end
    local object = bounds.object(value)
    if not object then return nil, "options must be an object" end
    local extra = bounds.fields(object, {"worktree"})
    if extra then return nil, "options: " .. extra end
    if object.worktree == nil then return {}, nil end
    if object.worktree ~= "dedicated" then return nil, "options.worktree must be dedicated" end
    return {worktree = "dedicated"}, nil
end
function M.decode(value: unknown): (types.LaunchRequest?, string?)
    local object = bounds.object(value)
    if not object then return nil, "launch request must be an object" end
    local unknown_field = bounds.fields(object, {"workspace_id", "idempotency_key", "owner_id", "owner_incarnation", "action_id", "attempt_id", "binding_ref", "policy_ref", "profile_id", "placement_binding_ref", "placement_binding_digest", "placement_profile_ref", "placement_profile_digest",
        "binding_digest", "profile_digest", "launch", "configuration_context", "configuration_digest", "preferences", "executable", "gateway", "resources", "environment", "environment_refs", "projections", "session_ref", "account_ref", "resume_ref", "required_cleanup", "required_exit_observation", "timeouts", "options"})
    if unknown_field then return nil, unknown_field end
    local key = bounds.id(object.idempotency_key)
    if not key then return nil, "idempotency_key is not an identifier" end
    local owner_id = bounds.id(object.owner_id)
    if not owner_id then return nil, "owner_id is not an identifier" end
    local incarnation = bounds.integer(object.owner_incarnation)
    if not incarnation or incarnation < 1 then return nil, "owner_incarnation must be a positive integer" end
    local action_id = bounds.id(object.action_id)
    if not action_id then return nil, "action_id is not an identifier" end
    local attempt_id = bounds.id(object.attempt_id)
    if not attempt_id then return nil, "attempt_id is not an identifier" end
    local binding_ref = bounds.id(object.binding_ref)
    if not binding_ref then return nil, "binding_ref is not an identifier" end
    local placement_profile_ref: string? = nil
    local placement_profile_digest: string? = nil
    if object.placement_profile_ref ~= nil then
        placement_profile_ref = bounds.id(object.placement_profile_ref)
        placement_profile_digest = digest_hex(object.placement_profile_digest)
        if not placement_profile_ref or not placement_profile_digest then return nil, "placement profile requires ref and digest" end
    elseif object.placement_profile_digest ~= nil then return nil, "placement_profile_digest needs placement_profile_ref" end
    local placement_binding_ref: string? = nil
    local placement_binding_digest: string? = nil
    if object.placement_binding_ref ~= nil then
        placement_binding_ref = bounds.id(object.placement_binding_ref)
        if not placement_binding_ref then return nil, "placement_binding_ref is not an identifier" end
        placement_binding_digest = digest_hex(object.placement_binding_digest)
        if not placement_binding_digest then return nil, "placement_binding_digest must be a sha256 hex digest" end
    elseif object.placement_binding_digest ~= nil then
        return nil, "placement_binding_digest needs placement_binding_ref"
    end
    local policy_ref = bounds.id(object.policy_ref)
    if not policy_ref then return nil, "policy_ref is not an identifier" end
    local profile_id = bounds.id(object.profile_id)
    if not profile_id then return nil, "profile_id is not an identifier" end
    local binding_digest = digest_hex(object.binding_digest)
    if not binding_digest then return nil, "binding_digest must be a sha256 hex digest" end
    local profile_digest = digest_hex(object.profile_digest)
    if not profile_digest then return nil, "profile_digest must be a sha256 hex digest" end
    local launch, launch_error = M.launch(object.launch)
    if not launch then return nil, launch_error end
    local raw_resources, resources_error = bounds.array(object.resources, M.MAX_RESOURCES)
    if not raw_resources then
        if type(object.resources) ~= "table" then return nil, "resources must be a list" end
        return nil, "resources must be a dense list: " .. tostring(resources_error)
    end
    if #raw_resources > M.MAX_RESOURCES then return nil, "resources exceeds " .. tostring(M.MAX_RESOURCES) .. " items" end
    local resources: {types.ResourceGrant} = {}
    local by_name: {[string]: types.ResourceGrant} = {}
    for index, item in ipairs(raw_resources) do
        local grant, grant_error = decode_grant(item, index)
        if not grant then return nil, grant_error end
        if by_name[grant.name] then return nil, "resources name " .. grant.name .. " twice" end
        by_name[grant.name] = grant
        resources[index] = grant
    end
    if launch.working_directory_ref then
        local grant = by_name[launch.working_directory_ref]
        if not grant then return nil, "launch.working_directory_ref names no resource" end
    end
    if launch.home_ref then
        local grant = by_name[launch.home_ref]
        if not grant then return nil, "launch.home_ref names no resource" end
        if grant.purpose ~= "session" or grant.access ~= "write" then return nil, "launch.home_ref must name a writable session resource" end
    end
    local environment, environment_error = decode_environment(object.environment, "environment", true)
    if not environment then return nil, environment_error end
    local refs, refs_error = decode_environment(object.environment_refs, "environment_refs", false)
    if not refs then return nil, refs_error end
    for name in pairs(refs) do
        if environment[name] ~= nil then return nil, "environment and environment_refs both set " .. name end
    end
    for _, name in ipairs(launch.environment) do
        if environment[name] == nil and refs[name] == nil then return nil, "launch.environment requires " .. name .. " and nothing supplies it" end
    end
    local configuration_context = object.configuration_context == nil and nil or bounds.member(object.configuration_context, {"window", "first_turn", "resume"})
    if object.configuration_context ~= nil and not configuration_context then return nil, "invalid configuration context" end
    local configuration_digest: string? = nil
    local selected: types.Preferences? = nil
    if object.preferences ~= nil then
        local decoded_preferences, preference_error = preferences.decode(object.preferences)
        if not decoded_preferences then return nil, preference_error end
        selected = decoded_preferences
    end
    if object.configuration_digest ~= nil then
        configuration_digest = digest_hex(object.configuration_digest)
        if not configuration_digest then return nil, "configuration_digest must be a sha256 hex digest" end
    end
    local gateway: types.Gateway? = nil
    if object.gateway ~= nil then
        local declared = bounds.object(object.gateway)
        if not declared then return nil, "gateway must be an object" end
        local unknown_gateway = bounds.fields(declared, {"endpoint", "tools", "destination", "hooks", "hook_destination"})
        if unknown_gateway then return nil, "gateway: " .. unknown_gateway end
        local endpoint = bounds.text(declared.endpoint, 2048)
        if not endpoint or endpoint == "" or endpoint:find("%c") then return nil, "gateway.endpoint must be bounded text" end
        local tools, tools_error = bounds.ids(declared.tools, true)
        if not tools then return nil, "gateway.tools: " .. tostring(tools_error) end
        if #tools > M.MAX_GATEWAY_TOOLS then return nil, "gateway.tools exceeds " .. tostring(M.MAX_GATEWAY_TOOLS) .. " tools" end
        local destination = bounds.id(declared.destination)
        if not destination or not destination:match("^[A-Z][A-Z0-9_]*$") then return nil, "gateway.destination must be an environment name" end
        local hook_events, hook_events_error = bounds.ids(declared.hooks == nil and {} or declared.hooks, true)
        if not hook_events then return nil, "gateway.hooks: " .. tostring(hook_events_error) end
        if #hook_events > #hook_catalog.EVENTS then return nil, "gateway.hooks exceeds " .. tostring(#hook_catalog.EVENTS) .. " items" end
        for _, event in ipairs(hook_events) do
            if not bounds.member(event, hook_catalog.EVENTS) then return nil, "gateway.hooks names unsupported event " .. event end
        end
        if #tools == 0 and #hook_events == 0 then return nil, "gateway needs tools or hooks" end
        local hook_destination: string? = nil
        if declared.hook_destination ~= nil then
            hook_destination = bounds.id(declared.hook_destination)
            if not hook_destination or not hook_destination:match("^[A-Z][A-Z0-9_]*$") then return nil, "gateway.hook_destination must be an environment name" end
        end
        if #hook_events > 0 and not hook_destination then return nil, "gateway.hooks needs gateway.hook_destination" end
        if #hook_events == 0 and hook_destination then return nil, "gateway.hook_destination needs admitted hook events" end
        gateway = {endpoint = endpoint, tools = tools, destination = destination, hooks = hook_events, hook_destination = hook_destination}
    end
    local executable: types.ExecutableMeasurement? = nil
    if object.executable ~= nil then
        local declared = bounds.object(object.executable)
        if not declared then return nil, "executable must be an object" end
        local unknown_measurement = bounds.fields(declared, {"revision", "kind", "digest", "identity"})
        if unknown_measurement then return nil, "executable: " .. unknown_measurement end
        local revision = bounds.id(declared.revision)
        if not revision then return nil, "executable.revision is not an identifier" end
        local kind = bounds.member(declared.kind, types.EXECUTABLE_KINDS)
        if not kind then return nil, "executable.kind must be elf, script or other" end
        local measured_digest = digest_hex(declared.digest)
        if not measured_digest then return nil, "executable.digest must be a sha256 hex digest" end
        local identity: types.ExecutableIdentity? = nil
        if declared.identity ~= nil then
            local decoded, identity_error = placement_decode.executable_identity(declared.identity)
            if not decoded then return nil, "executable." .. tostring(identity_error) end
            identity = decoded
        end
        executable = {revision = revision, kind = kind, digest = measured_digest, identity = identity}
    end
    local projections, projections_error = bounds.ids(object.projections == nil and {} or object.projections, true)
    if not projections then return nil, "projections: " .. tostring(projections_error) end
    if #projections > M.MAX_PROJECTIONS then return nil, "projections exceeds " .. tostring(M.MAX_PROJECTIONS) .. " items" end
    local session_ref: string? = nil
    if object.session_ref ~= nil then
        session_ref = bounds.id(object.session_ref)
        if not session_ref then return nil, "session_ref is not an identifier" end
    end
    local account_ref: string? = nil
    if object.account_ref ~= nil then
        account_ref = bounds.id(object.account_ref)
        if not account_ref or account_ref == "default" or #account_ref > 32 or not account_ref:match("^[a-z0-9][a-z0-9._-]*$") then
            return nil, "account_ref must be a bounded lowercase account name"
        end
    end
    local resume_ref: string? = nil
    if object.resume_ref ~= nil then
        resume_ref = bounds.id(object.resume_ref)
        if not resume_ref or #resume_ref > 128 or not resume_ref:match("^[A-Za-z0-9][A-Za-z0-9._:-]*$") then
            return nil, "resume_ref must be a bounded conversation identifier"
        end
    end
    local required = object.required_cleanup
    local required_cleanup: types.Capability? = nil
    if required == "direct_process" then required_cleanup = "direct_process"
    elseif required == "process_group" then required_cleanup = "process_group"
    elseif required == "contained_tree" then required_cleanup = "contained_tree" end
    if not required_cleanup then return nil, "required_cleanup must name a cleanup capability" end
    local observation = bounds.member(object.required_exit_observation == nil and "independent" or object.required_exit_observation, types.EXIT_OBSERVATIONS)
    if observation ~= "independent" and observation ~= "eof_gated" then return nil, "required_exit_observation must be independent or eof_gated" end
    local required_observation: types.ExitObservation = observation
    local timeouts, timeouts_error = decode_timeouts(object.timeouts)
    if not timeouts then return nil, timeouts_error end
    local options, options_error = M.decode_options(object.options)
    if options_error then return nil, options_error end
    local workspace_id = bounds.id(object.workspace_id)
    if object.workspace_id ~= nil and not workspace_id then return nil, "workspace_id is not an identifier" end
    local decoded: types.LaunchRequest = {workspace_id = workspace_id, idempotency_key = key, owner_id = owner_id, owner_incarnation = incarnation, action_id = action_id, attempt_id = attempt_id,
        preferences = selected,
        binding_ref = binding_ref, policy_ref = policy_ref, profile_id = profile_id, placement_profile_ref = placement_profile_ref, placement_profile_digest = placement_profile_digest, placement_binding_ref = placement_binding_ref, placement_binding_digest = placement_binding_digest, binding_digest = binding_digest, profile_digest = profile_digest, launch = launch, configuration_context = configuration_context, configuration_digest = configuration_digest, executable = executable, gateway = gateway,
        resources = resources, environment = environment, environment_refs = refs, projections = projections, session_ref = session_ref, account_ref = account_ref, resume_ref = resume_ref,
        required_cleanup = required_cleanup, required_exit_observation = required_observation, timeouts = timeouts, options = options}
    return decoded, nil
end
-- The canonical digest of a decoded request: two requests with one
-- idempotency key and different digests conflict.
function M.digest(request: types.LaunchRequest): (string?, string?)
    local encoded, encode_error = canonical.encode(request)
    if not encoded then return nil, encode_error end
    local sum, hash_error = hash.sha256(encoded)
    if hash_error or not sum then return nil, "digest the launch request" end
    return sum, nil
end
return M

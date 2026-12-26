-- MIT. The credentials a launch definition declares, defined for a workspace
-- from what the host selected for them.
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local definition = require("definition")
local sources = require("sources")
local formats = require("formats")
local canonical = require("canonical")
local SETUP = "bee.harness.launch:harness_setup"
local MACHINE_LOGIN = "bee.env:machine_login_source"
local function fail(message: string): {[string]: unknown} return {ok = false, error = message} end
type Credential = {provider: string, source: {kind: string, ref: string}, projection_kind: string, optional: boolean}
local function credential(value: unknown): Credential?
    local object = bounds.object(value)
    if not object or bounds.fields(object, {"provider", "source", "projection_kind", "optional"}) then return nil end
    local provider = bounds.id(object.provider)
    local source = bounds.object(object.source)
    if not provider or not source or bounds.fields(source, {"kind", "ref"}) then return nil end
    local kind = bounds.member(source.kind, {"env_variable", "fs_directory"})
    local ref = bounds.id(source.ref)
    if not kind or not ref then return nil end
    local projection = kind == "fs_directory" and "file" or "environment"
    if object.projection_kind ~= nil and object.projection_kind ~= projection then return nil end
    if object.optional ~= nil and type(object.optional) ~= "boolean" then return nil end
    return {provider = provider, source = {kind = kind, ref = ref}, projection_kind = projection, optional = object.optional == true}
end
local function same_credential(value: unknown, chosen: Credential): boolean
    local object = bounds.object(value)
    return object ~= nil and object.provider == chosen.provider and object.source_kind == chosen.source.kind
        and object.source_ref == chosen.source.ref and object.projection_kind == chosen.projection_kind
        and object.optional == chosen.optional
end
local function define_credential(workspace: string, name: string, chosen: Credential, revision: integer): (boolean, string?)
    local reply, call_error = funcs.call("bee.credentials.binding:define", {workspace_id = workspace, name = name,
        provider = chosen.provider, source = chosen.source, projection_kind = chosen.projection_kind, optional = chosen.optional, expected_revision = revision})
    local value = bounds.object(reply)
    if call_error or not value then return false, tostring(call_error or "define credential") end
    if value.ok == true and same_credential(value.value, chosen) then return true, nil end
    local error = bounds.object(value.error)
    if value.ok ~= false or not error or error.code ~= "CONFLICT" then return false, tostring(error and error.message or "define credential") end
    return false, nil
end
-- A definition freezes the credential format the host selected when it was
-- defined; a host that selects another format for the provider since then
-- needs the definition measured again before it projects anything.
local function current_format(definition: {[string]: unknown}, provider: string): (boolean?, string?)
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return nil, admitted_error or "host credential sources" end
    local selected, selected_error = sources.format(admitted, provider)
    if not selected then return nil, selected_error or "host credential format" end
    local frozen, frozen_error = formats.decode(definition.format)
    if not frozen then return nil, "existing credential format: " .. tostring(frozen_error) end
    local selected_json, frozen_json = canonical.encode(selected), canonical.encode(frozen)
    if not selected_json or not frozen_json then return nil, "credential format is not measurable" end
    return selected_json == frozen_json, nil
end
local function ensure_credential(workspace: string, name: string, chosen: Credential): (boolean, string?)
    local created, create_error = define_credential(workspace, name, chosen, 0)
    if created or create_error then return created, create_error end
    local listed, list_error = funcs.call("bee.credentials.binding:list", {workspace_id = workspace})
    local result = bounds.object(listed)
    local data = result and bounds.object(result.value)
    if list_error or not result or result.ok ~= true or not data or type(data.definitions) ~= "table" then return false, "read existing credential" end
    for _, item in ipairs(data.definitions) do
        local definition = bounds.object(item)
        if definition and definition.name == name then
            if not same_credential(definition, chosen) then return false, "existing credential " .. name .. " differs from host setup" end
            local current, format_error = current_format(definition, chosen.provider)
            if current == nil then return false, format_error end
            if current then return true, nil end
            local revision = bounds.count(definition.revision)
            if not revision or revision < 1 then return false, "existing credential " .. name .. " has an invalid revision" end
            local redefined, redefine_error = define_credential(workspace, name, chosen, revision)
            if redefined then return true, nil end
            return false, redefine_error or "existing credential " .. name .. " changed during host setup"
        end
    end
    return false, "credential conflict was not readable"
end
-- admitted_login selects the person's machine login for a <provider>_login
-- credential the host map does not name, when the credential broker admits a
-- login file for that provider: a host provider, or a driver a person
-- approved through an overlay. The broker checks the source again at define.
local function admitted_login(name: string): Credential?
    local provider = name:match("^([a-z][a-z0-9]*)_login$")
    if not provider then return nil end
    local raw, call_error = funcs.call("bee.credentials.binding:capabilities")
    local reply = bounds.object(raw)
    local value = reply and reply.ok == true and bounds.object(reply.value) or nil
    local files = value and bounds.object(value.file_destinations) or nil
    if call_error or not files or type(files[provider]) ~= "string" then return nil end
    return {provider = provider, source = {kind = "fs_directory", ref = MACHINE_LOGIN}, projection_kind = "file", optional = true}
end
local function admitted_key(name: string): Credential?
    local keys = sources.keys()
    local key = keys and keys[name]
    if not key then return nil end
    return {provider = key.provider, source = {kind = "env_variable", ref = key.ref}, projection_kind = "environment", optional = true}
end
local function handle(raw: unknown): {[string]: unknown}
    local request = bounds.object(raw)
    if not request then return fail("request must be an object") end
    if bounds.fields(request, {"workspace_id", "definition_ref", "expected_definition_digest", "placement_kind", "private_home"}) then return fail("unknown field") end
    if request.private_home ~= nil and type(request.private_home) ~= "boolean" then return fail("private_home must be a boolean") end
    if request.placement_kind ~= nil and not bounds.id(request.placement_kind) then return fail("placement_kind is not an identifier") end
    local workspace, ref = bounds.id(request.workspace_id), bounds.id(request.definition_ref)
    if not workspace or not ref then return fail("workspace_id and definition_ref are required") end
    local expected = bounds.text(request.expected_definition_digest, 64)
    if not expected or #expected ~= 64 or not expected:match("^[0-9a-f]+$") then return fail("expected_definition_digest must be a lowercase SHA-256 hex digest") end
    local launch, launch_error = definition.load(ref)
    if not launch then return fail(tostring(launch_error)) end
    if launch.digest ~= expected then return fail("launch definition changed") end
    launch.credentials = definition.credential_names(launch, bounds.id(request.placement_kind) or "native", request.private_home == true)
    if #launch.credentials == 0 then return {ok = true, credentials = {}} end
    local entry = registry.get(SETUP)
    local data = entry and bounds.object(entry.data)
    local configured = data and bounds.object(data.credentials)
    local selected: {[string]: Credential} = {}
    if not security.can("bee.credentials.manage", workspace) then return fail("credential management is not authorized") end
    for _, name in ipairs(launch.credentials) do
        local chosen = configured and credential(configured[name]) or admitted_login(name) or admitted_key(name)
        if not chosen then return fail("host setup has no valid credential for " .. name) end
        selected[name] = chosen
    end
    for _, name in ipairs(launch.credentials) do
        local chosen = selected[name]
        if not chosen then return fail("host setup credential is missing") end
        local ok, setup_error = ensure_credential(workspace, name, chosen)
        if not ok then return fail(setup_error or "define credential") end
    end
    return {ok = true, credentials = launch.credentials}
end
-- A request without a value reports whether the key is set and changes
-- nothing; an empty value clears it.
local function set_credential(raw: unknown): {[string]: unknown}
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"workspace_id", "definition_ref", "expected_definition_digest", "name", "value"}) then return fail("credential request is malformed") end
    local workspace, ref, name = bounds.id(request.workspace_id), bounds.id(request.definition_ref), bounds.id(request.name)
    if not workspace or not ref or not name then return fail("credential identity is invalid") end
    if request.value ~= nil and type(request.value) ~= "string" then return fail("credential value must be text") end
    if not security.can("bee.credentials.manage", workspace) then return fail("credential management is not authorized") end
    local launch = definition.load(ref)
    if not launch or launch.digest ~= request.expected_definition_digest then return fail("launch definition changed") end
    local declared = bounds.member(name, launch.credentials) or bounds.member(name, launch.private_credentials or {}) or bounds.member(name, launch.docker_credentials or {})
    local chosen = declared and admitted_key(name)
    if not chosen then return fail("launch definition does not admit an entered credential") end
    if request.value == nil then
        local raw_list, list_error = funcs.call("bee.credentials.binding:list", {workspace_id = workspace})
        local listed = bounds.object(raw_list)
        local data = listed and listed.ok == true and bounds.object(listed.value)
        if list_error or not data then return fail("credential state could not be read") end
        for _, item in ipairs(bounds.array(data.definitions) or {}) do
            local existing = bounds.object(item)
            if existing and existing.name == name then return {ok = true, value = {name = name, present = existing.value_present == true}} end
        end
        return {ok = true, value = {name = name, present = false}}
    end
    local ensured = ensure_credential(workspace, name, chosen)
    if not ensured then return fail("credential definition could not be set") end
    local raw_reply, call_error = funcs.call("bee.credentials.binding:set_value", {workspace_id = workspace, name = name, value = request.value})
    local reply = bounds.object(raw_reply)
    if call_error or not reply or reply.ok ~= true then return fail("credential value could not be set") end
    return {ok = true, value = {name = name, present = request.value ~= ""}}
end
return {handle = handle, set_credential = set_credential}

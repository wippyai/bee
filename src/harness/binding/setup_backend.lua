-- MIT. The credentials a launch definition declares, defined for a workspace
-- from what the host selected for them.
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local definition = require("definition")
local sources = require("sources")
local SETUP = "bee.harness.launch:harness_setup"
local MACHINE_LOGIN = "bee.env:machine_login_source"
local function fail(message: string): {[string]: unknown} return {ok = false, error = message} end
type Credential = {provider: string, source: {kind: string, ref: string}, optional: boolean}
local function credential(value: unknown): Credential?
    local object = bounds.object(value)
    if not object or bounds.fields(object, {"provider", "source", "optional"}) then return nil end
    local provider = bounds.id(object.provider)
    local source = bounds.object(object.source)
    if not provider or not source or bounds.fields(source, {"kind", "ref"}) then return nil end
    local kind = bounds.member(source.kind, {"env_variable", "fs_directory"})
    local ref = bounds.id(source.ref)
    if not kind or not ref then return nil end
    if object.optional ~= nil and type(object.optional) ~= "boolean" then return nil end
    return {provider = provider, source = {kind = kind, ref = ref}, optional = object.optional == true}
end
local function broker(operation: string, value: {[string]: unknown}): ({[string]: unknown}?, string?)
    local raw, call_error = funcs.call("bee.credentials.binding:" .. operation, value)
    local reply = bounds.object(raw)
    if call_error or not reply then return nil, tostring(call_error or operation .. " credential") end
    local fault = bounds.object(reply.error)
    if reply.ok ~= true then return nil, tostring(fault and fault.message or operation .. " credential") end
    return bounds.object(reply.value), nil
end
local function ensure_credential(workspace: string, name: string, chosen: Credential): string?
    local _, refused = broker("define", {workspace_id = workspace, name = name, provider = chosen.provider, source = chosen.source, optional = chosen.optional, keep = true})
    return refused
end
-- admitted_login selects the person's machine login for a <provider>_login
-- credential the host map does not name, when the credential broker admits a
-- login file for that provider: a host provider, or a driver a person
-- approved through an overlay. The broker checks the source again at define.
local function admitted_login(name: string): Credential?
    local provider = name:match("^([a-z][a-z0-9]*)_login$")
    if not provider then return nil end
    local value = broker("capabilities", {})
    local files = value and bounds.object(value.file_destinations) or nil
    if not files or type(files[provider]) ~= "string" then return nil end
    return {provider = provider, source = {kind = "fs_directory", ref = MACHINE_LOGIN}, optional = true}
end
local function admitted_key(name: string): Credential?
    local keys = sources.keys()
    local key = keys and keys[name]
    if not key then return nil end
    return {provider = key.provider, source = {kind = "env_variable", ref = key.ref}, optional = true}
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
        local setup_error = ensure_credential(workspace, name, chosen)
        if setup_error then return fail(setup_error) end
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
        local data = broker("list", {workspace_id = workspace})
        if not data then return fail("credential state could not be read") end
        for _, item in ipairs(bounds.array(data.definitions) or {}) do
            local existing = bounds.object(item)
            if existing and existing.name == name then return {ok = true, value = {name = name, present = existing.value_present == true}} end
        end
        return {ok = true, value = {name = name, present = false}}
    end
    if ensure_credential(workspace, name, chosen) then return fail("credential definition could not be set") end
    if not broker("set_value", {workspace_id = workspace, name = name, value = request.value}) then return fail("credential value could not be set") end
    return {ok = true, value = {name = name, present = request.value ~= ""}}
end
return {handle = handle, set_credential = set_credential}

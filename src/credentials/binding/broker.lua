-- MIT. The credentials a workspace has: named from a source the host admits,
-- given a value by the person, listed.
local sql = require("sql")
local security = require("security")
local bounds = require("bounds")
local credential_protocol = require("credential_protocol")
local store = require("store")
local revocation = require("revocation")
local transaction = require("transaction")
local sources = require("sources")
local part_configuration = require("part_configuration")
local M = {}
M.MANAGE = part_configuration.MANAGE
M.MAX_LIST = 64
M.configuration_setup = part_configuration.configuration_setup
type Reply = credential_protocol.Reply
local FORMS: {[string]: credential_protocol.Form} = {env_variable = "environment", fs_directory = "file"}
local fail = part_configuration.fail
local succeed = part_configuration.succeed
local actor = part_configuration.actor
local open = part_configuration.open
local function manages(workspace_id: string): Reply?
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.MANAGE, workspace_id) then return fail("DENIED", "caller does not manage workspace " .. workspace_id) end
    return nil
end
local function view(source: store.Source): {[string]: unknown}
    return {workspace_id = source.workspace_id, name = source.name, revision = source.revision, provider = source.provider, form = source.form,
        source_ref = source.source_ref, destination = source.destination, optional = source.optional, digest = source.digest}
end
-- define names a credential, or replaces the source of one and ends the
-- attempts that were given it. Replacing names the revision it replaces, so
-- two managers cannot overwrite each other unseen. With keep, a name that already has this source
-- stays as it is while the host says the same of it, and one that has another
-- source is refused.
function M.define(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id", "name", "provider", "source", "optional", "keep", "expected_revision"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local workspace_id, name, provider = bounds.id(object.workspace_id), bounds.id(object.name), bounds.id(object.provider)
    if not workspace_id then return fail("INVALID", "workspace_id is not an identifier") end
    if not name then return fail("INVALID", "name is not an identifier") end
    if not provider then return fail("INVALID", "provider is not an identifier") end
    for _, flag in ipairs({"optional", "keep"}) do
        if object[flag] ~= nil and type(object[flag]) ~= "boolean" then return fail("INVALID", flag .. " must be a boolean") end
    end
    local origin = bounds.object(object.source)
    local form = origin and not bounds.fields(origin, {"kind", "ref"}) and FORMS[tostring(origin.kind)] or nil
    local source_ref = origin and bounds.id(origin.ref) or nil
    if not form or not source_ref then return fail("INVALID", "source takes a kind, env_variable or fs_directory, and a ref") end
    local refused = manages(workspace_id)
    if refused then return refused end
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return fail("STORAGE", admitted_error or "host sources") end
    local optional = object.optional == true
    local measured, unmeasured = part_configuration.measure(admitted, source_ref, workspace_id, provider, form, optional, nil)
    if not measured then return assert(unmeasured) end
    local db, open_failure = open()
    if not db then return open_failure end
    local result = transaction.write(db, "credential source", function(tx: sql.Transaction)
        local existing, existing_error = store.source(tx, workspace_id, name)
        if existing_error then return transaction.failure("STORAGE", existing_error) end
        if existing and object.keep == true then
            if existing.provider ~= provider or existing.form ~= form or existing.source_ref ~= source_ref or existing.optional ~= optional then
                return transaction.failure("CONFLICT", "existing credential " .. name .. " differs from host setup")
            end
            if existing.digest == measured.digest then return transaction.success(view(existing), true) end
        elseif existing and bounds.count(object.expected_revision) ~= existing.revision then
            return transaction.failure("CONFLICT", "credential " .. name .. " is at revision " .. tostring(existing.revision) .. "; name it as expected_revision to replace it")
        end
        local problem = store.save(tx, {workspace_id = workspace_id, name = name, revision = 1, provider = provider, form = form, source_ref = source_ref,
            destination = measured.destination, optional = optional, digest = measured.digest})
        if not problem and existing then problem = revocation.replaced_source(tx, workspace_id, name) end
        if problem then return transaction.failure("STORAGE", problem) end
        local stored, stored_error = store.source(tx, workspace_id, name)
        if not stored then return transaction.failure("STORAGE", stored_error or "read credential source") end
        return transaction.success(view(stored), false)
    end)
    db:release()
    if not result.ok then return fail(result.code or "STORAGE", result.message or "define failed") end
    return succeed(result.value)
end
-- set_value keeps what the person entered for a credential, or clears it with
-- an empty value. A changed value ends the attempts that hold the old one.
function M.set_value(value: unknown): Reply
    local request = bounds.object(value)
    if not request or bounds.fields(request, {"workspace_id", "name", "value"}) then return fail("INVALID", "credential value request is malformed") end
    local workspace_id, name = bounds.id(request.workspace_id), bounds.id(request.name)
    if not workspace_id or not name then return fail("INVALID", "credential identity is invalid") end
    local refused = manages(workspace_id)
    if refused then return refused end
    local secret = bounds.text(request.value, credential_protocol.MAX_SECRET_BYTES)
    if not secret or secret:find("[%z\r\n]") then return fail("INVALID", "credential value cannot be carried in an environment") end
    local admitted, admission_error = sources.host_sources()
    if not admitted then return fail("UNAVAILABLE", admission_error or "credential admission unavailable") end
    local db, open_failure = open()
    if not db then return open_failure end
    local result = transaction.write(db, "credential value", function(tx: sql.Transaction)
        local source, read_error = store.source(tx, workspace_id, name)
        if read_error then return transaction.failure("STORAGE", read_error) end
        if not source then return transaction.failure("NOT_FOUND", "no credential " .. name .. " in workspace " .. workspace_id) end
        local ref = source.source_ref
        if source.form ~= "environment" or not sources.accepts_value(ref) then return transaction.failure("DENIED", "credential source does not accept person-entered values") end
        if not sources.admits(admitted, ref, workspace_id, source.provider, "environment") then return transaction.failure("DENIED", "credential source is no longer admitted") end
        local held, unreadable = store.entered_value(tx, workspace_id, ref)
        local problem: string? = nil
        if secret == "" then problem = store.clear_entered_value(tx, workspace_id, ref) else problem = store.put_entered_value(tx, workspace_id, ref, secret) end
        if not problem and (unreadable or (held and held ~= secret)) then problem = revocation.replaced_value(tx, workspace_id, ref, name) end
        if problem then return transaction.failure("UNAVAILABLE", "credential value could not be set") end
        return transaction.success({workspace_id = workspace_id, name = name, present = secret ~= ""}, false)
    end)
    db:release()
    if not result.ok then return fail(result.code or "STORAGE", result.message or "credential value could not be set") end
    return succeed(result.value)
end
function M.list(value: unknown): Reply
    local object = bounds.object(value)
    local workspace_id = object and not bounds.fields(object, {"workspace_id"}) and bounds.id(object.workspace_id) or nil
    if not workspace_id then return fail("INVALID", "list takes a workspace_id") end
    local refused = manages(workspace_id)
    if refused then return refused end
    local db, open_failure = open()
    if not db then return open_failure end
    local found, read_error = store.sources(db, workspace_id, M.MAX_LIST)
    local views: {{[string]: unknown}} = {}
    for index, source in ipairs(found or {}) do
        views[index] = view(source)
        if source.form == "environment" and sources.accepts_value(source.source_ref) then
            views[index].value_present, read_error = store.entered_present(db, workspace_id, source.source_ref)
        end
        if read_error then break end
    end
    db:release()
    if read_error then return fail("STORAGE", read_error) end
    return succeed({workspace_id = workspace_id, definitions = views})
end
function M.capabilities(): Reply
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return fail("STORAGE", admitted_error or "host sources") end
    local destinations: {[string]: string}, file_destinations: {[string]: string} = {}, {}
    local providers = sources.providers(admitted)
    for _, provider in ipairs(providers) do
        local selected = sources.format(admitted, provider)
        if selected then
            destinations[provider] = sources.destination(selected, "environment")
            file_destinations[provider] = sources.destination(selected, "file")
        end
    end
    return succeed({providers = providers, destinations = destinations, file_destinations = file_destinations,
        max_secret_bytes = credential_protocol.MAX_SECRET_BYTES, max_file_bytes = credential_protocol.MAX_FILE_BYTES})
end
return M

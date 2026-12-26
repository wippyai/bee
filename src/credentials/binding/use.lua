-- MIT. The credentials an attempt was given: checked by what its own record
-- names, delivered while it starts, and a login file it refreshed taken back.
local sql = require("sql")
local hash = require("hash")
local security = require("security")
local env = require("env")
local fs = require("fs")
local json = require("json")
local bounds = require("bounds")
local credential_protocol = require("credential_protocol")
local store = require("store")
local attempts = require("attempts")
local transaction = require("transaction")
local sources = require("sources")
local formats = require("formats")
local part_configuration = require("part_configuration")
local M = {}
M.ISSUE = "bee.credentials.issue"
M.WRITE_BACK = "bee.credentials.write_back"
local MATERIALIZE = part_configuration.MATERIALIZE
local MAX_FILE_BYTES = part_configuration.MAX_FILE_BYTES
type Reply = credential_protocol.Reply
type Secret = credential_protocol.Secret
type Measured = part_configuration.Measured
type ProviderFile = {source_path: string, path: string, optional: boolean}
type Used = {secret: Secret, owner_id: string, state: string}
local fail = part_configuration.fail
local succeed = part_configuration.succeed
local actor = part_configuration.actor
local open = part_configuration.open
local read_source_file = part_configuration.read_source_file

-- holds is the one check of a credential: the source it was selected from is
-- still the one its name has, and the host still says the same of it.
local function holds(db: store.Reader, admitted: sources.SourceSet, secret: Secret, audience: string): (Measured?, Reply?)
    local source, read_error = store.source(db, secret.workspace_id, secret.name)
    if read_error then return nil, fail("STORAGE", read_error) end
    if not source or source.revision ~= secret.revision then
        return nil, fail("CONFLICT", "credential " .. secret.name .. " was replaced; start the agent again to use the new one")
    end
    local measured, refused = part_configuration.measure(admitted, source.source_ref, source.workspace_id, source.provider, source.form, source.optional, audience)
    if not measured then return nil, refused end
    if measured.digest ~= source.digest then
        return nil, fail("CONFLICT", "the host changed credential " .. secret.name .. "; set the agent up again before it is used")
    end
    return measured, nil
end
-- select names the credential a start gives its attempt.
function M.select(value: unknown): Reply
    local request = bounds.object(value)
    if not request or bounds.fields(request, {"workspace_id", "name", "require_value"}) then return fail("INVALID", "credential selection is malformed") end
    local workspace_id, name = bounds.id(request.workspace_id), bounds.id(request.name)
    if not workspace_id or not name then return fail("INVALID", "credential identity is invalid") end
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.ISSUE, workspace_id) then return fail("DENIED", "caller may not use credentials of workspace " .. workspace_id) end
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return fail("STORAGE", admitted_error or "host sources") end
    local db, open_failure = open()
    if not db then return open_failure end
    local function selected(): Reply
        local source, read_error = store.source(db, workspace_id, name)
        if read_error then return fail("STORAGE", read_error) end
        if not source then return fail("NOT_FOUND", "no credential " .. name .. " in workspace " .. workspace_id) end
        local secret: Secret = {workspace_id = workspace_id, name = name, revision = source.revision, provider = source.provider, form = source.form,
            source_ref = source.source_ref, destination = source.destination, optional = source.optional}
        local measured, refused = holds(db, admitted, secret, caller)
        if not measured then return assert(refused) end
        if source.form == "environment" then
            if request.require_value ~= true or not sources.accepts_value(source.source_ref) then return succeed(secret) end
            local present, present_error = store.entered_present(db, workspace_id, source.source_ref)
            if present == nil then return fail("STORAGE", present_error or "read entered value") end
            if present then return succeed(secret) end
            return fail("UNAVAILABLE", "API key " .. name .. " is not set; enter it in the profile editor under \"API key " .. name .. "\", then start again")
        end
        local volume = fs.get(source.source_ref)
        if not volume then return fail("UNAVAILABLE", "credential source volume is unavailable") end
        local info, stat_error = volume:stat("/" .. tostring(measured.path))
        if not info and not (stat_error and stat_error:kind() == errors.NOT_FOUND) then
            return fail("UNAVAILABLE", "credential login path could not be inspected: " .. tostring(stat_error or "unknown filesystem error"))
        end
        secret.path = measured.format.file and measured.format.file.path or nil
        secret.present = info ~= nil and info.type == "file" and info.is_dir ~= true
        return succeed(secret)
    end
    local reply = selected()
    db:release()
    return reply
end
-- given reads the credentials the attempt's record names, for a caller that
-- holds action in each of their workspaces.
local function given(db: store.Reader, attempt_id: string, action: string): ({Used}?, Reply?)
    local row, read_error = attempts.row(db, attempt_id)
    if not row then return nil, read_error and fail("STORAGE", read_error) or fail("NOT_FOUND", "attempt is not recorded") end
    local spec, spec_error = attempts.spec(row)
    if not spec then return nil, fail("STORAGE", spec_error or "attempt spec is unreadable") end
    local used: {Used} = {}
    for index, secret in ipairs(spec.secrets) do
        if not security.can(action, secret.workspace_id) then return nil, fail("DENIED", "caller may not deliver credentials of workspace " .. secret.workspace_id) end
        used[index] = {secret = secret, owner_id = spec.owner_id, state = tostring(row.execution_state)}
    end
    return used, nil
end
-- one finds a named credential among those of the attempt.
local function one(db: store.Reader, attempt_id: string, name: string, action: string): (Used?, Reply?)
    local used, refused = given(db, attempt_id, action)
    if not used then return nil, refused end
    for _, item in ipairs(used) do if item.secret.name == name then return item, nil end end
    return nil, fail("DENIED", "the attempt was not given credential " .. name)
end
-- check answers whether every credential an attempt was given still holds.
function M.check(value: unknown): Reply
    local request = bounds.object(value)
    local attempt_id = request and not bounds.fields(request, {"attempt_id"}) and bounds.id(request.attempt_id) or nil
    if not attempt_id then return fail("INVALID", "check takes an attempt_id") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return fail("STORAGE", admitted_error or "host sources") end
    local db, open_failure = open()
    if not db then return open_failure end
    local used, refused = given(db, attempt_id, MATERIALIZE)
    for _, item in ipairs(used or {}) do
        local measured, problem = holds(db, admitted, item.secret, item.owner_id)
        if not measured then refused = problem; break end
    end
    db:release()
    return refused or succeed({attempt_id = attempt_id})
end
local function decode_provider_files(value: unknown): ({ProviderFile}?, string?)
    if value == nil then return {}, nil end
    local raw = bounds.array(value)
    if not raw or #raw > 8 then return nil, "provider_files must be a list of up to eight files" end
    local decoded: {ProviderFile} = {}
    local sources_seen: {[string]: boolean}, paths_seen: {[string]: boolean} = {}, {}
    for index, item_value in ipairs(raw) do
        local item = bounds.object(item_value)
        if not item or bounds.fields(item, {"source_path", "path", "optional"}) then return nil, "provider_files contains an invalid item" end
        local source_path, path = formats.path(item.source_path), formats.path(item.path)
        if not source_path or not path or type(item.optional) ~= "boolean" or sources_seen[source_path] or paths_seen[path] then
            return nil, "provider_files contains an invalid or duplicate path"
        end
        sources_seen[source_path], paths_seen[path] = true, true
        decoded[index] = {source_path = source_path, path = path, optional = item.optional == true}
    end
    return decoded, nil
end
local function entered(db: store.Reader, secret: Secret, measured: Measured): Reply
    local ref = secret.source_ref
    local value: unknown, value_error: unknown = nil, nil
    if sources.accepts_value(ref) then
        local read_error: string? = nil
        value, read_error = store.entered_value(db, secret.workspace_id, ref)
        if read_error then return fail("UNAVAILABLE", read_error) end
    else
        value, value_error = env.get(ref)
    end
    if value_error or type(value) ~= "string" or value == "" then
        if secret.optional and (not value_error or errors.wrap(value_error, "credential source"):kind() == errors.NOT_FOUND) then return succeed({format = measured.format, write_back = false}) end
        return fail("UNAVAILABLE", "source " .. ref .. " yields no value")
    end
    if #value > credential_protocol.MAX_SECRET_BYTES then return fail("INVALID", "source " .. ref .. " exceeds " .. tostring(credential_protocol.MAX_SECRET_BYTES) .. " bytes") end
    if value:find("[%z\r\n]") then return fail("INVALID", "source " .. ref .. " holds bytes an environment value cannot carry") end
    return succeed({format = measured.format, value = value, write_back = false})
end
-- login reads a provider's login file, with the setup file the host admits
-- beside it and the provider's own configuration files the driver asked for.
local function login(admitted: sources.SourceSet, secret: Secret, measured: Measured, audience: string, provider_files: {ProviderFile}): Reply
    local path, file = measured.path, measured.format.file
    if not path or not file then return fail("CONFLICT", "credential format has no file") end
    local volume = fs.get(secret.source_ref)
    if not volume then return fail("UNAVAILABLE", "source root " .. secret.source_ref .. " unavailable") end
    local function add(destination: string, content: string, source_path: string)
        file.initialize[#file.initialize + 1] = {path = destination, content = content, source_path = source_path, on_missing_login = true}
    end
    local setup = measured.setup
    if setup then
        local content, status, setup_error = read_source_file(volume, setup.path, setup.content_format, setup.content_format == "json" and 4096 or 65536, "setup file")
        if status == "PRESENT" and content then add(setup.destination, content, setup.path)
        elseif status == "MISSING" and setup.content_format == "opaque" and setup.initialize_empty then
            -- An absent opaque setup is a measured empty base. Returning its
            -- admitted destination lets placement authorize an empty
            -- first-use composition without reading another retained file.
            add(setup.destination, "", setup.path)
        elseif status ~= "MISSING" then return fail(status or "UNAVAILABLE", setup_error or "source setup file unavailable") end
    end
    for _, requested in ipairs(provider_files) do
        local duplicate = setup ~= nil and requested.source_path == setup.path and requested.path == setup.destination
        if setup and not duplicate and (requested.source_path == setup.path or requested.path == setup.destination) then
            return fail("CONFLICT", "provider configuration file overlaps an admitted setup file")
        end
        for _, existing in ipairs(file.initialize) do
            if existing.path == requested.path and existing.source_path == requested.source_path then duplicate = true
            elseif existing.path == requested.path or existing.source_path == requested.source_path then
                return fail("CONFLICT", "provider configuration file overlaps an admitted setup file")
            end
        end
        if not duplicate then
            local format, refused = sources.additional_file(admitted, secret.source_ref, secret.workspace_id, secret.provider, audience, requested.source_path, requested.path)
            if not format then return fail("FORBIDDEN", refused or "provider configuration file is not admitted") end
            local content, status, read_error = read_source_file(volume, requested.source_path, format, MAX_FILE_BYTES, "provider configuration file")
            -- Optional provider settings may not exist on a machine that has
            -- only the provider's login file.
            if status == "PRESENT" and content then add(requested.path, content, requested.source_path)
            elseif status ~= "MISSING" or not requested.optional then
                return fail(status or "UNAVAILABLE", read_error or "provider configuration file unavailable")
            end
        end
    end
    local resolved, format_error = formats.decode(measured.format)
    if not resolved then return fail("CONFLICT", format_error or "credential setup format is invalid") end
    -- Login formats belong to the harness. Do not guess OS-keyring locations
    -- or reinterpret provider fields; only an actual admitted file is
    -- delivered. Its bytes remain outside persisted state.
    local content, status, content_error = read_source_file(volume, path, file.content_format, MAX_FILE_BYTES, "login file")
    if status == "MISSING" and secret.optional then return succeed({format = resolved, source_path = path, write_back = measured.write_back}) end
    if status ~= "PRESENT" or not content then return fail(status == "MISSING" and "UNAVAILABLE" or status or "UNAVAILABLE", content_error or "source login file unavailable") end
    local source_digest = hash.sha256(content)
    if not source_digest then return fail("UNAVAILABLE", "login source could not be measured") end
    return succeed({format = resolved, value = content, source_path = path, source_digest = source_digest, write_back = measured.write_back})
end
-- materialize delivers one credential to the attempt that is starting with it.
-- An entered value is read in the transaction that checks it. A login file is
-- read with no transaction open, since a file may be slow, and the credential
-- is checked again after it: one replaced meanwhile is not delivered. The
-- runner asks for the attempt's own state before it writes anything.
function M.materialize(value: unknown): Reply
    local request = bounds.object(value)
    if not request or bounds.fields(request, {"attempt_id", "name", "provider_files"}) then return fail("INVALID", "credential delivery request is malformed") end
    local attempt_id, name = bounds.id(request.attempt_id), bounds.id(request.name)
    if not attempt_id or not name then return fail("INVALID", "credential delivery names an attempt and a credential") end
    local provider_files, provider_files_error = decode_provider_files(request.provider_files)
    if not provider_files then return fail("INVALID", provider_files_error or "provider_files is invalid") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return fail("STORAGE", admitted_error or "host sources") end
    local delivered: Reply? = nil
    local function standing(first: boolean): (Used?, Measured?, Reply?)
        local db, open_failure = open()
        if not db then return nil, nil, open_failure end
        local used: Used? = nil
        local measured: Measured? = nil
        local refused: Reply? = nil
        local read = transaction.read(db, "credential delivery", function(tx: sql.Transaction): transaction.Result
            used, refused = one(tx, attempt_id, name, MATERIALIZE)
            if used and first and used.state ~= "starting" then refused = fail("CONFLICT", "the attempt is not starting")
            elseif used then measured, refused = holds(tx, admitted, used.secret, used.owner_id) end
            if used and measured and used.secret.form ~= "file" then delivered = entered(tx, used.secret, measured) end
            return transaction.success(nil, false)
        end)
        db:release()
        if not read.ok then return nil, nil, fail(read.code or "STORAGE", read.message or "read credential") end
        if not used or not measured then return nil, nil, refused or fail("DENIED", "credential is unavailable") end
        return used, measured, nil
    end
    local used, measured, refused = standing(true)
    if not used or not measured then return refused or fail("DENIED", "credential is unavailable") end
    if used.secret.form ~= "file" then
        if #provider_files > 0 then return fail("INVALID", "provider_files is only valid for a login file") end
        return delivered or fail("UNAVAILABLE", "the credential was not read")
    end
    local reply = login(admitted, used.secret, measured, used.owner_id, provider_files)
    local _, _, replaced = standing(false)
    return replaced or reply
end
-- write_back returns a login file the attempt's provider refreshed to the
-- source it was read from, while that source is what the attempt was given.
function M.write_back(value: unknown): Reply
    local request = bounds.object(value)
    if not request or bounds.fields(request, {"attempt_id", "name", "source_digest", "value"}) then return fail("INVALID", "provider token write-back is malformed") end
    local attempt_id, name, source_digest = bounds.id(request.attempt_id), bounds.id(request.name), bounds.digest_hex(request.source_digest)
    local content = request.value
    if not attempt_id or not name or not source_digest or type(content) ~= "string" then return fail("INVALID", "provider token write-back metadata is invalid") end
    if #content == 0 or #content > MAX_FILE_BYTES then return fail("INVALID", "provider token update exceeds the file bound") end
    local next_digest = hash.sha256(content)
    if not next_digest then return fail("UNAVAILABLE", "provider token update could not be measured") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    local admitted, admitted_error = sources.host_sources()
    if not admitted then return fail("STORAGE", admitted_error or "host sources") end
    local db, open_failure = open()
    if not db then return open_failure end
    local result = transaction.write(db, "credential token write-back", function(tx: sql.Transaction)
        local used, refused = one(tx, attempt_id, name, M.WRITE_BACK)
        local measured: Measured? = nil
        if used then measured, refused = holds(tx, admitted, used.secret, used.owner_id) end
        local file = measured and measured.format.file or nil
        if not used or not measured then
            return transaction.failure(refused and refused.error and refused.error.code or "DENIED", refused and refused.error and refused.error.message or "credential is unavailable")
        end
        if used.state == "intended" or not file or not measured.write_back then
            return transaction.failure("DENIED", "host admission does not allow token write-back for this file")
        end
        if file.content_format == "json" then
            local ok, parsed = pcall(json.decode, content)
            if not ok or type(parsed) ~= "table" then return transaction.failure("INVALID", "provider token update is not valid JSON") end
        end
        local volume = fs.get(used.secret.source_ref)
        if not volume then return transaction.failure("UNAVAILABLE", "provider login source volume unavailable") end
        local current, status, read_error = read_source_file(volume, tostring(measured.path), file.content_format, MAX_FILE_BYTES, "login file")
        if status ~= "PRESENT" or not current then return transaction.failure("CONFLICT", read_error or "the original provider login is no longer present") end
        local current_digest = hash.sha256(current)
        if not current_digest then return transaction.failure("UNAVAILABLE", "provider login could not be measured") end
        if current_digest == next_digest then return transaction.success({written = false}, false) end
        if current_digest ~= source_digest then return transaction.failure("CONFLICT", "the provider login changed after it was delivered") end
        local published, write_error = volume:writefile("/" .. tostring(measured.path), content, {atomic = true})
        if not published then
            local details = bounds.object(write_error and write_error:details() or nil)
            if details and details.published == true then
                return transaction.refusal("UNCERTAIN", "provider token update was published but durability requires inspection", nil)
            end
            return transaction.failure("UNAVAILABLE", "provider token update was refused")
        end
        return transaction.success({written = true}, false)
    end)
    db:release()
    if not result.ok then return fail(result.code or "STORAGE", result.message or "provider token write-back failed") end
    return succeed(result.value)
end
return M

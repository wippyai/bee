-- MIT. What the host says of a credential source, and provider configuration
-- setup.
local sql = require("sql")
local hash = require("hash")
local uuid = require("uuid")
local security = require("security")
local env = require("env")
local fs = require("fs")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
local credential_protocol = require("credential_protocol")
local store = require("store")
local sources = require("sources")
local formats = require("formats")
local funcs = require("funcs")
local ask = require("ask")
local configuration_admission = require("configuration_admission")
local configuration_check = require("configuration_check")
local identity = require("identity")
local M = {}
M.MANAGE = "bee.credentials.manage"
M.MATERIALIZE = "bee.credentials.materialize"
M.MAX_FILE_BYTES = credential_protocol.MAX_FILE_BYTES
local function fail(code: string, message: string): credential_protocol.Reply
    return {ok = false, error = {code = code, message = message}, value = nil}
end
local function succeed(value: unknown): credential_protocol.Reply
    return {ok = true, error = nil, value = value}
end
local actor = identity.actor

local function open(): (sql.DB?, credential_protocol.Reply?)
    local db, open_error = store.open()
    if not db then return nil, fail("STORAGE", open_error or "open credential store") end
    return db, nil
end
type Measured = {format: formats.Format, destination: string, digest: string, path: string?, setup: sources.Setup?, write_back: boolean}
local function read_source_file(volume: fs.FS, path: string, content_format: string, bound: integer, label: string): (string?, string?, string?)
    local file, open_error = volume:open("/" .. path, "r")
    if not file then
        if open_error and open_error:kind() == errors.NOT_FOUND then return nil, "MISSING", nil end
        return nil, "UNAVAILABLE", "source " .. label .. ": " .. tostring(open_error or "unavailable")
    end
    local chunks: {string} = {}
    local size: integer = 0
    while true do
        local remaining = bound + 1 - size
        if remaining <= 0 then break end
        local chunk, read_error = file:read(math.min(4096, remaining))
        if read_error and tostring(read_error) == "EOF" then break end
        if read_error then
            file:close()
            return nil, "UNAVAILABLE", "source " .. label .. " could not be read"
        end
        if chunk == nil or chunk == "" then break end
        if type(chunk) ~= "string" then
            file:close()
            return nil, "UNAVAILABLE", "source " .. label .. " yielded invalid bytes"
        end
        chunks[#chunks + 1] = chunk
        size = size + #chunk
    end
    file:close()
    local content = table.concat(chunks)
    if #content == 0 then return nil, "UNAVAILABLE", "source " .. label .. " is empty" end
    if #content > bound then return nil, "INVALID", "source " .. label .. " exceeds " .. tostring(bound) .. " bytes" end
    if content_format == "json" then
        local ok, parsed = pcall(json.decode, content)
        if not ok or type(parsed) ~= "table" then return nil, "INVALID", "source " .. label .. " is not valid JSON" end
    end
    return content, "PRESENT", nil
end
-- measure reads what the host says today of one source for a provider, and
-- digests all of it. A named source keeps that digest: it is used only while
-- the host still says the same.
local function measure(admitted: sources.SourceSet, ref: string, workspace_id: string, provider: string, form: credential_protocol.Form,
    optional: boolean, audience: string?): (Measured?, credential_protocol.Reply?)
    if not sources.admits(admitted, ref, workspace_id, provider, form, audience) then
        return nil, fail("FORBIDDEN", "the host does not admit source " .. ref .. " for " .. provider .. " in workspace " .. workspace_id)
    end
    local format, format_error = sources.format(admitted, provider)
    local destination = format and sources.destination(format, form) or nil
    if not format or not destination then return nil, fail("CONFLICT", format_error or "credential format has no " .. form .. " destination") end
    local measured: Measured = {format = format, destination = destination, digest = "", write_back = false}
    local said: {[string]: unknown} = {provider = provider, form = form, source_ref = ref, destination = destination, optional = optional, format = format}
    if form == "environment" then
        local variable, variable_error = sources.variable(ref)
        if not variable then return nil, fail("INVALID", variable_error or "credential source is not a variable") end
        said.variable = variable
    else
        local directory, directory_error = sources.directory(ref)
        if not directory then return nil, fail("INVALID", directory_error or "file source unavailable") end
        local path, path_error = sources.file_path(admitted, ref, workspace_id, provider, audience, format)
        if not path then return nil, fail("FORBIDDEN", path_error or "file source unavailable") end
        local setup, setup_error = sources.setup(admitted, ref, workspace_id, provider, audience)
        if setup_error then return nil, fail("FORBIDDEN", setup_error) end
        local auxiliary_files, auxiliary_error = sources.auxiliary_rules(admitted, ref, workspace_id, provider, audience)
        if not auxiliary_files then return nil, fail("FORBIDDEN", auxiliary_error or "host auxiliary file declarations unavailable") end
        local write_back, write_back_error = sources.token_write_back(admitted, ref, workspace_id, provider, audience)
        if write_back_error or write_back == nil then return nil, fail("FORBIDDEN", write_back_error or "file write-back admission unavailable") end
        measured.path, measured.setup, measured.write_back = path, setup, write_back
        said.directory, said.path, said.setup, said.auxiliary_files, said.write_back = directory, path, setup, auxiliary_files, write_back
    end
    local digest, digest_error = canonical.digest(said)
    if not digest then return nil, fail("INVALID", digest_error or "credential source is not measurable") end
    measured.digest = digest
    return measured, nil
end
local function configuration_io(workspace: string, provider: string, base_path: string, launch: configuration_check.Context?): (configuration_admission.IO?, sql.DB?, sources.Setup?, credential_protocol.Reply?)
    local admitted, source_error = sources.host_sources()
    if not admitted then return nil, nil, nil, fail("UNAVAILABLE", source_error or "Configuration sources are unavailable.") end
    local selected_ref: string? = nil
    local selected_setup: sources.Setup? = nil
    for _, source in ipairs(admitted.sources) do
        if source.provider == provider and (source.workspace_id == "*" or source.workspace_id == workspace) and source.setup and source.setup.destination == base_path then
            if selected_ref and (selected_ref ~= source.ref or (selected_setup and selected_setup.path ~= source.setup.path)) then return nil, nil, nil, fail("CONFLICT", "Configuration setup names more than one source file.") end
            selected_ref, selected_setup = source.ref, source.setup
        end
    end
    if not selected_ref or not selected_setup then return nil, nil, nil, fail("FORBIDDEN", "This profile does not tell Bee where to find its configuration file. Ask the profile author to add a setup file, then choose Setup in Agents.") end
    local source_ref, setup = selected_ref, selected_setup
    local volume = fs.get(source_ref)
    if not volume then return nil, nil, nil, fail("UNAVAILABLE", "Configuration source folder is unavailable.") end
    local db, db_error = store.open()
    if not db then return nil, nil, nil, fail("STORAGE", db_error or "Configuration approval store is unavailable.") end
    local io: configuration_admission.IO = {
        measure = function(): (configuration_admission.Base?, string?)
            local content, state, err = read_source_file(volume, setup.path, setup.content_format, M.MAX_FILE_BYTES, "configuration file")
            if state == "MISSING" and setup.initialize_empty then content = "" end
            if content == nil then return nil, err or "The configuration file is missing. Create it with your provider, then choose Setup in Agents." end
            local digest, hash_error = hash.sha256(content)
            if not digest then return nil, tostring(hash_error or "Configuration file could not be measured.") end
            local root, root_error = env.get("bee.env:machine_home")
            if type(root) ~= "string" or root_error then return nil, "Configuration source path is unavailable." end
            return {content = content, digest = digest, path = root .. "/" .. setup.path}, nil
        end,
        admitted = function(base: configuration_admission.Base): (boolean?, string?) return store.configuration_admitted(db, workspace, provider, base_path, base.path, base.digest) end,
        check = function(base: configuration_admission.Base): string?
            if not launch then return "Configuration setup needs the launch it serves." end
            return configuration_check.check(launch, base_path, setup.path, base.content)
        end,
        call = function(target: string, value: {[string]: unknown}): (unknown, unknown) return funcs.call(target, value) end,
        changes = ask.changes,
    }
    return io, db, setup, nil
end
function M.configuration_setup(raw: unknown): credential_protocol.Reply
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"workspace_id", "provider", "base_path", "operation", "attempt_id", "launch"}) then return fail("INVALID", "Configuration setup request is invalid.") end
    local launch, launch_error = configuration_check.decode(request.launch)
    if not launch then return fail("INVALID", launch_error or "Configuration setup needs the launch it serves.") end
    local workspace, provider, base_path = bounds.id(request.workspace_id), bounds.id(request.provider), formats.path(request.base_path)
    local operation = bounds.member(request.operation, {"status", "admit", "materialize"})
    local attempt = bounds.id(request.attempt_id)
    if not workspace or not provider or not base_path or not operation then return fail("INVALID", "Configuration setup needs a workspace, provider and file.") end
    if operation == "materialize" and not attempt then return fail("INVALID", "Configuration setup needs the launch attempt.") end
    if operation == "admit" then attempt = uuid.v7() end
    if operation == "materialize" then
        if not security.can(M.MATERIALIZE, workspace) then return fail("DENIED", "Configuration setup is not authorized for this launch.") end
    elseif not security.can("bee.harness.setup", workspace) then return fail("DENIED", "Configuration setup is not authorized in this workspace.") end
    local io, db, setup, problem = configuration_io(workspace, provider, base_path, launch)
    if not io or not db or not setup then return problem or fail("UNAVAILABLE", "Configuration setup source is unavailable.") end
    if operation == "status" then
        local status, status_error = configuration_admission.status(io)
        db:release()
        if not status then return fail("UNAVAILABLE", status_error or "Configuration setup status is unavailable.") end
        return succeed(status)
    end
    local base, admission_error = configuration_admission.ensure(io, workspace, provider, attempt, base_path)
    db:release()
    if not base then return fail("DENIED", admission_error or "Configuration setup did not approve the file.") end
    if operation == "materialize" then return succeed({content = base.content, digest = base.digest, source_path = setup.path}) end
    return succeed({needs_setup = false, path = base.path})
end
M.fail = fail
M.succeed = succeed
M.actor = actor
M.open = open
M.measure = measure
M.read_source_file = read_source_file
return M

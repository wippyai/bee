-- MIT. Attempt materialization shared by native and Docker execution.
-- Runs only inside the admitted placement owner after its starting transition.
-- File credentials go only to the selected private home; receipts retain no
-- credential bytes. The caller owns gateway retirement even
-- when materialization fails after minting the binding.
local env = require("env")
local funcs = require("funcs")
local sql = require("sql")
local process = require("process")
local hash = require("hash")
local bounds = require("bounds")
local store = require("store")
local resources = require("resources")
local homes = require("homes")
local accounts = require("accounts")
local types = require("types")
local paths = require("paths")
local gateway_protocol = require("gateway_protocol")
local credential_protocol = require("credential_protocol")
local service_reply = require("service_reply")
local formats = require("formats")
local configuration = require("configuration")
local provider_projection = require("provider_projection")
local profile_values = require("profile_values")
local placement_profiles = require("placement_profiles")
local effective_schema = require("effective_schema")
local registry = require("registry")
local trust = require("trust")
local trust_lifetime = require("trust_lifetime")
local grants = require("grants")
local profile_grants = require("profile_grants")
local M = {}
local launch_checks = require("launch_checks")
local launch_environment = require("launch_environment")
function M.fail_start(db: sql.DB, attempt_id: string, reason: string, docker: boolean, stopped_during_materialization: boolean?): store.Result
    local fields: {[string]: unknown} = {}
    if stopped_during_materialization then
        fields.runner_pid = sql.NULL
        return store.transition(db, attempt_id, {expected_execution = "stopping",
            execution = "exited", fields = fields,
            evidence = {kind = "child.not_started", detail = reason}})
    end
    if not docker then
        local absent = store.transition(db, attempt_id, {evidence = {kind = "child.not_started", detail = reason}})
        if not absent.ok then return absent end
    end
    return store.transition(db, attempt_id, {execution = "start_failed",
        evidence = {kind = "child.start_failed", detail = reason}})
end
type WriteBack = {projection_id: string, generation: integer, source_digest: string, path: string}
type WriteBackResult = {projection_id: string, ok: boolean, code: string?, message: string?, written: boolean?}
type Prepared = {environment: {[string]: string}, working_directory: string, arguments: {string}, home_path: string, writebacks: {WriteBack}}
local function provider_home_matches(home: types.ProviderHome, source_path: string, format: formats.Format, source_write_back: boolean): boolean
    local file = format.file
    if not file then return false end
    local projected: {[string]: {source_path: string?, kind: string, write_back: boolean}} = {}
    projected[file.path] = {source_path = source_path, kind = "login", write_back = source_write_back}
    for _, item in ipairs(file.initialize) do
        if projected[item.path] ~= nil then return false end
        projected[item.path] = {source_path = item.source_path, kind = item.source_path and "config" or "state", write_back = false}
    end
    for path, actual in pairs(projected) do
        local found = false
        for _, declared in ipairs(home.files) do
            if declared.path == path then
                if actual.source_path ~= declared.source_path or actual.kind ~= declared.kind or actual.write_back ~= declared.write_back then return false end
                found = true
                break
            end
        end
        if not found then return false end
    end
    for _, expected in ipairs(home.files) do
        if projected[expected.path] == nil and not expected.optional then return false end
    end
    return true
end
function M.write_back(home_path: string, writebacks: {WriteBack}, owner_id: string, attempt_id: string): {WriteBackResult}
    local results: {WriteBackResult} = {}
    for index, candidate in ipairs(writebacks) do
        local content, read_error = homes.read_provider_file(home_path, candidate.path)
        if not content then
            results[index] = {projection_id = candidate.projection_id, ok = false, code = read_error and "UNAVAILABLE" or "NOT_FOUND", message = read_error}
        else
            local raw, call_error = funcs.call(resources.CREDENTIAL_WRITE_BACK, {projection_id = candidate.projection_id, subject = owner_id,
                audience = owner_id, attempt_id = attempt_id, generation = candidate.generation, source_digest = candidate.source_digest, value = content})
            local reply: service_reply.Reply? = nil
            local reply_error: string? = nil
            if not call_error then reply, reply_error = service_reply.decode(raw) end
            if call_error or not reply or not reply.ok then
                results[index] = {projection_id = candidate.projection_id, ok = false,
                    code = call_error and "UNAVAILABLE" or reply and not reply.ok and reply.error.code or "UNAVAILABLE",
                    message = call_error and tostring(call_error) or reply_error}
            else
                local result = bounds.object(reply.value)
                if not result then
                    results[index] = {projection_id = candidate.projection_id, ok = false, code = "UNAVAILABLE", message = "credential write-back returned malformed data"}
                else
                    local unknown_field = bounds.fields(result, {"written"})
                    if unknown_field or type(result.written) ~= "boolean" then
                        results[index] = {projection_id = candidate.projection_id, ok = false, code = "UNAVAILABLE", message = "credential write-back returned malformed data"}
                    else
                        results[index] = {projection_id = candidate.projection_id, ok = true, written = result.written}
                    end
                end
            end
        end
    end
    return results
end
local function evidence(db: sql.DB, attempt_id: string, kind: string, detail: string, fields: {[string]: unknown}?): (boolean, string?)
    local result = store.transition(db, attempt_id, {fields = fields, evidence = {kind = kind, detail = detail}})
    if not result.ok then return false, result.message end
    return true, nil
end
function M.prepare(db: sql.DB, request: types.LaunchRequest, attempt_id: string, generation: integer, expected_binding: string?, materialization_key: string?, guest_home: string?): (Prepared?, string?, string?)
    local gateway_binding: string? = nil
    local writebacks: {WriteBack} = {}
    local function finish_stopped_without_child(): boolean
        local current = store.row(db, attempt_id)
        if not current or current.execution_state ~= "stopping" or current.runner_pid ~= process.pid() then return false end
        local docker = current.placement_kind == "docker"
        local reason = docker and "containers/create: cancelled during materialization before child creation" or "stopped during materialization before child creation"
        local finished = M.fail_start(db, attempt_id, reason, docker, true)
        return finished.ok
    end
    local function refused(reason: string): (Prepared?, string?, string?)
        if not finish_stopped_without_child() then
            local current = store.row(db, attempt_id)
            if current and current.execution_state == "starting" and current.runner_pid == process.pid() then
                local failed = M.fail_start(db, attempt_id, reason, current.placement_kind == "docker")
                if not failed.ok then return nil, reason .. "; record failed start: " .. tostring(failed.message), gateway_binding end
            end
        end
        return nil, reason, gateway_binding
    end
    local function owns_attempt(): boolean
        local current = store.row(db, attempt_id)
        return current ~= nil and current.execution_state == "starting" and current.runner_pid == process.pid()
    end
    if not owns_attempt() then return refused("attempt no longer owns configuration materialization") end
    local delivery = request.delivery
    if not delivery then return refused("attempt has no owner-recorded configuration delivery") end
    if configuration.overlaps(delivery.files, {".bee-retained-login-ready.json"}) then
        evidence(db, attempt_id, "configuration.refused", "configuration overlaps retained login identity")
        return refused("configuration overlaps retained login identity")
    end
    local conflict = launch_checks.environment_conflict(request)
    if conflict then
        evidence(db, attempt_id, "environment.refused", conflict)
        return refused(conflict)
    end
    local home_key, key_error = homes.attempt_key(request.owner_id, attempt_id)
    if not home_key then
        evidence(db, attempt_id, "home.failed", key_error or "key")
        return refused(key_error or "home key")
    end
    local home_path, home_error = homes.create_attempt(home_key)
    if not home_path then
        evidence(db, attempt_id, "home.failed", home_error or "home")
        return refused(home_error or "attempt home")
    end
    evidence(db, attempt_id, "home.created", "attempt home under derived key", {home_key = home_key})
    -- A retained session is an explicit writable session resource. Select its
    -- private /home before any provider, gateway, hook or trust file is
    -- materialized; the attempt directory remains separate for evidence and
    -- cleanup. Only the persisted host-generated delivery files are replaced.
    local selected_home_path = home_path
    local retained_home = false
    if request.session_ref then
        local session_key, session_key_error = homes.session_key(request.owner_id, request.session_ref)
        local session_path = session_key and homes.ensure_session(session_key) or nil
        if not session_path then
            evidence(db, attempt_id, "session.failed", session_key_error or "session directory")
            return refused("session directory")
        end
        if request.launch.home_ref and not (guest_home and request.preferences and request.preferences.authority_grant_id) then
            selected_home_path = session_path
            retained_home = true
        end
        evidence(db, attempt_id, "session.attached", retained_home and "retained session home selected" or "retained session directory")
    end
    -- Parents this runner creates in the home for its configuration files.
    local created_parents: {[string]: boolean} = {}
    local home_os, home_os_error = homes.os_path(selected_home_path .. "/home")
    if not home_os then
        evidence(db, attempt_id, "home.failed", home_os_error or "home path")
        return refused(home_os_error or "home path")
    end
    local environment, environment_error = launch_environment.resolve_environment(request, guest_home or home_os)
    if not environment then
        evidence(db, attempt_id, "environment.failed", environment_error or "environment")
        return refused(environment_error or "environment")
    end
    local profile_environment: {[string]: string} = delivery.environment or {}
    for name, value in pairs(profile_environment) do
        if environment[name] ~= nil and environment[name] ~= value then return refused("profile environment conflicts with a host-selected variable: " .. name) end
        environment[name] = value
    end
    -- Credential replies carry bytes only to their selected destination.
    -- File logins run before immutable driver configuration so their provider
    -- parent remains runner-owned for this materialization.
    local descriptor, _, descriptor_error = profile_values.schema(request.binding_ref)
    local option_placement, option_placement_error = placement_profiles.placement(request.placement_profile_ref)
    if not option_placement then return refused(option_placement_error or "placement profile unavailable") end
    local policy_entry = registry.get(request.policy_ref)
    local policy_data = policy_entry and bounds.object(policy_entry.data)
    local file_projection = false
    local composition_bases: {[string]: string} = {}
    local composed: {[string]: boolean} = {}
    for _, file in ipairs(delivery.files) do
        if file.composition then composed[file.composition.base_path] = true end
    end
    for index, projection_id in ipairs(request.projections) do
        local generation_key = attempt_id .. ":" .. tostring(index)
        local credential_request: {[string]: unknown} = {projection_id = projection_id, subject = request.owner_id, audience = request.owner_id,
            attempt_id = attempt_id, generation_key = generation_key}
        local provider_home = request.launch.provider_home
        local checked_projection: credential_protocol.CheckedProjection? = nil
        if provider_home and provider_home.private then
            local checked_raw, check_error = funcs.call(resources.CREDENTIAL_CHECK, {projection_id = projection_id,
                subject = request.owner_id, audience = request.owner_id, attempt_id = attempt_id})
            if not owns_attempt() then
                return refused("attempt no longer owns configuration materialization")
            end
            local checked_reply: service_reply.Reply? = nil
            if not check_error then checked_reply = service_reply.decode(checked_raw) end
            if check_error or not checked_reply then
                local code = "UNAVAILABLE"
                evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": " .. code)
                return refused("projection " .. projection_id .. ": " .. code)
            end
            if checked_reply.ok == false then
                local code = checked_reply.error.code
                evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": " .. code)
                return refused("projection " .. projection_id .. ": " .. code)
            end
            local projection, projection_error = credential_protocol.checked_projection(checked_reply.value, projection_id)
            if not projection then
                evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": INVALID")
                return refused("projection " .. projection_id .. ": " .. tostring(projection_error))
            end
            if projection.subject ~= request.owner_id or projection.audience ~= request.owner_id or projection.attempt_id ~= attempt_id
                or projection.profile_id ~= request.profile_id or projection.profile_digest ~= request.profile_digest
                or projection.binding_digest ~= request.binding_digest then
                evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": DENIED")
                return refused("projection " .. projection_id .. ": DENIED")
            end
            checked_projection = projection
            if projection.projection_kind == "file" and projection.provider == provider_home.provider then
                local provider_files: {{source_path: string, path: string, optional: boolean}} = {}
                for _, file in ipairs(provider_home.files) do
                    if file.kind == "config" and file.source_path then
                        provider_files[#provider_files + 1] = {source_path = file.source_path, path = file.path, optional = file.optional}
                    end
                end
                if #provider_files > 0 then credential_request.provider_files = provider_files end
            end
        end
        local raw, call_error = funcs.call(resources.CREDENTIAL_MATERIALIZE, credential_request)
        -- Credential materialization reads an external source and can yield
        -- while the owner stops this attempt. Fence the reply before touching
        -- retained login state or recording materialization evidence.
        if not owns_attempt() then
            return refused("attempt no longer owns configuration materialization")
        end
        local reply: service_reply.Reply? = nil
        if not call_error then reply = service_reply.decode(raw) end
        if call_error or not reply then
            local code = "UNAVAILABLE"
            evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": " .. code)
            return refused("projection " .. projection_id .. ": " .. code)
        end
        if reply.ok == false then
            local code = reply.error.code
            evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": " .. code)
            return refused("projection " .. projection_id .. ": " .. code)
        end
        local expected: credential_protocol.Expected = {projection_id = projection_id, generation_key = generation_key}
        if checked_projection then
            expected.projection_kind = checked_projection.projection_kind
            expected.destination = checked_projection.destination
        end
        local projected, projection_error = credential_protocol.materialization(reply.value, expected)
        if not projected then
            evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": INVALID")
            return refused("projection " .. projection_id .. ": " .. tostring(projection_error))
        end
        if projected.projection_kind == "file" then
            local provider_home = request.launch.provider_home
            if file_projection or (not retained_home and (not provider_home or not provider_home.private)) then
                evidence(db, attempt_id, "credential.refused", "invalid file login projection")
                return refused("invalid file login projection")
            end
            local source = homes.decode_login_source({provider = projected.provider,
                definition_id = projected.definition_id, definition_revision = projected.definition_revision,
                optional = projected.optional, format = projected.format})
            local destination_name = source and source.path:match("[^/]+$") or nil
            if not source or not destination_name or projected.destination ~= destination_name then
                evidence(db, attempt_id, "credential.refused", "invalid file login projection")
                return refused("invalid file login projection")
            end
            if provider_home and (provider_home.provider ~= source.source.provider
                or not provider_home_matches(provider_home, projected.source_path, projected.format, projected.write_back)) then
                evidence(db, attempt_id, "credential.refused", "provider login files do not match the driver declaration")
                return refused("provider login files do not match the driver declaration")
            end
            if guest_home then
                local roots: {string} = {guest_home}
                if request.placement_profile_ref then
                    local selected, profile_error = provider_projection.roots(request.placement_profile_ref)
                    if not selected then return refused(profile_error or "container projection roots unavailable") end
                    for _, root in ipairs(selected) do roots[#roots + 1] = root end
                end
                local format, format_error = provider_projection.container(provider_home, source.format, roots)
                if not format then
                    evidence(db, attempt_id, "configuration.refused", format_error or "container projection refused")
                    return refused(format_error or "container projection refused")
                end
                source.format = format
            elseif provider_home and provider_home.private then
                local machine_home, machine_home_error = env.get("bee.env:machine_home")
                if type(machine_home) ~= "string" or machine_home_error then return refused("provider source home unavailable") end
                local projected_format, format_error = provider_projection.native(provider_home, source.format, machine_home, home_os)
                if not projected_format then
                    evidence(db, attempt_id, "configuration.refused", format_error or "provider configuration projection refused")
                    return refused(format_error or "provider configuration projection refused")
                end
                source.format = projected_format
            end
            local login_path = source.path
            if not login_path then return refused("file login path unavailable") end
            local protected: {string} = {login_path}
            local login_file = source.format.file
            if not login_file then return refused("file login format unavailable") end
            -- A composed base holds the person's own configuration and enters
            -- only through configuration admission; the login carries only
            -- an empty base.
            local initializers: {formats.Initializer} = {}
            for _, item in ipairs(login_file.initialize) do
                if item.content == "" or not composed[item.path] then initializers[#initializers + 1] = item end
            end
            login_file.initialize = initializers
            for _, item in ipairs(login_file.initialize) do
                if descriptor then
                    local invalid = effective_schema.check_config(descriptor, policy_data or {}, item.path, item.content, option_placement, request.preferences and request.preferences.options)
                    if invalid then return refused(invalid) end
                end
                protected[#protected + 1] = item.path
            end
            if configuration.overlaps(delivery.files, protected) then
                evidence(db, attempt_id, "configuration.refused", "configuration overlaps provider login state")
                return refused("configuration overlaps provider login state")
            end
            local login_value = {provider = source.source.provider, definition_id = source.source.definition_id,
                definition_revision = source.source.definition_revision, optional = source.source.optional, format = source.format}
            local replayed = false
            if retained_home then
                local session_ref = request.session_ref
                if not session_ref then return refused("file login session unavailable") end
                local replay_value, replay_error = homes.login_replayed(selected_home_path, login_value)
                if replay_value == nil then
                    evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": file login refused")
                    return refused(replay_error or "file login projection refused")
                end
                replayed = replay_value
                for _, item in ipairs(login_file.initialize) do
                    local expected: string? = nil
                    local binding_error: string? = nil
                    if replayed then
                        expected, binding_error = store.session_file_digest(db, request.owner_id, session_ref, item.path)
                        if not expected and not binding_error then binding_error = "retained configuration binding is missing" end
                    else
                        expected, binding_error = hash.sha256(item.content)
                        if expected then binding_error = store.bind_session_file(db, request.owner_id, session_ref, item.path, expected) end
                    end
                    if not expected or binding_error then
                        evidence(db, attempt_id, "configuration.refused", binding_error or "retained configuration binding")
                        return refused(binding_error or "retained configuration binding")
                    end
                    if replayed and descriptor then
                        local retained, read_error = homes.read_configuration(selected_home_path, item.path, expected)
                        if retained == nil then return refused(tostring(read_error or "Retained configuration unavailable") .. ". Open Agents and choose Setup to approve the current configuration file.") end
                        local invalid = effective_schema.check_config(descriptor, policy_data or {}, item.path, retained, option_placement, request.preferences and request.preferences.options)
                        if invalid then return refused(invalid) end
                    end
                    composition_bases[item.path] = expected
                end
            local _, login_error, retained_replay = homes.retain_login(selected_home_path, login_value, projected.value, created_parents)
                if login_error or retained_replay ~= replayed then
                    evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": file login refused")
                    return refused("file login projection refused")
                end
            else
                for _, item in ipairs(login_file.initialize) do
                    local expected, digest_error = hash.sha256(item.content)
                    if not expected or digest_error then return refused("provider setup digest failed") end
                    composition_bases[item.path] = expected
                end
                local _, login_error = homes.project_attempt_login(selected_home_path, login_value, projected.value, created_parents)
                if login_error then
                    evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": file login refused")
                    return refused("file login projection refused")
                end
                if projected.present and provider_home then
                    local declared_generation = projected.generation
                    for _, item in ipairs(provider_home.files) do
                        if item.path == source.path and item.kind == "login" and item.write_back then
                            if not projected.write_back or declared_generation < 1 then
                                return refused("provider token write-back metadata is invalid")
                            end
                            writebacks[#writebacks + 1] = {projection_id = projection_id, generation = declared_generation,
                                source_digest = projected.source_digest, path = item.path}
                        end
                    end
                end
            end
            file_projection = true
            evidence(db, attempt_id, "credential.materialized", "projection " .. projection_id .. " file login " .. (replayed and "retained" or (projected.present and "seeded" or "unseeded")))
        else
            if not projected.present then
                evidence(db, attempt_id, "credential.materialized", "projection " .. projection_id .. " optional environment absent")
            else
                local secret = projected.value
                if #secret == 0 or secret:find("[%z\r\n]") then
                    evidence(db, attempt_id, "credential.refused", "invalid environment projection")
                    return refused("invalid environment projection")
                end
                local gateway = request.gateway
                if environment[projected.destination] ~= nil or (gateway and (projected.destination == gateway.destination or projected.destination == gateway.hook_destination)) then
                    local conflict = "environment destination " .. projected.destination .. " is already assigned"
                    evidence(db, attempt_id, "credential.refused", "projection " .. projection_id .. ": " .. conflict)
                    return refused(conflict)
                end
                environment[projected.destination] = secret
                evidence(db, attempt_id, "credential.materialized", "projection " .. projection_id .. " into " .. projected.destination)
            end
        end
    end
    local arguments: {string} = {}
    for _, argument in ipairs(delivery.arguments) do arguments[#arguments + 1] = argument end
    -- The gateway token is minted at delivery for the binding this attempt
    -- holds under the attached carrier epoch. Bytes fill only the admitted
    -- environment and declared private configuration fields. The stored template
    -- and evidence retain no bytes.
    if request.gateway then
        local gateway = request.gateway
        if generation < 1 then
            evidence(db, attempt_id, "gateway.refused", "the attempt is not attached to a carrier")
            return refused("gateway binding: the attempt is not attached to a carrier")
        end
        local raw, call_error = funcs.call(resources.GATEWAY_MATERIALIZE, {attempt_id = attempt_id, carrier_epoch = generation, binding_id = expected_binding, materialization_key = materialization_key})
        local materialized: gateway_protocol.Materialization? = nil
        local materialization_error: string? = nil
        if call_error then
            materialization_error = tostring(call_error)
        else
            materialized, materialization_error = gateway_protocol.materialization_reply(raw,
                {attempt_id = attempt_id, carrier_epoch = generation, binding_id = expected_binding})
        end
        if not materialized then
            local code = materialization_error or "gateway returned no materialization"
            evidence(db, attempt_id, "gateway.refused", "materialize under carrier epoch " .. tostring(generation) .. ": " .. code)
            return refused("gateway binding: " .. code)
        end
        environment[gateway.destination] = materialized.token
        if gateway.hook_destination and materialized.hook_token then environment[gateway.hook_destination] = materialized.hook_token end
        gateway_binding = materialized.binding.binding_id
        evidence(db, attempt_id, "gateway.materialized", "binding " .. materialized.binding.binding_id .. " credential generation " .. tostring(materialized.generation) .. " under carrier epoch " .. tostring(generation) .. " into " .. gateway.destination .. "; driver configuration frozen at admission")
    end
    local initial_work_dir, initial_work_dir_error = launch_environment.resolve_work_dir(request, home_os)
    if not initial_work_dir then
        evidence(db, attempt_id, "workdir.failed", initial_work_dir_error or "working directory")
        return refused(initial_work_dir_error or "working directory")
    end
    local work_dir, sandbox_arguments, prepare_error = launch_environment.prepare_workdir_and_arguments(db, request, attempt_id, initial_work_dir)
    if not work_dir or not sandbox_arguments then
        evidence(db, attempt_id, "workdir.failed", prepare_error or "workdir preparation failed")
        return refused(prepare_error or "workdir preparation failed")
    end
    local trust_mapping: {[string]: unknown}? = nil
    local trusted_path: string? = nil
    local trust_written = false
    local isolated = request.launch.provider_home and request.launch.provider_home.private
    if isolated then
        local fields = descriptor and bounds.object(descriptor.options.fields)
        local field = fields and bounds.object(fields.folder_trust)
        local mapping = field and bounds.object(field.trust)
        if mapping and mapping.file then trust_mapping = mapping end
    end
    local selected = request.preferences
    local consent: grants.Grant? = nil
    if selected and isolated and not guest_home and selected.authority_grant_id then
        local parent, parent_error = grants.read(db, selected.authority_grant_id)
        if parent_error then return refused(parent_error) end
        local executor, executor_error = resources.executor()
        if not executor then return refused(executor_error or "Folder trust executor unavailable") end
        local physical, physical_error = paths.resolve(work_dir, executor)
        if not physical then return refused(physical_error or "Folder trust workdir unavailable") end
        if parent then
            local scoped, scope_error = profile_grants.folder(db, parent, physical, request.binding_ref)
            if scope_error then return refused(scope_error) end
            consent = scoped
        end
    end
    if consent then
        if guest_home then return refused("Folder trust requires a canonical native launch workdir") end
        local provider_home = request.launch.provider_home
        if not provider_home or not provider_home.private then return refused("Folder trust requires an isolated provider home") end
        local grant_id = consent.grant_id
        if not consent or consent.provenance.kind ~= "decision" or profile_grants.live(db, consent) then return refused("Folder trust requires active person consent") end
        local parameters = bounds.object(consent.scope.parameters)
        local approved = parameters and bounds.object(parameters.configuration)
        local provider = approved and bounds.object(approved.provider)
        local values = provider and (provider.schema_ref and bounds.object(provider.values) or profile_values.flatten(provider))
        if not approved or approved.driver_binding_ref ~= request.binding_ref or not values or values.folder_trust ~= "approved-workdir" then return refused("Folder trust is outside recorded person consent") end
        if not descriptor then return refused(descriptor_error or "Folder trust schema unavailable") end
        local fields = bounds.object(descriptor.options.fields)
        local field = fields and bounds.object(fields.folder_trust)
        local mapping = field and bounds.object(field.trust)
        if not mapping or mapping.unsupported == true then return refused("Folder trust is unsupported by this driver") end
        local executor, executor_error = resources.executor()
        if not executor then return refused(executor_error or "Folder trust executor unavailable") end
        local roots, roots_error = launch_environment.admitted_roots(request, executor, false)
        if not roots then return refused(roots_error or "Folder trust roots unavailable") end
        local physical, trust_error = trust.admit(work_dir, roots, executor, mapping.repository_root == true, bounds.ids(mapping.project_config, true))
        if not physical then return refused(trust_error or "Folder trust scope refused") end
        trust_mapping, trusted_path, work_dir = mapping, physical, physical
        local lifetime_error = trust_lifetime.bind(db, attempt_id, assert(grant_id), selected_home_path, mapping)
        if lifetime_error then return refused(lifetime_error) end
        local flag = bounds.line(mapping.flag, 128)
        if flag then arguments[#arguments + 1] = flag; trust_written = true end
    end
    for _, file in ipairs(delivery.files) do
        local base: string? = nil
        if file.composition then
            local provider_home = request.launch.provider_home
            if not retained_home and (not provider_home or not provider_home.private) then
                local reason = "This profile needs a provider home for its configuration. Open Agents and choose a profile with a private or retained home."
                evidence(db, attempt_id, "configuration.refused", reason)
                return refused(reason)
            end
            local workspace = request.workspace_id
            if workspace and provider_home and not composition_bases[file.composition.base_path] then
                local raw, call_error = funcs.call("bee.credentials.binding:configuration_setup", {operation = "materialize",
                    workspace_id = workspace, attempt_id = attempt_id, provider = provider_home.provider, base_path = file.composition.base_path,
                    launch = {binding_ref = request.binding_ref, policy_ref = request.policy_ref, placement_profile_ref = request.placement_profile_ref,
                        options = request.preferences and request.preferences.options or {}}})
                if not owns_attempt() then return refused("The launch ended while configuration setup was waiting for approval.") end
                local reply = bounds.object(raw)
                local value = reply and bounds.object(reply.value)
                if call_error or not reply or reply.ok ~= true or not value or type(value.content) ~= "string" then
                    local fault = reply and bounds.object(reply.error)
                    local reason = tostring(call_error or (fault and fault.message) or "Open Agents and choose Setup to allow its configuration file.")
                    evidence(db, attempt_id, "configuration.refused", reason)
                    return refused(reason)
                end
                local source_path = bounds.text(value.source_path, 512)
                if not source_path then return refused("The approved configuration source file is unavailable. Choose Setup in Agents again.") end
                local selected_format: formats.Format = {schema_revision = formats.REVISION, environments = {}, file = {
                    path = "configuration-admission", content_format = "opaque", initialize = {
                        {path = file.composition.base_path, source_path = source_path, content = value.content, on_missing_login = true}}}}
                local projected_format: formats.Format? = nil
                local projection_error: string? = nil
                if guest_home then
                    local roots: {string} = {guest_home}
                    if request.placement_profile_ref then
                        local selected, roots_error = provider_projection.roots(request.placement_profile_ref)
                        if not selected then return refused(roots_error or "Container configuration roots are unavailable.") end
                        for _, root in ipairs(selected) do roots[#roots + 1] = root end
                    end
                    projected_format, projection_error = provider_projection.container(provider_home, selected_format, roots)
                elseif provider_home.private then
                    local machine_home, machine_error = env.get("bee.env:machine_home")
                    if type(machine_home) ~= "string" or machine_error then return refused("The configuration source home is unavailable.") end
                    projected_format, projection_error = provider_projection.native(provider_home, selected_format, machine_home, home_os)
                else
                    projected_format = selected_format
                end
                local projected_file = projected_format and projected_format.file
                if not projected_file or not projected_file.initialize[1] then return refused(projection_error or "The approved configuration could not be prepared for this agent.") end
                base = projected_file.initialize[1].content
            else
                local admitted_digest = composition_bases[file.composition.base_path]
                if not admitted_digest then
                    local reason = "Bee needs permission to use this profile's configuration file. Open Agents, choose Setup, then approve the request in Needs you."
                    evidence(db, attempt_id, "configuration.refused", reason)
                    return refused(reason)
                end
                local base_error: string? = nil
                base, base_error = homes.read_configuration(selected_home_path, file.composition.base_path, admitted_digest)
                if base == nil then
                    local reason = tostring(base_error) .. ". Open Agents and choose Setup to approve the current configuration file."
                    evidence(db, attempt_id, "configuration.refused", reason)
                    return refused(reason)
                end
            end
        end
        if descriptor and base ~= nil and file.composition then
            local invalid = effective_schema.check_config(descriptor, policy_data or {}, file.composition.base_path, base, option_placement, request.preferences and request.preferences.options)
            if invalid then return refused(invalid) end
        end
        local content, content_error = configuration.render(file, environment, request.gateway, base)
        if not content then
            evidence(db, attempt_id, "configuration.refused", content_error or "configuration")
            return refused(content_error or "configuration")
        end
        if file.secret_fields then
            local privacy_error = homes.check_private_root()
            if privacy_error then return refused(privacy_error) end
        end
        if trust_mapping and trust_mapping.file == file.path then
            local trusted, trust_error = trust.render(trust_mapping, trusted_path, content)
            if not trusted then return refused(trust_error or "Trust configuration refused") end
            content = trusted
            trust_written = true
        end
        if not owns_attempt() then
            return refused("attempt no longer owns configuration materialization")
        end
        local written: string? = nil
        local write_error: string? = nil
        local published_uncertain: boolean? = nil
        if trusted_path and trust_mapping and trust_mapping.file == file.path then
            written, write_error, published_uncertain = trust_lifetime.publish(db, attempt_id, content, created_parents)
        elseif retained_home then
            written, write_error, published_uncertain = homes.publish_configuration(selected_home_path, file.path, content, created_parents, file.composition ~= nil)
        else
            written, write_error = homes.write_protected(selected_home_path, file.path, content, created_parents)
        end
        if not written then
            evidence(db, attempt_id, published_uncertain and "configuration.uncertain" or "configuration.refused", tostring(write_error))
            return refused(write_error or "configuration")
        end
        evidence(db, attempt_id, "configuration.materialized", file.revision .. " " .. file.path .. " digest " .. file.digest .. (retained_home and " published" or " created"))
    end
    if trust_mapping and trust_mapping.file and not trust_written then
        local path = bounds.subpath(trust_mapping.file)
        local content, trust_error = trust.render(trust_mapping, trusted_path, nil)
        if not path or not content then return refused(trust_error or "Trust configuration path unavailable") end
        if not owns_attempt() then return refused("attempt no longer owns configuration materialization") end
        local written: string? = nil
        local write_error: string? = nil
        if trusted_path then written, write_error = trust_lifetime.publish(db, attempt_id, content, created_parents)
        else written, write_error = homes.publish_configuration(selected_home_path, path, content, created_parents, true) end
        if not written then return refused(write_error or "Trust configuration publication refused") end
    end
    if trusted_path and selected and selected.authority_grant_id then
        local consent = grants.read(db, selected.authority_grant_id)
        if not owns_attempt() or not consent or profile_grants.live(db, consent) then
            local clear_error = trust_lifetime.finish(db, attempt_id)
            return refused(clear_error or "Folder trust consent ended during materialization")
        end
    end
    local provider_home = request.launch.provider_home
    if retained_home and not guest_home and provider_home and provider_home.private and provider_home.provider == "agy" then
        if request.account_ref then
            local executor, executor_error = resources.executor()
            if not executor then return refused(executor_error or "placement executor unavailable for account attachment") end
            local attach_error = accounts.attach("agy", request.account_ref, home_os, executor)
            if attach_error then
                evidence(db, attempt_id, "session.account_failed", attach_error)
                return refused(attach_error)
            end
            evidence(db, attempt_id, "session.account_attached", "agy account " .. request.account_ref)
        end
        if request.resume_ref then
            local adopted, adopt_error = accounts.adopt_conversation("agy", request.account_ref, selected_home_path, request.resume_ref)
            if not adopted then
                evidence(db, attempt_id, "session.conversation_failed", adopt_error or "conversation adoption failed")
                return refused(adopt_error or "conversation adoption failed")
            end
            if adopted.adopted then
                evidence(db, attempt_id, "session.conversation_adopted", "agy conversation " .. request.resume_ref .. " (" .. tostring(adopted.files) .. " files)")
            elseif adopted.retained then
                evidence(db, attempt_id, "session.conversation_retained", "agy conversation " .. request.resume_ref)
            end
        end
    elseif request.account_ref then
        return refused("named accounts are supported only for native isolated agy sessions")
    end
    for _, argument in ipairs(sandbox_arguments) do arguments[#arguments + 1] = argument end
    for _, argument in ipairs(request.launch.argv) do arguments[#arguments + 1] = argument end
    return {environment = environment, working_directory = work_dir, arguments = arguments,
        home_path = selected_home_path, writebacks = writebacks}, nil, gateway_binding
end
return M

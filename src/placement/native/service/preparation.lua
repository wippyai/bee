-- MIT. Records one attempt from the spec its launch resolved: the grants,
-- projections and gateway binding it holds, what this runtime can promise,
-- and the driver configuration rendered for its home. Only the entry that
-- starts an agent calls it; every later step names the attempt.
local configuration_types = require("configuration_types")
local funcs = require("funcs")
local bounds = require("bounds")
local types = require("types")
local store = require("store")
local resources = require("resources")
local capability = require("capability")
local homes = require("homes")
local placement_resolver = require("placement_resolver")
local configuration_protocol = require("configuration")
local launch_checks = require("launch_checks")
local launch_environment = require("launch_environment")
local gateway_protocol = require("gateway_protocol")
local service_reply = require("service_reply")
local credential_protocol = require("credential_protocol")
local attempt_grants = require("attempt_grants")
local identity = require("identity")
local demand = require("demand")
local M = {}
-- A local placement renders its delivery with its own home directory and, when
-- the host selects a hook command, with that command as it exists inside the
-- placement.
type LocalPreparation = {binding: string, host_json: string, home_directory: string, hook_command: string?, capability: types.Capability, exit_observation: types.ExitObservation, stdin_close: boolean}
type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown}
local function fail(code: string, message: string): Reply
    return {ok = false, error = {code = code, message = message}, value = nil}
end
local function succeed(value: unknown): Reply
    return {ok = true, error = nil, value = value}
end
local decode_reply = service_reply.decode
local actor = identity.actor

local function transition(attempt_id: string, update: store.Update): Reply
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local result = store.transition(db, attempt_id, update)
    db:release()
    if not result.ok then return fail(result.code or "STORAGE", result.message or "transition failed") end
    return succeed(result.attempt)
end
-- Checks one credential projection's bindings without bytes. File logins are
-- meaningful only in a caller-selected retained home: an attempt home would
-- discard them on cleanup.
local function check_projection(request: types.Spec, projection_id: string): (Reply?, string?, boolean?, string?, string?)
    local raw, call_error = funcs.call(resources.CREDENTIAL_CHECK, {projection_id = projection_id, subject = request.owner_id, audience = request.owner_id, attempt_id = request.attempt_id})
    if call_error then return fail("UNAVAILABLE", "credential broker did not answer for projection " .. projection_id .. ": " .. tostring(call_error)), nil end
    local reply, reply_error = decode_reply(raw)
    if not reply then return fail("UNAVAILABLE", "credential broker returned an invalid reply for projection " .. projection_id .. ": " .. tostring(reply_error)), nil end
    if reply.ok == false then return fail(reply.error.code, "projection " .. projection_id .. ": " .. reply.error.code), nil end
    local projection, projection_error = credential_protocol.checked_projection(reply.value, projection_id)
    if not projection then
        return fail("DENIED", "projection " .. projection_id .. " has invalid metadata: " .. tostring(projection_error)), nil
    end
    if projection.subject ~= request.owner_id or projection.audience ~= request.owner_id or projection.attempt_id ~= request.attempt_id
        or projection.profile_id ~= request.profile_id or projection.profile_digest ~= request.profile_digest
        or projection.binding_digest ~= request.binding_digest then
        return fail("DENIED", "projection " .. projection_id .. " belongs to another launch"), nil
    end
    if projection.projection_kind == "environment" then return nil, "environment" end
    local provider_home = request.launch.provider_home
    local private_home = provider_home ~= nil and provider_home.private == true
    if (not request.session_ref or not request.launch.home_ref) and not private_home then
        return fail("DENIED", "file credential projections require a selected retained or declared private provider home"), nil
    end
    local source, source_error = homes.decode_login_source({provider = projection.provider,
        definition_id = projection.definition_id, definition_revision = projection.definition_revision, format = projection.format})
    local destination_name = source and source.path:match("[^/]+$") or nil
    if not source or not destination_name or projection.destination ~= destination_name then
        return fail("DENIED", "projection " .. projection_id .. " has invalid file login metadata"), nil
    end
    if provider_home and provider_home.provider ~= source.source.provider then
        return fail("DENIED", "file credential provider differs from the driver provider home"), nil
    end
    return nil, "file", projection.source_present == true, source.source.provider, source.path
end
-- Checks the gateway binding an attempt holds under its attached carrier
-- epoch; bindings, never bytes.
local function check_gateway(row: store.Row, request: types.Spec): Reply?
    local carrier_epoch = bounds.count(row.attachment_generation)
    if not carrier_epoch then return fail("STORAGE", "attempt attachment generation is corrupt") end
    if carrier_epoch < 1 then return fail("DENIED", "gateway binding: the attempt is not attached to a carrier") end
    local raw, call_error = funcs.call(resources.GATEWAY_CHECK, {attempt_id = request.attempt_id, carrier_epoch = carrier_epoch})
    if call_error then return fail("UNAVAILABLE", "the gateway did not answer for attempt " .. request.attempt_id .. ": " .. tostring(call_error)) end
    local reply, reply_error = decode_reply(raw)
    if not reply then return fail("UNAVAILABLE", "the gateway returned an invalid reply for attempt " .. request.attempt_id .. ": " .. tostring(reply_error)) end
    if reply.ok == false then return fail(reply.error.code, "gateway binding: " .. reply.error.message) end
    local checked, checked_error = gateway_protocol.checked_binding(reply.value)
    if not checked then return fail("UNAVAILABLE", "gateway returned invalid binding metadata: " .. tostring(checked_error)) end
    if not checked.valid then return fail("DENIED", "gateway binding: " .. tostring(checked.reason or "binding is invalid")) end
    return nil
end
-- Rechecks every recorded grant, projection and gateway binding of an
-- attempt; nil means all still hold. The second value names what failed.
function M.check_grants(row: store.Row, request: types.Spec): (Reply?, string?)
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store"), "grant" end
    for _, held in ipairs({request.resources, request.profile_grants}) do
        for _, folder in ipairs(held) do
            local _, refused = attempt_grants.check(db, request.attempt_id, folder.grant_ref)
            if refused then db:release(); return fail("DENIED", "folder " .. folder.name .. ": " .. refused), "grant" end
        end
    end
    db:release()
    local file_projection = false
    for _, projection_id in ipairs(request.projections) do
        local refused, kind = check_projection(request, projection_id)
        if refused then return refused, "credential" end
        if kind == "file" then
            if file_projection then return fail("DENIED", "only one file credential projection may select a retained home"), "credential" end
            file_projection = true
        end
    end
    if request.gateway then
        local refused = check_gateway(row, request)
        if refused then return refused, "gateway" end
    end
    return nil, nil
end
-- Authorizes one concrete execution path after its recorded grants have been
-- rechecked.  Both the ordinary runner and the native window use this seam;
-- callers never supply a gateway materialization key as authority.
function M.authorize_materialization(attempt: types.Attempt, row: store.Row, request: types.Spec, gateway_binding: string?): (string?, Reply?)
    local refused, subject = M.check_grants(row, request)
    if refused then
        transition(attempt.attempt_id, {change = "note", evidence = {kind = tostring(subject) .. ".refused", detail = "at start: " .. tostring(refused.error and refused.error.code) .. ": " .. tostring(refused.error and refused.error.message)}})
        return nil, refused
    end
    -- Materialization is authorized here, for this start, with a one-time
    -- key the execution owner alone receives. The carrier-recorded binding
    -- must be the one the attempt holds under its attached carrier epoch.
    if not request.gateway then return nil, nil end
    if not gateway_binding then return nil, fail("INVALID", "gateway_binding is required for a launch with a gateway binding") end
    local carrier_epoch = bounds.integer(row.attachment_generation) or 0
    local raw, call_error = funcs.call(resources.GATEWAY_AUTHORIZE, {attempt_id = attempt.attempt_id, carrier_epoch = carrier_epoch, binding_id = gateway_binding, ttl_ms = 600000})
    local reply = type(raw) == "table" and raw or nil
    if call_error or not reply or reply.ok ~= true then
        local reply_error = reply and bounds.object(reply.error)
        local fault_code = reply_error and type(reply_error.code) == "string" and reply_error.code or "UNAVAILABLE"
        local fault_message = reply_error and type(reply_error.message) == "string" and reply_error.message or tostring(call_error or "no answer")
        transition(attempt.attempt_id, {change = "note", evidence = {kind = "gateway.refused", detail = "materialization authorization: " .. fault_code .. ": " .. fault_message}})
        return nil, fail(fault_code, "gateway materialization authorization: " .. fault_message)
    end
    local materialization_key = bounds.id((bounds.object(reply.value) or {}).materialization_key)
    if not materialization_key then
        transition(attempt.attempt_id, {change = "note", evidence = {kind = "gateway.refused", detail = "materialization authorization returned no key"}})
        return nil, fail("UNAVAILABLE", "gateway materialization authorization returned no key")
    end
    return materialization_key, nil
end
local function configured_home(request: types.Spec): (string?, string?)
    local path: string? = nil
    if request.launch.home_ref and request.session_ref then
        local key, err = homes.session_key(request.owner_id, request.session_ref)
        if not key then return nil, err end
        path = "/" .. homes.SESSIONS .. "/" .. key .. "/home"
    else
        local key, err = homes.attempt_key(request.owner_id, request.attempt_id)
        if not key then return nil, err end
        path = "/" .. homes.ATTEMPTS .. "/" .. key .. "/home"
    end
    return homes.os_path(path)
end
-- render_input is the driver's configuration call with what only placement
-- knows of this attempt: its private home and, inside a container, the hook
-- command that exists there. The spec keeps the host's inputs unchanged.
function M.render_input(request: types.Spec, home_directory: string, context: LocalPreparation?): (configuration_types.Request?, string?)
    local fixed = request.configuration.request
    local host_gateway = fixed.gateway
    local gateway: configuration_types.GatewayInput? = host_gateway
    if host_gateway and host_gateway.hook_command and context then
        if not context.hook_command then return nil, "the placement offers no hook command inside its environment" end
        gateway = {endpoint = host_gateway.endpoint, action_id = host_gateway.action_id, tools = host_gateway.tools, hooks = host_gateway.hooks, token_environment = host_gateway.token_environment,
            hook_token_environment = host_gateway.hook_token_environment, hook_command = context.hook_command}
    end
    local provider_home = request.launch.provider_home
    return {placement = fixed.placement, option_provenance = fixed.option_provenance, option_values = fixed.option_values, context = fixed.context, instructions = fixed.instructions,
        instruction_builder = fixed.instruction_builder, provider_ref = fixed.provider_ref, provider = fixed.provider, fixture = fixed.fixture, gateway = gateway,
        private_home = context ~= nil or (provider_home ~= nil and provider_home.private == true), home_directory = home_directory, attempt_id = request.attempt_id}, nil
end
-- record writes the attempt of one spec, after refusing what its grants or
-- this runtime cannot support. The same key and digest answer with the
-- recorded attempt. One that waits for a window is watched from here on, so
-- it ends when that window goes without starting it.
function M.record(spec: types.Spec, digest: string, context: LocalPreparation?, starter: string?): Reply
    if spec.placement_binding.binding_id ~= (context and context.binding or placement_resolver.DEFAULT) then
        return fail("DENIED", "native placement cannot prepare a non-native placement binding")
    end
    if spec.owner_id ~= actor() then return fail("FORBIDDEN", "owner_id is not the caller") end
    local environment_conflict = launch_checks.environment_conflict(spec)
    if environment_conflict then return fail("INVALID", environment_conflict) end
    -- A declared host file is available only from the inherited user home.
    -- Refuse the launch before intent when it is absent, rather than letting
    -- the executable start and fail. Existence only; contents are never read.
    local missing_file = launch_checks.required_file_missing(spec)
    if missing_file then return fail("DENIED", missing_file) end
    local home_directory, home_error = configured_home(spec)
    if context then home_directory, home_error = context.home_directory, nil end
    if not home_directory then return fail("UNAVAILABLE", home_error or "configuration home unavailable") end
    local file_projection = false
    local projected_login_path: string? = nil
    for _, projection_id in ipairs(spec.projections) do
        local refused, kind, present, provider, path = check_projection(spec, projection_id)
        if refused then return refused end
        if kind == "file" then
            if file_projection then return fail("DENIED", "only one file credential projection may select a retained home") end
            file_projection = true
            if present and spec.launch.login and provider == spec.launch.login.provider and path then
                projected_login_path = home_directory .. "/" .. path
            end
        end
    end
    spec.notice = launch_checks.prepare_login_notice(spec, home_directory, projected_login_path)
    local measured: capability.Measurement
    if context then measured = {capability = context.capability, exit_observation = context.exit_observation, stdin_close = context.stdin_close, detail = "host-admitted Docker profile"}
    else measured = capability.measure() end
    if not types.satisfies(measured.capability, spec.required_cleanup) then
        return fail("UNSUPPORTED_CAPABILITY", "this runtime offers " .. measured.capability .. " (" .. measured.detail .. "); the launch requires " .. spec.required_cleanup)
    end
    if not types.observes(measured.exit_observation, spec.required_exit_observation) then
        return fail("UNSUPPORTED_CAPABILITY", "this runtime observes exit " .. measured.exit_observation .. "; the launch requires " .. spec.required_exit_observation)
    end
    if spec.launch.stdin_eof == true and not measured.stdin_close then
        return fail("UNSUPPORTED_CAPABILITY", "this runtime cannot close a child's stdin; the launch reads its input until end of file")
    end
    local folder_code, folder_error = launch_environment.record_folders(spec)
    if folder_code then return fail(folder_code, folder_error or "a folder was refused") end
    local input, input_error = M.render_input(spec, home_directory, context)
    if not input then return fail("DENIED", input_error or "configuration inputs unavailable") end
    local delivery, delivery_error = configuration_protocol.call(spec.binding_ref, spec.configuration.target, input)
    if not delivery then return fail("DENIED", delivery_error and tostring(delivery_error) or "configuration rendering failed") end
    delivery.git_writable_roots = spec.configuration.writable_roots
    spec.delivery = delivery
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local tx = db:begin()
    if not tx then db:release(); return fail("STORAGE", "begin attempt") end
    local result = store.intend(tx, spec, digest, {kind = context and "docker" or "native", capability = measured.capability,
        exit_observation = measured.exit_observation, host_json = context and context.host_json or nil, starter = spec.mode == "window" and starter or nil})
    local code, refusal = result.code, result.message
    if result.ok and not result.replayed then code, refusal = attempt_grants.write(tx, spec) end
    local committed = not code and tx:commit() == true
    if not committed then tx:rollback() end
    db:release()
    if code or not committed then return fail(code or "STORAGE", refusal or "record attempt") end
    if starter and spec.mode == "window" then demand.wake(resources.SWEEPER) end
    return succeed(result.attempt)
end
M.fail = fail
M.succeed = succeed
M.decode_reply = decode_reply
M.actor = actor
M.transition = transition
M.configured_home = configured_home
return M

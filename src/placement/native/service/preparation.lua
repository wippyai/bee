-- MIT. Records one attempt from its spec: the grants, projections and gateway
-- binding it holds, what this runtime can promise, and the driver
-- configuration rendered for its home.
local configuration_types = require("configuration_types")
local funcs = require("funcs")
local security = require("security")
local json = require("json")
local bounds = require("bounds")
local types = require("types")
local store = require("store")
local spec_codec = require("spec")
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
local resource_resolution = require("resource_resolution")
local identity = require("identity")
local M = {}
-- A local placement renders its delivery with its own home directory and, when
-- the host selects a hook command, with that command as it exists inside the
-- placement.
type LocalPreparation = {binding: string, kind: string, spec_json: string, home_directory: string, hook_command: string?, capability: types.Capability, exit_observation: types.ExitObservation, stdin_close: boolean}
type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown}
type Access = "read" | "write"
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
type Resolved = {grant_id: string, root_ref: string, root_digest: string, subpath: string, access: Access, association_revision: integer, expires_at: string}
-- Resolves one grant through the resource authority for the owner this
-- placement admitted; the reply's own code is the refusal.
local function resolve_grant(request: types.Spec, grant: types.ResourceGrant): (Resolved?, Reply?)
    local raw, call_error = funcs.call(resources.RESOLVE, {grant_id = grant.grant_ref, subject = request.owner_id, audience = request.owner_id, attempt_id = request.attempt_id})
    if call_error then return nil, fail("UNAVAILABLE", "resource authority did not answer for grant " .. grant.grant_ref .. ": " .. tostring(call_error)) end
    local reply, reply_error = decode_reply(raw)
    if not reply then return nil, fail("UNAVAILABLE", "resource authority returned an invalid reply for grant " .. grant.grant_ref .. ": " .. tostring(reply_error)) end
    if reply.ok == false then return nil, fail(reply.error.code, "grant " .. grant.grant_ref .. ": " .. reply.error.message) end
    local resolved, decode_error = resource_resolution.decode(reply.value)
    if not resolved then return nil, fail("UNAVAILABLE", "resource authority returned an invalid grant " .. grant.grant_ref .. ": " .. tostring(decode_error)) end
    if resolved.grant_id ~= grant.grant_ref then return nil, fail("UNAVAILABLE", "resource authority returned another grant for " .. grant.grant_ref) end
    if grant.access == "write" and resolved.access ~= "write" then return nil, fail("FORBIDDEN", "grant " .. grant.grant_ref .. " allows " .. resolved.access .. " only") end
    return {grant_id = resolved.grant_id, root_ref = resolved.root_ref, root_digest = resolved.root_digest, subpath = resolved.subpath,
        access = grant.access, association_revision = resolved.association_revision, expires_at = resolved.expires_at}, nil
end
-- In granted mode every grant is resolved and the caller's concrete root
-- is replaced by the authority's; in host_configured mode the caller's root
-- is checked against the host list. The host selects the mode.
local function admit_resources(request: types.Spec): ({Resolved}?, Reply?)
    local mode, mode_error, mode_code = resources.resource_mode()
    if not mode then return nil, fail(mode_code or "UNAVAILABLE", "resource mode is unavailable: " .. tostring(mode_error)) end
    local resolved_list: {Resolved} = {}
    if mode == "granted" then
        for _, grant in ipairs(request.resources) do
            local resolved, refused = resolve_grant(request, grant)
            if not resolved then return nil, refused end
            grant.root_ref = resolved.root_ref
            grant.subpath = resolved.subpath
            resolved_list[#resolved_list + 1] = resolved
        end
        return resolved_list, nil
    end
    local roots, roots_error = resources.admitted_roots()
    if not roots then return nil, fail("STORAGE", roots_error or "admitted roots") end
    for _, grant in ipairs(request.resources) do
        local admitted = roots[grant.root_ref]
        if not admitted then return nil, fail("FORBIDDEN", "resource root " .. grant.root_ref .. " is not admitted on this host") end
        if grant.access == "write" and admitted ~= "write" then return nil, fail("FORBIDDEN", "resource root " .. grant.root_ref .. " is admitted read-only on this host") end
        local _, directory_error = resources.directory(grant.root_ref)
        if directory_error then return nil, fail("INVALID", directory_error) end
    end
    return resolved_list, nil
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
    local mode, mode_error, mode_code = resources.resource_mode()
    if not mode then return fail(mode_code or "UNAVAILABLE", "resource mode is unavailable: " .. tostring(mode_error)), "grant" end
    if mode == "granted" then
        for _, grant in ipairs(request.resources) do
            local _, refused = resolve_grant(request, grant)
            if refused then return refused, "grant" end
        end
    end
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
        transition(attempt.attempt_id, {evidence = {kind = tostring(subject) .. ".refused", detail = "at start: " .. tostring(refused.error and refused.error.code) .. ": " .. tostring(refused.error and refused.error.message)}})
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
        transition(attempt.attempt_id, {evidence = {kind = "gateway.refused", detail = "materialization authorization: " .. fault_code .. ": " .. fault_message}})
        return nil, fail(fault_code, "gateway materialization authorization: " .. fault_message)
    end
    local materialization_key = bounds.id((bounds.object(reply.value) or {}).materialization_key)
    if not materialization_key then
        transition(attempt.attempt_id, {evidence = {kind = "gateway.refused", detail = "materialization authorization returned no key"}})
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
-- A spec says everything the child may do, so only the launch owner, which
-- resolved it under the host's policy, may record one; holding the right to
-- call this method is not enough.
M.PREPARE = "bee.placement.attempt.prepare"
function M.may_prepare(request: types.Spec): Reply?
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    if caller ~= request.owner_id then return fail("FORBIDDEN", "owner_id is not the caller") end
    if not security.can(M.PREPARE, request.placement_binding_ref) then return fail("FORBIDDEN", "only a launch prepares an attempt") end
    return nil
end
-- prepare records the intent of one spec for its authenticated owner, after
-- refusing what its grants or this runtime cannot support. The same key and
-- digest answer with the recorded attempt.
function M.prepare(request: types.Spec, context: LocalPreparation?): Reply
    if request.placement_binding_ref ~= (context and context.binding or placement_resolver.DEFAULT) then
        return fail("DENIED", "native placement cannot prepare a non-native placement binding")
    end
    local denied = M.may_prepare(request)
    if denied then return denied end
    local environment_conflict = launch_checks.environment_conflict(request)
    if environment_conflict then return fail("INVALID", environment_conflict) end
    -- A declared host file is available only from the inherited user home.
    -- Refuse the launch before intent when it is absent, rather than letting
    -- the executable start and fail. Existence only; contents are never read.
    local missing_file = launch_checks.required_file_missing(request)
    if missing_file then return fail("DENIED", missing_file) end
    local digest, digest_error = spec_codec.digest(request)
    if not digest then return fail("INVALID", digest_error or "launch spec is not measurable") end
    local home_directory, home_error = configured_home(request)
    if context then home_directory, home_error = context.home_directory, nil end
    if not home_directory then return fail("UNAVAILABLE", home_error or "configuration home unavailable") end
    local resolved_grants, resources_refused = admit_resources(request)
    if not resolved_grants then return resources_refused end
    local file_projection = false
    local projected_login_path: string? = nil
    for _, projection_id in ipairs(request.projections) do
        local refused, kind, present, provider, path = check_projection(request, projection_id)
        if refused then return refused end
        if kind == "file" then
            if file_projection then return fail("DENIED", "only one file credential projection may select a retained home") end
            file_projection = true
            if present and request.launch.login and provider == request.launch.login.provider and path then
                projected_login_path = home_directory .. "/" .. path
            end
        end
    end
    local login_notice = launch_checks.prepare_login_notice(request, home_directory, projected_login_path)
    local measured: capability.Measurement
    if context then measured = {capability = context.capability, exit_observation = context.exit_observation, stdin_close = context.stdin_close, detail = "host-admitted Docker profile"}
    else measured = capability.measure() end
    if not types.satisfies(measured.capability, request.required_cleanup) then
        return fail("UNSUPPORTED_CAPABILITY", "this runtime offers " .. measured.capability .. " (" .. measured.detail .. "); the launch requires " .. request.required_cleanup)
    end
    if not types.observes(measured.exit_observation, request.required_exit_observation) then
        return fail("UNSUPPORTED_CAPABILITY", "this runtime observes exit " .. measured.exit_observation .. "; the launch requires " .. request.required_exit_observation)
    end
    if request.launch.stdin_eof == true and not measured.stdin_close then
        return fail("UNSUPPORTED_CAPABILITY", "this runtime cannot close a child's stdin; the launch reads its input until end of file")
    end
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local existing, existing_error = store.by_key(db, request.owner_id, request.idempotency_key)
    if existing_error then
        db:release()
        return fail("STORAGE", existing_error)
    end
    if existing then
        if existing.request_digest ~= digest then
            db:release()
            return fail("CONFLICT", "idempotency key reused with a different request")
        end
        local attempt, attempt_error = store.attempt(db, tostring(existing.attempt_id))
        db:release()
        if attempt_error or not attempt then return fail("STORAGE", attempt_error or "attempt row is corrupt") end
        attempt.notice = login_notice
        return succeed(attempt)
    end
    local folder_error = launch_environment.record_folders(request)
    if folder_error then db:release(); return fail("DENIED", folder_error) end
    local input, input_error = M.render_input(request, home_directory, context)
    if not input then db:release(); return fail("DENIED", input_error or "configuration inputs unavailable") end
    local delivery, delivery_error = configuration_protocol.call(request.binding_ref, request.configuration.target, input)
    if not delivery then db:release(); return fail("DENIED", delivery_error and tostring(delivery_error) or "configuration rendering failed") end
    delivery.git_writable_roots = request.configuration.writable_roots
    request.delivery = delivery
    local grants_json: string? = #resolved_grants > 0 and json.encode(resolved_grants) or nil
    local placement: store.Placement? = context and {kind = context.kind, spec_json = context.spec_json} or nil
    local result = store.intend(db, request, digest, {capability = measured.capability, exit_observation = measured.exit_observation}, grants_json, placement)
    db:release()
    if not result.ok then return fail(result.code or "STORAGE", result.message or "record intent") end
    if result.attempt then result.attempt.notice = login_notice end
    return succeed(result.attempt)
end
M.fail = fail
M.succeed = succeed
M.decode_reply = decode_reply
M.actor = actor
M.transition = transition
M.configured_home = configured_home
return M

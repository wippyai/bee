-- MIT. Records one attempt from the spec its launch resolved: the grants,
-- credentials and gateway binding it holds, what this runtime can promise,
-- and the driver configuration rendered for its home. Only the entry that
-- starts an agent calls it; every later step names the attempt.
local configuration_types = require("configuration_types")
local funcs = require("funcs")
local bounds = require("bounds")
local spec_codec = require("spec")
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
local lifecycle = require("lifecycle")
local sql = require("sql")
local transaction = require("transaction")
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
-- file_secret finds the login file an attempt was given. One is meaningful
-- only in a home its agent keeps for itself, and only for the provider that
-- home belongs to.
local function file_secret(spec: types.Spec): (credential_protocol.Secret?, string?)
    local found: credential_protocol.Secret? = nil
    local home = spec.launch.provider_home
    for _, secret in ipairs(spec.secrets) do
        if secret.form == "file" then
            if found then return nil, "only one login file may select a retained home" end
            if (not spec.session_ref or not spec.launch.home_ref) and not (home and home.private) then
                return nil, "a login file requires a selected retained or declared private provider home"
            end
            if home and home.provider ~= secret.provider then return nil, "login file provider differs from the driver provider home" end
            found = secret
        end
    end
    return found, nil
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
-- Rechecks every recorded grant, credential and gateway binding of an
-- attempt; nil means all still hold. The second value names what failed.
function M.check_grants(row: store.Row, request: types.Spec): (Reply?, string?)
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store"), "grant" end
    for _, held in ipairs(spec_codec.held(request)) do
        local _, refused = attempt_grants.check(db, request.attempt_id, held.grant_id)
        if refused then db:release(); return fail("DENIED", "folder " .. held.place.name .. ": " .. refused), "grant" end
    end
    db:release()
    if #request.secrets > 0 then
        local raw, call_error = funcs.call(resources.CREDENTIAL_CHECK, {attempt_id = request.attempt_id})
        local reply, reply_error = decode_reply(raw)
        if call_error or not reply then return fail("UNAVAILABLE", "the credential broker did not answer for attempt " .. request.attempt_id .. ": " .. tostring(call_error or reply_error)), "credential" end
        if reply.ok == false then return fail(reply.error.code, reply.error.message), "credential" end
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
    local fixed = request.configuration and request.configuration.request
    if not fixed then return nil, "the launch resolved no driver configuration" end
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
-- entry is what the thread keeps of the attempt: the action it works on and
-- the plan it runs. Opening a window is an action even with no first message.
local function entry(spec: types.Spec): lifecycle.Entry
    local grants: {string} = {}
    for _, held in ipairs(spec_codec.held(spec)) do if not held.file then grants[#grants + 1] = held.grant_id end end
    local text = spec.brief == "" and spec.mode == "window" and "Open " .. spec.driver_title .. " window" or spec.brief
    return {thread_id = spec.thread_id, action_id = spec.action_id, attempt_id = spec.attempt_id, previous = spec.previous_attempt_id,
        admitted = {request_id = "launch:" .. spec.attempt_id, principal_id = spec.owner_id, binding_ref = spec.binding_ref, binding_digest = spec.binding_digest,
            grant_refs = grants, budget_ref = spec.rules.policy_ref, input = {text = text}, parent_action_id = spec.parent_action_id},
        prepared = {binding_ref = spec.binding_ref, binding_digest = spec.binding_digest, profile_id = spec.profile_id, profile_digest = spec.profile_digest,
            placement_binding = spec.placement_binding.binding_id, placement_binding_digest = spec.placement_binding.binding_digest,
            placement_attempt_id = spec.attempt_id, plan_digest = spec.plan_digest}}
end
-- recorded is what the caller already started under one key; nothing when the
-- key is new. A key names one request.
function M.recorded(key: string, digest: string): (types.Spec?, Reply?)
    local owner = actor()
    if not owner then return nil, fail("UNAUTHENTICATED", "no actor") end
    local db, open_error = store.open()
    if not db then return nil, fail("STORAGE", open_error or "open placement store") end
    local row, row_error = store.by_key(db, owner, key)
    db:release()
    if row_error then return nil, fail("STORAGE", row_error) end
    if not row then return nil, nil end
    if row.request_digest ~= digest then return nil, fail("CONFLICT", "request " .. key .. " was already used to start something else") end
    local spec, spec_error = store.spec(row)
    if not spec then return nil, fail("STORAGE", spec_error or "attempt spec unreadable") end
    return spec, nil
end
-- record writes the attempt of one spec, after refusing what its grants or
-- this runtime cannot support. The same key and digest answer with the
-- recorded attempt. The thread records the attempt in the same transaction.
function M.record(spec: types.Spec, digest: string, context: LocalPreparation?): Reply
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
    local login, login_error = file_secret(spec)
    if login_error then return fail("DENIED", login_error) end
    local projected_login_path: string? = nil
    if login and login.present and login.path and spec.launch.login and login.provider == spec.launch.login.provider then
        projected_login_path = home_directory .. "/" .. login.path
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
    local configured = spec.configuration
    local input, input_error = M.render_input(spec, home_directory, context)
    if not input or not configured then return fail("DENIED", input_error or "configuration inputs unavailable") end
    local delivery, delivery_error = configuration_protocol.call(spec.binding_ref, configured.target, input)
    if not delivery then return fail("DENIED", delivery_error and tostring(delivery_error) or "configuration rendering failed") end
    delivery.git_writable_roots = configured.writable_roots
    spec.delivery = delivery
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local placed: store.Placed = {kind = context and "docker" or "native", capability = measured.capability, exit_observation = measured.exit_observation,
        host_json = context and context.host_json or nil}
    local recorded = transaction.release(db, "placement", transaction.write(db, "attempt", function(tx: sql.Transaction): transaction.Result
        -- Another start under the same key may have won since the caller looked.
        local existing, existing_error = store.by_key(tx, spec.owner_id, spec.idempotency_key)
        if existing_error then return transaction.failure("STORAGE", existing_error) end
        if existing then
            if existing.request_digest ~= digest then return transaction.failure("CONFLICT", "idempotency key reused with a different request") end
            return transaction.success(store.attempt(tx, tostring(existing.attempt_id)), true)
        end
        local prepared, refused = lifecycle.enter(tx, spec.owner_id, entry(spec))
        if not prepared then return refused or transaction.failure("STORAGE", "record the attempt on its thread") end
        local intended = store.intend(tx, spec, digest, placed, prepared.record_id)
        if not intended.ok then return transaction.failure(intended.code or "STORAGE", intended.message or "record attempt") end
        local code, refusal = attempt_grants.write(tx, spec)
        if code then return transaction.failure(code, refusal or "a folder was not granted") end
        return transaction.success(intended.attempt, false)
    end))
    if not recorded.ok then return fail(recorded.code or "STORAGE", recorded.message or "record attempt") end
    return succeed(recorded.value)
end
M.entry = entry
M.fail = fail
M.succeed = succeed
M.decode_reply = decode_reply
M.actor = actor
M.transition = transition
M.configured_home = configured_home
return M

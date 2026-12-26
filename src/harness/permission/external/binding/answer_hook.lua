-- SPDX-License-Identifier: MIT
local bounds = require("bounds")
local funcs = require("funcs")
local security = require("security")
local time = require("time")
local hash = require("hash")
local canonical = require("canonical")
local exchange = require("exchange")
local checkpoint = require("checkpoint")
local resolution = require("resolution")
local descriptors = require("descriptors")
local profiles = require("profiles")
local commits = require("commits")
type Object = {[string]: unknown}
type Reply = {ok: boolean, value?: unknown, error?: {code: string, message: string}}
local function fail(message: string): Reply return {ok = false, error = {code = "PERMISSION_REFUSED", message = message}} end
local function call(target: string, fields: unknown): (unknown, string?)
    local raw, err = funcs.call(target, fields)
    if err then return nil, tostring(err) end
    return raw, nil
end
local function value(target: string, fields: unknown): (Object?, string?)
    local raw, err = call(target, fields)
    if err then return nil, err end
    local reply = bounds.object(raw)
    if not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, fault and bounds.text(fault.message, 4096) or "owner refused " .. target
    end
    local result = bounds.object(reply.value)
    if not result then return nil, "owner returned malformed " .. target end
    return result, nil
end
local function digest(value: unknown): (string?, string?)
    local encoded, err = canonical.encode(value)
    if not encoded then return nil, err end
    return hash.sha256(encoded)
end
local function handle(raw: unknown): Reply
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"session", "definition", "plan_digest", "driver_binding_ref", "profile_id", "effective_profile",
        "attempt_id", "thread_id", "action_id", "binding_id", "turn", "claim", "event_id", "payload", "saved_profile_id", "saved_profile_revision",
        "transport"}) then return fail("invalid hook boundary") end
    local caller = security.actor()
    local caller_id = caller and bounds.id(caller:id())
    local meta = caller and bounds.object(caller:meta())
    local workspace = meta and bounds.id(meta.workspace_id)
    local session, definition = bounds.id(request.session), bounds.id(request.definition)
    local binding_ref, profile_id = bounds.id(request.driver_binding_ref), bounds.id(request.profile_id)
    local attempt_id, action_id = bounds.id(request.attempt_id), bounds.id(request.action_id)
    local thread_id, binding_id = bounds.id(request.thread_id), bounds.id(request.binding_id)
    local turn, claim, event_id = bounds.id(request.turn), bounds.id(request.claim), bounds.id(request.event_id)
    local plan_digest = bounds.text(request.plan_digest, 64)
    local payload = bounds.object(request.payload)
    local transport = bounds.member(request.transport, {"hook_http", "hook_mcp"})
    if not session or not caller_id or caller_id ~= session or not workspace or not definition or not binding_ref or not profile_id
        or not attempt_id or not action_id or not thread_id or not binding_id or not event_id or not plan_digest or not payload or not transport
        or not security.can("bee.harness.permission.answer", caller_id) then return fail("hook is not an authenticated session boundary") end
    local saved_profile_id: string? = nil
    local saved_profile_revision: integer? = nil
    if request.saved_profile_id ~= nil then
        saved_profile_id = bounds.id(request.saved_profile_id)
        saved_profile_revision = bounds.count(request.saved_profile_revision)
        if not saved_profile_id or not saved_profile_revision or saved_profile_revision < 1 then return fail("saved hook profile is malformed") end
    elseif request.saved_profile_revision ~= nil then return fail("saved profile revision has no profile") end
    -- The session's carrier runs under the plan admitted for its attempt:
    -- the hook judges each permission under that plan's profile and answer
    -- mode, while the choices it was admitted under stand.
    local effective_profile, profile_error = profiles.profile(profiles.upgrade(request.effective_profile))
    if not effective_profile then return fail("session records no admitted profile: " .. tostring(profile_error)) end
    local answers = effective_profile.bee.permission_answers
    if not answers then return fail("session's admitted profile records no permission answer mode") end
    local admitted: resolution.Standing = {definition_ref = definition, binding_ref = binding_ref, profile_id = profile_id, workspace_id = workspace,
        saved_profile_id = saved_profile_id, saved_profile_revision = saved_profile_revision}
    local launch, snapshot, standing_refusal = resolution.standing(admitted)
    if not launch or not snapshot then return fail(tostring(standing_refusal)) end
    if answers == "provider" then return {ok = true, value = {}} end
    if not turn or not claim then return fail("Bee answers this permission only within the session's current turn") end
    local choice, fault = resolution.choose(snapshot, {binding_ref = binding_ref, profile_id = profile_id, policy_ref = launch.policy_ref})
    if not choice then return fail(fault and fault.message or "window driver is unavailable") end
    local accepted, declared, capabilities = choice.exchange, choice.policy.permission_exchange, choice.descriptor
    if not accepted or not declared then return {ok = true, value = {}} end
    if not capabilities then return fail("window driver declares no answer transport") end
    local answer = descriptors.permission_answer(capabilities, "window")
    if answer.transport ~= transport or answer.adapter_ref ~= declared.adapter_ref then return fail("hook differs from the declared answer transport") end
    local executable = choice.policy.executables[capabilities.executable]
    if not executable then return fail("accepted hook executable is unavailable") end
    local function changed(): string?
        local bound, bound_error = value("bee.gateway.binding:check", {binding_id = binding_id})
        if not bound then return bound_error end
        if bound.subject ~= session or bound.attempt_id ~= attempt_id or bound.action_id ~= action_id or bound.thread_id ~= thread_id then return "hook binding changed" end
        local measured, measurement_error = value("bee.placement.native.binding:measure_executable", {path = executable})
        if not measured then return measurement_error end
        if measured.revision ~= accepted.executable_revision or measured.kind ~= accepted.executable_kind or measured.digest ~= accepted.executable_digest then return "accepted executable changed" end
        if not choice.policy.fixture and measured.kind ~= "elf" then return "production permission proof requires a native executable" end
        return nil
    end
    local refusal = changed()
    if refusal then return fail(refusal) end
    -- The person may take long to answer, so everything is asked again then.
    local function revalidate(): string?
        local standing, _, stopped = resolution.standing(admitted)
        if not standing then return stopped end
        return changed()
    end
    local pulled, pull_error = value("bee.threads.binding:turn_pull", {turn = turn, claim = claim})
    if not pulled then return fail(tostring(pull_error)) end
    if pulled.phase ~= "accepted" or pulled.session ~= session then return fail("hook turn is no longer accepted by this session") end
    local saved = bounds.object(pulled.checkpoint)
    if not saved or saved.attempt_id ~= attempt_id then return fail("hook turn belongs to a different native attempt") end
    local point = checkpoint.new({binding_ref = choice.binding.binding_id, binding_digest = choice.binding.binding_digest.entry,
        profile_id = choice.profile.id, profile_digest = choice.binding.profile_digest.entry, plan_digest = plan_digest}, 1)
    if saved.permission_checkpoint ~= nil then
        local recovered, recovery_error = checkpoint.decode(saved.permission_checkpoint)
        if not recovered then return fail(tostring(recovery_error)) end
        if recovered.plan_digest ~= plan_digest then return fail("permission checkpoint admission changed") end
        point = recovered
    end
    local state: exchange.State = {binding_id = binding_id, request = {owner_id = session, session_ref = session, workspace_id = workspace, thread_id = thread_id,
            preferences = profiles.preferences(effective_profile), action_id = action_id, attempt_id = attempt_id}, plan_digest = plan_digest, epoch = 1, permissions = point.permissions, proposal_kind = "operation",
        exchange = {adapter = accepted.adapter, approver_policy = accepted.approver_policy,
            ttl_ms = accepted.ttl_ms, answer_mode = answers}}
    local response: string? = nil
    local function commit(records: {Object}): (boolean, string?)
        for _, record in ipairs(records) do
            local body = bounds.object(record.body)
            if not body then return false, "permission record has no body" end
            local key, key_error = digest({turn = turn, event = body.event_key})
            if not key then return false, key_error end
            local next_checkpoint: Object = {}
            for name, field in pairs(saved) do next_checkpoint[name] = field end
            next_checkpoint.permission_checkpoint = point
            local _, err = value("bee.threads.binding:turn_observation", {turn = turn, claim = claim, operation_key = "hook-perm:" .. key,
                observation = body, checkpoint = next_checkpoint})
            if err then return false, err end
        end
        return true, nil
    end
    local ctx: exchange.Context = {state = state, approvals = "bee.approvals.binding",
        now_ms = function(): integer return math.floor(time.now():unix_nano() / 1000000) end,
        recovered = true, digest_of = digest, step = function(_: string) end, call = call, commit = commit, revalidate = revalidate,
        waiting = function(): boolean
            local checked = value("bee.gateway.binding:check", {binding_id = binding_id})
            return checked ~= nil and checked.attempt_id == attempt_id
        end,
        settled = function(): boolean return false end,
        write = function(write_id: string, line: string): (boolean, string?)
            response = line
            return commit({{body = {type = "extension", event_key = "write:" .. write_id .. ":prepared",
                data = {type = "extension", event_name = "bee.carrier.write", event_revision = "1",
                    payload_json = canonical.encode({write_id = write_id, phase = "prepared", delivery = "hook", acknowledgment = "unproven"})}}}})
        end}
    local fields: Object = {event_id = event_id, tool_name = payload.tool_name, tool_input = payload.tool_input}
    local records: {Object} = {{body = {type = "extension", event_key = "permission-hook:" .. event_id,
        data = {type = "extension", event_name = accepted.adapter.event_name, event_revision = accepted.adapter.event_revision,
            payload_json = canonical.encode(fields)}}}}
    local detected, detect_error = exchange.detect(ctx, records)
    if detect_error then return fail(detect_error) end
    if detected == 0 then
        for _, item in ipairs(point.permissions) do
            if item.correlation_id == event_id and item.phase == "written" and item.response then
                local refusal = revalidate()
                if refusal then return fail(refusal) end
                if item.lease_ref then
                    local _, err = value("bee.approvals.binding:consume", exchange.lease_use(item, workspace))
                    if err then return fail(err) end
                end
                return {ok = true, value = {permission_response = item.response}}
            end
        end
        -- A pending replay continues from the durable intent.
        local pending = false
        for _, item in ipairs(point.permissions) do if item.correlation_id == event_id and item.phase ~= "closed" then pending = true end end
        if not pending then return fail("hook has no current permission request") end
        records = {}
    elseif detected ~= 1 then return fail("hook did not carry one permission request") end
    local committed, commit_error = commit(records)
    if not committed then return fail(tostring(commit_error)) end
    -- The decision arrives as an approval transition committed on the
    -- thread, and the request's deadline withdraws it; each commit and the
    -- deadline advance the exchange until it writes the response.
    local deadline_ms: integer? = nil
    for _, item in ipairs(point.permissions) do
        if item.correlation_id == event_id and item.phase ~= "closed" then deadline_ms = item.deadline_ms end
    end
    if not deadline_ms then return fail("hook permission request has no deadline") end
    local function step(_final: boolean): string?
        local advanced, advance_error = exchange.advance(ctx, true)
        if not advanced then return tostring(advance_error) end
        if response then return nil end
        if not ctx.waiting() then
            local closed, close_error = exchange.close(ctx)
            if not closed then return tostring(close_error) end
            return "hook binding no longer waits"
        end
        return nil
    end
    local wait_ms = math.max(0, deadline_ms - ctx.now_ms())
    local problem = commits.await({thread_id}, wait_ms, function(failure: string?): boolean
        return failure == nil and response == nil
    end, step, function(message: string): string? return message end)
    if problem then return fail(problem) end
    if not response then return fail("permission was not answered by its deadline") end
    return {ok = true, value = {permission_response = response}}
end
return {handle = handle}

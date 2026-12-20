-- SPDX-License-Identifier: MIT
-- MCP profile proposal lifecycle over the existing approvals authority, using
-- the bound subject's single executor with no extra actor creation.
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local clock = require("clock")
local gateway = require("gateway")
local access = require("access")
local subject_call = require("subject_call")
local profile_protocol = require("profile_protocol")
local profile_proposal = require("profile_proposal")
local M = {}
type Object = {[string]: unknown}
local REMEDY = 'call profile with operation "propose" to ask the person to approve a new saved profile in Needs you, then call profile with operation "put" and the returned approval_id'

local function fail(code: string, message: string, remedy: string?): Object
    return {ok = false, error = {code = code, message = message, remedy = remedy}}
end

function M.needs_approvals(tool_name: string, request: Object): boolean
    if tool_name ~= "profile" then return false end
    local op = request.operation
    return op == "propose" or op == "status" or (op == "put" and request.approval_id ~= nil)
end

function M.policies(base: {security.Policy}): ({security.Policy}?, string?)
    local linked, link_error = subject_call.approval_policies()
    if not linked then
        local fault = link_error and link_error.error
        return nil, fault and fault.message or "approval policies are unavailable"
    end
    local combined: {security.Policy} = {}
    for _, policy in ipairs(base) do combined[#combined + 1] = policy end
    local ids: {string} = {access.ACCESS_CALL_POLICY}
    for _, id in ipairs(linked) do ids[#ids + 1] = id end
    for _, id in ipairs(ids) do
        local policy, err = security.policy(id)
        if err or not policy then return nil, "policy " .. id .. " unavailable" end
        combined[#combined + 1] = policy
    end
    return combined, nil
end

local function binding_ref(binding: gateway.Binding): (profile_proposal.BindingRef?, string?)
    local generation = bounds.count(binding.credential_generation)
    if not generation or generation < 1 then return nil, "profile proposals require an authenticated live credential generation" end
    return {binding_id = binding.binding_id, credential_generation = generation, subject = binding.subject,
        action_id = binding.action_id, attempt_id = binding.attempt_id, thread_id = binding.thread_id}, nil
end

local function call_approval(executor: funcs.Executor, operation: string, body: Object): (Object?, Object?)
    local raw, call_error = executor:call("bee.approvals.binding:" .. operation, body)
    if call_error then return nil, fail("UNAVAILABLE", tostring(call_error)) end
    local reply = bounds.object(raw)
    if not reply or type(reply.ok) ~= "boolean" then return nil, fail("UNAVAILABLE", "invalid approval reply") end
    if not reply.ok then return nil, reply end
    return reply, nil
end

local function claim_effect(executor: funcs.Executor, approval_id: string, proposal_digest: string, reviewed_digest: string,
    effect_key: string, incarnation_raw: unknown): (Object?, Object?)
    local incarnation = bounds.count(incarnation_raw)
    if not incarnation or incarnation < 1 then return nil, fail("UNAVAILABLE", "approval authority identity missing") end
    local body: Object = {operation = "claim", approval_id = approval_id, proposal_digest = proposal_digest,
        reviewed_digest = reviewed_digest, effect_key = effect_key, owner_incarnation = incarnation}
    local claimed, err = call_approval(executor, "effect", body)
    if claimed then return claimed, nil end
    local fault = err and bounds.object(err.error)
    if fault and fault.code == "REVALIDATE" then
        local state = err and bounds.object(err.value)
        local current = state and bounds.count(state.current_incarnation)
        if not current or current < 1 then return nil, fail("UNAVAILABLE", "approval authority identity missing") end
        local validated, val_err = call_approval(executor, "revalidate", {approval_id = approval_id,
            proposal_digest = proposal_digest, reviewed_digest = reviewed_digest, owner_incarnation = current})
        if not validated then return nil, val_err end
        body.owner_incarnation = current
        return call_approval(executor, "effect", body)
    end
    return nil, err
end

local function verify_view(view: Object, ref: profile_proposal.BindingRef, workspace_id: string, policy_name: string,
    expected: profile_proposal.Expected?): (Object?, string?)
    if view.workspace_id ~= workspace_id or view.requester_id ~= ref.subject or view.policy ~= policy_name
        or view.thread_id ~= ref.thread_id then
        return nil, "profile proposal does not belong to this binding, workspace or policy"
    end
    local payload, verify_error = profile_proposal.verify(view.proposal, ref, workspace_id, expected)
    if not payload then return nil, verify_error end
    local measured, digest_error = profile_proposal.digest(view.proposal)
    if not measured or measured ~= view.proposal_digest then
        return nil, digest_error or "profile proposal digest differs"
    end
    return payload, nil
end

local function grant_status(view: Object): string?
    local records = bounds.object(view.lifecycle_records)
    local rows = records and bounds.array(records.grants, 64) or {}
    local target_id = tostring(view.approval_id) .. ":grant"
    local now = clock.milliseconds()
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        if row and row.grant_id == target_id then
            if row.state == "revoked" then return "revoked" end
            local until_ms = bounds.integer(row.until_ms)
            if row.state == "expired" or (until_ms and until_ms <= now) then return "expired" end
        end
    end
    return nil
end

local function status_view(view: Object, payload: Object): Object
    local effect = bounds.object(view.effect)
    local effect_state = effect and bounds.id(effect.state) or nil
    local status = tostring(view.decision or view.state)
    if view.state == "decided" and view.decision == "approved" and effect_state ~= "succeeded" and effect_state ~= "admitted" then
        local derived = grant_status(view)
        if derived then status = derived elseif effect_state == "canceled" then status = "canceled" end
    end
    local result: Object = {
        approval_id = view.approval_id,
        status = status,
        state = view.state,
        decision = view.decision,
        effect_state = effect_state,
        revision = view.revision,
        proposal_digest = view.proposal_digest,
        reviewed_digest = view.reviewed_digest,
        expires_at = view.expires_at,
        profile_id = payload.profile_id,
        expected_revision = payload.expected_revision,
        draft_digest = payload.draft_digest,
    }
    if view.decision == "denied" then
        local response = bounds.object(view.response)
        local reason = response and bounds.text(response.reason, 512)
        result.message = reason and #reason > 0 and reason or "The person declined this saved profile proposal."
    end
    return result
end

local function propose(binding: gateway.Binding, ref: profile_proposal.BindingRef, workspace_id: string, policy_name: string,
    executor: funcs.Executor, request: Object): (unknown, unknown)
    local raw, call_error = executor:call("bee.harness.binding:profile_tool", request)
    if call_error then return nil, call_error end
    local prepared = bounds.object(raw)
    if not prepared or prepared.ok ~= true then return raw, nil end
    local value = bounds.object(prepared.value)
    local profile = value and profile_protocol.profile(value.profile)
    local draft_digest = value and bounds.digest_hex(value.draft_digest)
    local storage_digest = value and bounds.digest_hex(value.storage_digest)
    local profile_id = bounds.id(request.profile_id)
    local idempotency_key = bounds.id(request.idempotency_key)
    if not profile or not draft_digest or not storage_digest or not profile_id or not idempotency_key then
        return fail("INTERNAL", "prepared profile proposal is malformed"), nil
    end
    local key, key_error = profile_proposal.request_key(binding.binding_id, idempotency_key)
    if not key then return fail("INVALID", key_error or "measure profile proposal key"), nil end
    local draft: profile_proposal.Draft = {workspace_id = workspace_id, profile_id = profile_id, expected_revision = 0,
        idempotency_key = idempotency_key, profile = profile, draft_digest = draft_digest, storage_digest = storage_digest}
    local proposal_obj, scope_params, prompt_text = profile_proposal.build(ref, draft, gateway.external_name(binding.binding_id))
    local expires = clock.parse(binding.expires_at)
    local admission_ms = expires and math.floor(expires:unix_nano() / 1000000) or nil
    local requested, req_err = call_approval(executor, "request", {
        contract_version = 2,
        workspace_id = workspace_id,
        idempotency_key = key,
        request_kind = "permission",
        policy = policy_name,
        subject = {principal_id = binding.subject, audience = binding.binding_id},
        scope = {type = "exact", parameters = scope_params},
        origin = {instance_id = binding.binding_id, thread_id = binding.thread_id, action_id = binding.action_id, attempt_id = binding.attempt_id},
        presentation = "inbox",
        proposal = proposal_obj,
        prompt = {text = prompt_text},
        thread_id = binding.thread_id,
        effect_admission_ms = admission_ms,
    })
    if not requested then return req_err, nil end
    local view = bounds.object(requested.value)
    local approval_id = view and bounds.id(view.approval_id)
    if not view or not approval_id then return fail("UNAVAILABLE", "approval request returned no approval_id"), nil end
    if requested.replayed == true then
        local fresh, read_err = call_approval(executor, "read", {approval_id = approval_id})
        if not fresh then return read_err, nil end
        view = bounds.object(fresh.value) or view
    end
    local payload, verify_error = verify_view(view, ref, workspace_id, policy_name, nil)
    if not payload then return fail("DENIED", verify_error or "profile proposal verification failed"), nil end
    return {ok = true, value = status_view(view, payload)}, nil
end

local function status(ref: profile_proposal.BindingRef, workspace_id: string, policy_name: string,
    executor: funcs.Executor, request: Object): (unknown, unknown)
    local approval_id = bounds.id(request.approval_id)
    if not approval_id then return fail("INVALID", "approval_id is required"), nil end
    local read_reply, read_err = call_approval(executor, "read", {approval_id = approval_id})
    if not read_reply then return read_err, nil end
    local view = bounds.object(read_reply.value)
    if not view then return fail("UNAVAILABLE", "invalid approval view"), nil end
    local payload, verify_error = verify_view(view, ref, workspace_id, policy_name, nil)
    if not payload then return fail("DENIED", verify_error or "profile proposal belongs to another binding"), nil end
    return {ok = true, value = status_view(view, payload)}, nil
end

local function approved_put(ref: profile_proposal.BindingRef, workspace_id: string, policy_name: string,
    executor: funcs.Executor, request: Object): (unknown, unknown)
    local approval_id = bounds.id(request.approval_id)
    local profile_id = bounds.id(request.profile_id)
    local idempotency_key = bounds.id(request.idempotency_key)
    local expected_revision = bounds.count(request.expected_revision)
    if not approval_id or not profile_id or not idempotency_key or expected_revision ~= 0 then
        return fail("INVALID_ARGUMENT", "approved profile save requires approval_id, profile_id, idempotency_key and expected_revision 0"), nil
    end
    local decoded_profile, profile_error = profile_protocol.profile(request.profile)
    if not decoded_profile then return fail("INVALID_ARGUMENT", profile_error or "invalid profile"), nil end
    local env_error = profile_protocol.no_literal_env(decoded_profile)
    if env_error then return fail("INVALID_ARGUMENT", env_error), nil end
    local read_reply, read_err = call_approval(executor, "read", {approval_id = approval_id})
    if not read_reply then return read_err, nil end
    local view = bounds.object(read_reply.value)
    if not view then return fail("UNAVAILABLE", "invalid approval view"), nil end
    local payload, verify_error = verify_view(view, ref, workspace_id, policy_name,
        {profile_id = profile_id, expected_revision = 0, idempotency_key = idempotency_key, profile = decoded_profile})
    if not payload then return fail("DENIED", verify_error or "profile does not match approved proposal"), nil end
    if view.state ~= "decided" or view.decision ~= "approved" then
        return fail("DENIED", "Profile proposal is " .. tostring(view.decision or view.state) .. "; person approval in Needs you is required before saving"), nil
    end
    local proposal_digest = bounds.digest_hex(view.proposal_digest)
    local reviewed_digest = bounds.digest_hex(view.reviewed_digest)
    if not proposal_digest or not reviewed_digest then return fail("UNAVAILABLE", "approval digest missing"), nil end
    local effect_key = profile_proposal.effect_key(approval_id)
    local claimed, claim_err = claim_effect(executor, approval_id, proposal_digest, reviewed_digest, effect_key, view.owner_incarnation)
    if not claimed then
        local fault = claim_err and bounds.object(claim_err.error)
        local message = fault and bounds.text(fault.message, 4096) or "profile approval cannot be consumed"
        return fail("DENIED", message), nil
    end
    local saved_raw, save_error = executor:call("bee.harness.binding:profile_tool", request)
    if save_error then return nil, save_error end
    local saved = bounds.object(saved_raw)
    if saved and saved.ok == true then
        local saved_value = bounds.object(saved.value)
        if saved_value then
            call_approval(executor, "effect", {operation = "complete", approval_id = approval_id,
                proposal_digest = proposal_digest, reviewed_digest = reviewed_digest, effect_key = effect_key,
                state = "succeeded", result = {ok = true, profile_id = saved_value.profile_id,
                    revision = saved_value.revision, grant_id = saved_value.grant_id}})
        end
    end
    return saved_raw, nil
end

function M.run(binding: gateway.Binding, bound: gateway.BoundSurface, executor: funcs.Executor, request: Object): (unknown, unknown)
    local workspace_id = binding.workspace_id
    if not workspace_id then return fail("DENIED", "this binding names no workspace"), nil end
    local policy_name = bound.configuration.access and bound.configuration.access.policy or nil
    if not policy_name then return fail("DENIED", "this binding has no approval policy for profile proposals"), nil end
    local ref, ref_error = binding_ref(binding)
    if not ref then return fail("DENIED", ref_error or "invalid live binding"), nil end
    if request.operation == "propose" then return propose(binding, ref, workspace_id, policy_name, executor, request) end
    if request.operation == "status" then return status(ref, workspace_id, policy_name, executor, request) end
    if request.operation == "put" and request.approval_id ~= nil then return approved_put(ref, workspace_id, policy_name, executor, request) end
    return fail("INVALID", "unsupported profile proposal operation"), nil
end

function M.annotate_denial(reply: unknown): unknown
    local object = bounds.object(reply)
    if not object or object.ok ~= false then return reply end
    local message = bounds.text(object.message, 4096) or (bounds.object(object.error) and bounds.text((bounds.object(object.error) or {}).message, 4096))
    if message and message:find("grant does not approve profile choices", 1, true) then
        return fail("DENIED", message, REMEDY)
    end
    return reply
end

return M

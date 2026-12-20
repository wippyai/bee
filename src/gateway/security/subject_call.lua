-- SPDX-License-Identifier: MIT
-- Owner calls a bound subject makes through the gateway's private effect
-- paths: the call runs as the binding's subject in its workspace under an
-- explicit policy set, the host links the approval request and consume
-- policies, and an approved decision is consumed exactly once under one
-- effect key, revalidated when the approval authority restarted.
local funcs = require("funcs")
local security = require("security")
local contract = require("contract")
local registry = require("registry")
local bounds = require("bounds")
local context = require("context")
local seam = require("seam")
local M = {}
M.REQUEST_POLICY_REF = "bee.gateway.env:approval_request_policy_ref"
M.CONSUME_POLICY_REF = "bee.gateway.env:approval_consume_policy_ref"
type Object = {[string]: unknown}
type Binding = {agent_traits: {string}?, agent_profile_write: boolean?, binding_id: string, credential_generation: integer?, subject: string, action_id: string, attempt_id: string, thread_id: string,
    approving_grant_id: string?, policy_ref: string?, workspace_id: string?, origin_view: context.OriginView?}
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
type Approvals = (string, Object) -> Reply
type Runtime = context.Runtime
type RuntimeGrant = {access_approval_id: string, access_proposal_digest: string,
    surface_revision: integer, surface_digest: string}

function M.fail(code: string, message: string): Reply return {ok = false, value = nil, error = {code = code, message = message}} end

-- linked: the registry identity a host-linked resource reference names.
local function linked(reference: string, description: string): (string?, Reply?)
    local entry, entry_error = registry.get(reference)
    if entry_error or not entry then return nil, M.fail("UNAVAILABLE", description .. " reference is unavailable") end
    local data = bounds.object(entry.data)
    local target = data and bounds.id(data.resource_ref)
    if not target then return nil, M.fail("UNAVAILABLE", description .. " is not linked") end
    return target, nil
end
M.linked = linked

-- The host-linked approval request and consume policies, in that order.
function M.approval_policies(): ({string}?, Reply?)
    local request, request_error = linked(M.REQUEST_POLICY_REF, "approval request policy")
    if not request then return nil, request_error end
    local consume, consume_error = linked(M.CONSUME_POLICY_REF, "approval consume policy")
    if not consume then return nil, consume_error end
    return {request, consume}, nil
end

type Attribution = {actor: security.Actor, context: Object}

-- attribution: the bound subject as an actor and its authenticated call
-- context; owners read caller identity from these and never from a payload.
local function attribution(binding: Binding, values: Object, grant: RuntimeGrant?, grants: {context.ResourceGrant}?): (Attribution?, Reply?)
    local meta: {[string]: string} = {}
    if binding.workspace_id then meta.workspace_id = binding.workspace_id end
    local actor, actor_error = security.new_actor(binding.subject, meta)
    if not actor then return nil, M.fail("DENIED", tostring(actor_error)) end
    local runtime: Runtime? = nil
    if grant then
        runtime = {thread_id = binding.thread_id, subject = binding.subject, initiating_owner = binding.subject,
            binding_id = binding.binding_id, access_approval_id = grant.access_approval_id,
            access_proposal_digest = grant.access_proposal_digest, surface_revision = grant.surface_revision,
            surface_digest = grant.surface_digest}
    end
    local attributed, attribution_error = context.bind(values, {agent_traits = binding.agent_traits, agent_profile_write = binding.agent_profile_write, binding_id = binding.binding_id,
        credential_generation = binding.credential_generation and binding.credential_generation > 0 and binding.credential_generation or nil,
        thread_id = binding.thread_id, subject = binding.subject, action_id = binding.action_id,
        attempt_id = binding.attempt_id, approving_grant_id = binding.approving_grant_id, policy_ref = binding.policy_ref, workspace_id = binding.workspace_id,
        resource_grants = grants, origin_view = binding.origin_view, application_runtime = runtime})
    if not attributed then return nil, M.fail("DENIED", tostring(attribution_error)) end
    return {actor = actor, context = attributed}, nil
end

function M.executor(binding: Binding, policies: {security.Policy}, values: Object, grant: RuntimeGrant?, grants: {context.ResourceGrant}?): (funcs.Executor?, Reply?)
    local who, failure = attribution(binding, values, grant, grants)
    if not who then return nil, failure end
    local executor = funcs.new()
    local contextual, context_error = executor:with_context(who.context)
    if not contextual then return nil, M.fail("DENIED", tostring(context_error)) end
    local acted, actor_failure = contextual:with_actor(who.actor)
    if not acted then return nil, M.fail("DENIED", tostring(actor_failure)) end
    local scoped, scope_error = acted:with_scope(security.new_scope(policies))
    if not scoped then return nil, M.fail("DENIED", tostring(scope_error)) end
    return scoped, nil
end

-- contract: the host-selected binding of one owner contract, opened as the
-- bound subject under exactly these policies with the same authenticated
-- context an owner function call carries.
function M.contract(binding: Binding, policies: {security.Policy}, values: Object, contract_id: string, grants: {context.ResourceGrant}?): (Object?, Reply?)
    local who, failure = attribution(binding, values, nil, grants)
    if not who then return nil, failure end
    local definition, get_error = contract.get(contract_id)
    if not definition then return nil, M.fail("UNAVAILABLE", tostring(get_error)) end
    local contextual, context_error = definition:with_context(who.context)
    if not contextual then return nil, M.fail("DENIED", tostring(context_error)) end
    local acted, actor_failure = contextual:with_actor(who.actor)
    if not acted then return nil, M.fail("DENIED", tostring(actor_failure)) end
    local scoped, scope_error = acted:with_scope(security.new_scope(policies))
    if not scoped then return nil, M.fail("DENIED", tostring(scope_error)) end
    local instance, open_error = scoped:open(seam.call("bee.contract.binding", {contract = contract_id}))
    if not instance then return nil, M.fail("UNAVAILABLE", tostring(open_error)) end
    if type(instance) ~= "table" and type(instance) ~= "userdata" then
        return nil, M.fail("UNAVAILABLE", "owner binding is not an object")
    end
    local methods: Object = {}
    for _, method in ipairs(definition:methods()) do
        local invoke = instance[method.name]
        if type(invoke) ~= "function" then return nil, M.fail("UNAVAILABLE", "owner binding has no method " .. method.name) end
        methods[method.name] = function(_self: unknown, request: Object): (unknown, unknown)
            return invoke(instance, request)
        end
    end
    return methods, nil
end

-- raw_call: one call as the bound subject under exactly these policies; the
-- reply object is the callee's own shape.
function M.raw_call(binding: Binding, policy_ids: {string}, target: string, value: Object): (Object?, Reply?)
    local policies: {security.Policy} = {}
    for _, id in ipairs(policy_ids) do
        local policy, policy_error = security.policy(id)
        if not policy then return nil, M.fail("UNAVAILABLE", tostring(policy_error)) end
        policies[#policies + 1] = policy
    end
    local executor, setup_error = M.executor(binding, policies, {}, nil)
    if not executor then return nil, setup_error or M.fail("DENIED", "subject executor unavailable") end
    local raw, call_error = executor:call(target, value)
    if call_error then return nil, M.fail("UNAVAILABLE", tostring(call_error)) end
    local reply = bounds.object(raw)
    if not reply then return nil, M.fail("UNAVAILABLE", "invalid owner reply") end
    return reply, nil
end

-- call: an owner call whose reply is {ok, value, error: {code, message}}.
function M.call(binding: Binding, policy_ids: {string}, target: string, value: Object): Reply
    local reply, failure = M.raw_call(binding, policy_ids, target, value)
    if not reply then return failure or M.fail("UNAVAILABLE", "invalid owner reply") end
    if type(reply.ok) ~= "boolean" then return M.fail("UNAVAILABLE", "invalid owner reply") end
    if reply.ok then return {ok = true, value = reply.value} end
    local fault = bounds.object(reply.error)
    local code = fault and bounds.id(fault.code)
    local message = fault and bounds.text(fault.message, 4096)
    if not code or not message then return M.fail("UNAVAILABLE", "invalid owner failure") end
    return {ok = false, value = reply.value, error = {code = code, message = message}}
end

type Hub = (Object, boolean) -> Object
type Context = {binding_id: string, thread_id: string, action_id: string, attempt_id: string}

-- hub: the Hub facade as the bound subject; reads (manage false) run under the
-- call and read policies, an approved change (manage true) adds the apply
-- policy. A failed call becomes a Hub failure reply.
function M.hub(binding: Binding, call_policy: string, read_policy: string, apply_policy: string, target: string): Hub
    return function(value: Object, manage: boolean): Object
        local policies: {string} = {call_policy, read_policy}
        if manage then policies[#policies + 1] = apply_policy end
        local reply, failure = M.raw_call(binding, policies, target, value)
        if reply then return reply end
        local fault = failure and failure.error or nil
        return {ok = false, replayed = false, code = fault and fault.code or "UNCERTAIN",
            message = fault and fault.message or "invalid Hub reply"}
    end
end

-- hub_value: the value of one Hub read, or its failure.
function M.hub_value(hub: Hub, value: Object): (unknown?, Reply?)
    local reply = hub(value, false)
    if reply.ok ~= true then
        return nil, M.fail(bounds.id(reply.code) or "UNAVAILABLE", bounds.text(reply.message, 4096) or "Hub read failed")
    end
    return reply.value, nil
end

-- context: the identity of one bound action.
function M.context(binding: Binding): Context
    return {binding_id = binding.binding_id, thread_id = binding.thread_id,
        action_id = binding.action_id, attempt_id = binding.attempt_id}
end

-- approvals: one approval owner operation under the call policy plus the
-- host-linked approval policies.
function M.approvals(binding: Binding, call_policy: string, extra: {string}?): Approvals
    return function(operation: string, value: Object): Reply
        if operation == "request" then
            local request: Object, origin: Object = {}, {}
            for name, item in pairs(value) do request[name] = item end
            for name, item in pairs(bounds.object(value.origin) or {}) do origin[name] = item end
            origin.instance_id, origin.thread_id = binding.binding_id, binding.thread_id
            origin.action_id, origin.attempt_id = binding.action_id, binding.attempt_id
            request.origin, request.contract_version = origin, 2
            value = request
        end
        local linked, link_error = M.approval_policies()
        if not linked then return assert(link_error) end
        local ids: {string} = {call_policy, linked[1], linked[2]}
        for _, id in ipairs(extra or {}) do ids[#ids + 1] = id end
        return M.call(binding, ids, "bee.approvals.binding:" .. operation, value)
    end
end

-- consume: bind an approved decision to one effect key. A decision observed
-- under an earlier authority incarnation is revalidated once under the
-- current one; a second restart returns to the caller.
function M.claim_effect(approvals: Approvals, approval_id: string, proposal_digest: string, effect_key: string,
    incarnation_raw: unknown): Reply
    local incarnation = bounds.count(incarnation_raw)
    if not incarnation or incarnation == 0 then return M.fail("UNAVAILABLE", "approval authority identity missing") end
    local consumed = approvals("effect", {operation = "claim", approval_id = approval_id, proposal_digest = proposal_digest,
        effect_key = effect_key, owner_incarnation = incarnation})
    if not consumed.ok and consumed.error and consumed.error.code == "REVALIDATE" then
        local state = bounds.object(consumed.value)
        local current = state and bounds.count(state.current_incarnation)
        if not current or current == 0 then return M.fail("UNAVAILABLE", "approval authority identity missing") end
        local validated = approvals("revalidate", {approval_id = approval_id, proposal_digest = proposal_digest,
            owner_incarnation = current})
        if not validated.ok then return validated end
        consumed = approvals("effect", {operation = "claim", approval_id = approval_id, proposal_digest = proposal_digest,
            effect_key = effect_key, owner_incarnation = current})
    end
    return consumed
end

return M

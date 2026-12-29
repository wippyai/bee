-- SPDX-License-Identifier: MIT
-- A Hub change an agent asks for and the person approves: an installation or a
-- publication. Asking files one request for an exact plan digest; the decision
-- records the change as the gateway's work; its worker makes the change under
-- the asking binding and records the outcome. Polling only reads.
local registry = require("registry")
local funcs = require("funcs")
local bounds = require("bounds")
local seam = require("seam")
local ended = require("ended")
local hub_changes = require("hub_changes")
local subject_call = require("subject_call")
local M = {}
M.HUB = "bee.hub.binding:call"
type Object = {[string]: unknown}
type Binding = {binding_id: string, subject: string, action_id: string, attempt_id: string, thread_id: string, workspace_id: string}
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
-- The effects one request reaches: the approval owner, and the Hub facade
-- for reads (manage false) or for the approved change (manage true).
type Port = {approvals: (string, Object) -> Reply, hub: (Object, boolean) -> Object, governed: ((Object) -> Reply)?}
type Status = {status: string, code: string?, message: string?, state: string?, replayed: boolean?}
type Verified = {request: {action: string, component: string, version: string}, digest: string}
-- Kind is what tells one kind of Hub change from the other.
type Kind = {
    name: hub_changes.Kind, noun: string, ref: string, configuration: string, override: string, tool: string,
    call_policy: string, read_policy: string, apply_policy: string,
    verify: (unknown, string, string, string, subject_call.Context) -> (Verified?, string?),
    decision: (unknown) -> Status, status: (unknown) -> Status, result: (unknown) -> Object,
    apply: (Port, Binding, unknown, Object) -> Object,
}
local fail = subject_call.fail
-- policy is the host-selected approval policy requests of the kind are filed
-- under; an absent link fails closed.
function M.policy(kind: Kind): (string?, Reply?)
    local reference = registry.get(kind.configuration)
    local link = reference and bounds.object(reference.data) or nil
    local target = link and bounds.id(link.resource_ref) or nil
    if not target then return nil, fail("DENIED", "this host links no " .. kind.noun .. " configuration") end
    local entry = registry.get(target)
    local data = entry and bounds.object(entry.data) or nil
    local policy = data and bounds.id(data.approval_policy) or nil
    if not policy then return nil, fail("UNAVAILABLE", kind.noun .. " configuration names no approval policy") end
    return policy, nil
end
function M.port(kind: Kind, binding: Binding, governed: ((Object) -> Reply)?): Port
    return {approvals = subject_call.approvals(binding, kind.call_policy), governed = governed,
        hub = (seam.call(kind.override) :: ((Object, boolean) -> Object)?)
            or subject_call.hub(binding, kind.call_policy, kind.read_policy, kind.apply_policy, M.HUB)}
end
function M.file(port: Port, binding: Binding, policy: string, key: string, proposal: Object, prompt: string): Reply
    local payload = assert(bounds.object(proposal.payload))
    local filed = port.approvals("request", {workspace_id = binding.workspace_id, idempotency_key = key,
        request_kind = "permission", policy = policy, proposal = proposal, prompt = {text = prompt},
        thread_id = binding.thread_id, contract_version = 2, subject = {principal_id = binding.subject},
        origin = {thread_id = binding.thread_id, action_id = binding.action_id, attempt_id = binding.attempt_id}})
    if not filed.ok then return filed end
    local approval = bounds.object(filed.value)
    local approval_id = approval and bounds.id(approval.approval_id) or nil
    if not approval or not approval_id then return fail("UNAVAILABLE", "approval owner returned no request") end
    return {ok = true, value = {request_id = approval_id, status = "pending", action = payload.action,
        component = payload.component, version = payload.version, visibility = payload.visibility, digest = payload.digest,
        plan_digest = payload.plan_digest, expires_at = approval.expires_at}}
end
-- recorded reads the request and proves it is this binding's.
local function recorded(kind: Kind, port: Port, binding: Binding, policy: string, raw: unknown): (Object?, Verified?, Reply?)
    local value = bounds.object(raw)
    local request_id = value and bounds.id(value.request_id) or nil
    if not request_id then return nil, nil, fail("INVALID", "request_id is required") end
    local workspace_id = binding.workspace_id
    local read = port.approvals("read", {approval_id = request_id})
    if not read.ok then return nil, nil, read end
    local view = bounds.object(read.value)
    local verified, verify_error = kind.verify(view, binding.subject, workspace_id, policy, subject_call.context(binding))
    if not view or not verified then return nil, nil, fail("DENIED", verify_error or "request does not belong to this agent") end
    return view, verified, nil
end
local function reply(request_id: unknown, verified: Verified, outcome: Status): Reply
    return {ok = true, value = {request_id = request_id, action = verified.request.action, component = verified.request.component,
        version = verified.request.version, plan_digest = verified.digest, status = outcome.status, code = outcome.code,
        message = outcome.message, state = outcome.state, replayed = outcome.replayed}}
end
-- status is the person's decision or, once the worker made the change, its
-- outcome; an approved request without one is still being carried out.
function M.status(kind: Kind, port: Port, binding: Binding, policy: string, raw: unknown): Reply
    local view, verified, refused = recorded(kind, port, binding, policy, raw)
    if not view or not verified then return refused or fail("UNAVAILABLE", "request is unavailable") end
    local outcome = view.effect_result ~= nil and kind.status(view.effect_result) or kind.decision(view)
    return reply((bounds.object(raw) or {}).request_id, verified, outcome)
end
-- apply makes one approved change. A change whose outcome is uncertain stays
-- approved, and the worker repeats it under the same plan digest.
function M.apply(kind: Kind, port: Port, binding: Binding, policy: string, raw: unknown): Reply
    local view, verified, refused = recorded(kind, port, binding, policy, raw)
    if not view or not verified then return refused or fail("UNAVAILABLE", "request is unavailable") end
    local request_id = assert(bounds.id((bounds.object(raw) or {}).request_id))
    local decision = kind.decision(view)
    if decision.status ~= "approved" then return reply(request_id, verified, decision) end
    if view.effect_result ~= nil then return reply(request_id, verified, kind.status(view.effect_result)) end
    local effect = kind.apply(port, binding, verified, assert(bounds.object(view.proposal)))
    local outcome = kind.status(effect)
    if outcome.status ~= "approved" then
        local problem = hub_changes.finish(request_id, outcome.status == "applied" and "succeeded" or "failed", kind.result(effect))
        if problem then return fail("STORAGE", problem) end
    end
    return reply(request_id, verified, outcome)
end
-- binding_of resolves the binding that asked from the gateway's own records.
local function binding_of(kind: Kind, binding_id: string): (Binding?, string?)
    local raw, call_error = funcs.new():call("bee.gateway.binding:effect_binding", {binding_id = binding_id, tools = {kind.tool}})
    local resolved = bounds.object(raw)
    local value = resolved and resolved.ok == true and bounds.object(resolved.value) or nil
    if call_error or not value then return nil, tostring(call_error or "approved " .. kind.noun .. " binding is not available") end
    local workspace_id = bounds.id(value.workspace_id)
    if not workspace_id then return nil, "approved " .. kind.noun .. " binding names no workspace" end
    return {binding_id = tostring(value.binding_id), subject = tostring(value.subject), action_id = tostring(value.action_id),
        attempt_id = tostring(value.attempt_id), thread_id = tostring(value.thread_id), workspace_id = workspace_id}, nil
end
-- drain makes every approved change of the kind and reports how many it made
-- and why one of them stays.
function M.drain(kind: Kind, port_of: (Binding) -> Port): (integer, string?)
    local policy, policy_error = M.policy(kind)
    if not policy then return 0, policy_error and policy_error.error and policy_error.error.message or kind.noun .. " policy unavailable" end
    local changes, read_error = hub_changes.pending(kind.name)
    if not changes then return 0, read_error end
    local count = 0
    local retry_error: string? = nil
    for _, change in ipairs(changes) do
        local binding, missing = binding_of(kind, change.binding_id)
        if not binding then retry_error = missing
        else
            local applied = M.apply(kind, port_of(binding), binding, policy, {request_id = change.approval_id})
            local value = applied.ok and bounds.object(applied.value) or nil
            if value and value.status ~= "approved" then count = count + 1
            else retry_error = applied.error and applied.error.code .. ": " .. applied.error.message or kind.noun .. " remains to be carried out" end
        end
    end
    return count, retry_error
end
-- decided records an approved change as the gateway's work.
function M.decided(rows: hub_changes.Rows, name: hub_changes.Kind, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local binding = bounds.id(request.payload.binding_id)
    if not binding then return "INVALID_STATE: the Hub change names no binding" end
    return rows.add(request.approval_id, name, binding)
end
return M

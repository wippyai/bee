-- SPDX-License-Identifier: MIT
-- Runtime capability elevation through the approval owner. An agent attempt
-- asks for one host catalog capability; the person decides on the catalog's
-- own wording bound to that thread and attempt, and the decision gives the
-- attempt a grant for the time the person read. What the capability opens is
-- one use of that grant: the resources row written for the thread actor, or
-- each call of a gateway tool that exercises it.
local hash = require("hash")
local registry = require("registry")
local uuid = require("uuid")
local bounds = require("bounds")
local clock = require("clock")
local canonical = require("canonical")
local capability = require("capability")
local subject_call = require("subject_call")
local ended = require("ended")
local grants = require("grants")
local M = {}
M.ELEVATION_CALL_POLICY = "bee.gateway.security:elevation_policy"
M.GRANT_THREAD_POLICY = "bee.resources.security:resource_grant_thread_policy"
M.RESOURCE_CHECK = "bee.resources.binding:check_grant"
M.CATALOG_ENTRY = "bee.capability:catalog"
M.OPERATION = capability.OPERATION
M.GRANT_CALL = "bee.resources.binding:grant"
type Object = {[string]: unknown}
type Binding = {binding_id: string, subject: string, action_id: string, attempt_id: string, thread_id: string, workspace_id: string?}
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
type Approvals = (string, Object) -> Reply
type Held = capability.ElevationRequest
local fail = subject_call.fail
-- The approval bound to this thread and attempt is the authority for every
-- effect; the scope is server-side plumbing.
local function approvals(binding: Binding): Approvals
    return subject_call.approvals(binding, M.ELEVATION_CALL_POLICY, {M.GRANT_THREAD_POLICY})
end
local function grant(binding: Binding, value: Object): Reply
    local linked, link_error = subject_call.approval_policies()
    if not linked then return link_error end
    return subject_call.call(binding, {M.ELEVATION_CALL_POLICY, linked[1], linked[2], M.GRANT_THREAD_POLICY},
        M.GRANT_CALL, value)
end
-- A resource-backed capability needs a grantable workspace association; a
-- tool-exercised one names none.
local function check_resource(binding: Binding, request: capability.ElevationRequest): Reply
    local workspace_id = binding.workspace_id
    if not workspace_id then return fail("DENIED", "this binding names no workspace to elevate a capability in") end
    local source, access = request.grant_source, request.grant_access
    if not source or not access then return {ok = true, value = nil} end
    return subject_call.call(binding, {M.ELEVATION_CALL_POLICY, M.GRANT_THREAD_POLICY}, M.RESOURCE_CHECK,
        {workspace_id = workspace_id, name = source, access = access})
end
local function catalog_entry(): (unknown?, Reply?)
    local entry, entry_error = registry.get(M.CATALOG_ENTRY)
    if entry_error or not entry then return nil, fail("UNAVAILABLE", "host capability catalog is unavailable") end
    return entry, nil
end
local function measured(entry: unknown, binding: Binding, raw: unknown): (capability.ElevationRequest?, Reply?)
    local request, request_error = capability.request(entry, {thread_id = binding.thread_id,
        attempt_id = binding.attempt_id, action_id = binding.action_id}, raw)
    if not request then return nil, fail("INVALID", request_error or "invalid capability request") end
    return request, nil
end
-- request: measure the capability under the asking thread and attempt, then
-- ask for a decision on the catalog-worded proposal. The deterministic
-- request key makes a retry replay the same approval instead of asking
-- the person twice.
function M.request(binding: Binding, policy_name: string, raw: unknown): Reply
    local workspace_id = binding.workspace_id
    if not workspace_id then return fail("DENIED", "this binding names no workspace to elevate a capability in") end
    local entry, entry_error = catalog_entry()
    if not entry then return entry_error end
    local request, measure_error = measured(entry, binding, raw)
    if not request then return measure_error end
    local resource = check_resource(binding, request)
    if not resource.ok then return resource end
    return approvals(binding)("request", {workspace_id = workspace_id, idempotency_key = "capability:" .. capability.request_key(request),
        request_kind = "permission", policy = policy_name, proposal = capability.proposal(request),
        prompt = {text = capability.wording(request)}, thread_id = binding.thread_id})
end
-- decided grants the agent the approved capability for the time the person
-- read; each call it makes is one use of that grant.
function M.decided(issue: grants.Issue, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local ttl, decided = bounds.integer(request.payload.ttl_ms), clock.parse(request.at)
    local name, attempt = bounds.id(request.payload.capability), bounds.id(request.payload.attempt_id)
    if not ttl or ttl < 1 or ttl > capability.MAX_TTL_MS or not decided or not name or not attempt then return "INVALID_STATE: the capability request is malformed" end
    return issue({domain = "capability", audience = attempt, terms = {kind = "bounded", time_basis = "absolute"},
        metadata = {capability = name, attempt_id = attempt}, until_ms = math.floor(clock.epoch_seconds(decided) * 1000) + ttl})
end

-- Re-read the authoritative decision; the agent never supplies parameters,
-- digests or wording. The stored proposal is re-measured against the
-- current catalog, so a narrowed template refuses before any grant row is
-- written.
local function verified(binding: Binding, policy_name: string, entry: unknown, view: Object): (capability.ElevationRequest?, string?, Reply?)
    local stored = bounds.object(view.proposal)
    local payload = stored and bounds.object(stored.payload) or nil
    local approval_id = bounds.id(view.approval_id)
    if not stored or not payload or not approval_id then return nil, nil, fail("DENIED", "approval carries no capability proposal") end
    if view.requester_id ~= binding.subject or view.thread_id ~= binding.thread_id then
        return nil, nil, fail("DENIED", "approval does not belong to this agent and thread")
    end
    local workspace = binding.workspace_id
    if not workspace or view.workspace_id ~= workspace or view.policy ~= policy_name then
        return nil, nil, fail("DENIED", "approval does not belong to this workspace and approval policy")
    end
    if payload.attempt_id ~= binding.attempt_id or payload.action_id ~= binding.action_id then
        return nil, nil, fail("DENIED", "approval does not belong to this thread and attempt")
    end
    local request, measure_error = capability.request(entry,
        {thread_id = binding.thread_id, attempt_id = binding.attempt_id, action_id = binding.action_id},
        {capability = payload.capability, parameters = payload.parameters, ttl_ms = payload.ttl_ms})
    if not request then return nil, nil, fail("DENIED", measure_error or "approved capability is no longer measurable") end
    local encoded, encode_error = canonical.encode(capability.proposal(request))
    if not encoded then return nil, nil, fail("INVALID", tostring(encode_error)) end
    local expected, digest_error = hash.sha256(encoded)
    if not expected then return nil, nil, fail("INVALID", tostring(digest_error)) end
    if view.proposal_digest ~= expected then
        return nil, nil, fail("DENIED", "approval proposal differs from the requested capability")
    end
    local approval = {approval_id = approval_id, proposal_digest = payload.proposal_digest,
        thread_id = binding.thread_id, attempt_id = binding.attempt_id, capability = request.capability,
        template_revision = request.template_revision, parameters_digest = request.parameters_digest}
    local consistent, consumption_error = capability.check_consumption(request, approval)
    if not consistent then return nil, nil, fail("DENIED", consumption_error or "approval does not belong to this thread and attempt") end
    return request, expected, nil
end
-- approved reads the person's decision on a request of this attempt.
local function approved(binding: Binding, policy_name: string, approval_id_raw: unknown): (capability.ElevationRequest?, Object?, Reply?)
    local approval_id = bounds.id(approval_id_raw)
    if not approval_id then return nil, nil, fail("INVALID", "approval_id is required") end
    local entry, entry_error = catalog_entry()
    if not entry then return nil, nil, entry_error end
    local read = approvals(binding)("read", {approval_id = approval_id})
    if not read.ok then return nil, nil, read end
    local view = bounds.object(read.value)
    if not view then return nil, nil, fail("UNAVAILABLE", "invalid approval read") end
    local request, _, verify_error = verified(binding, policy_name, entry, view)
    if not request then return nil, nil, verify_error or fail("DENIED", "approval carries no capability proposal") end
    return request, view, nil
end
local function spend(binding: Binding, view: Object, operation: string): Reply
    return approvals(binding)("consume", {approval_id = view.approval_id, proposal_digest = view.proposal_digest, effect_key = operation})
end
-- status: report the decision, and on approval write the thread-actor grant
-- row the attempt's placement resolves. A replayed status replays the same grant instead of writing a second row:
-- the grant carries the deterministic effect key as its idempotency key.
function M.status(binding: Binding, policy_name: string, approval_id_raw: unknown): Reply
    local request, view, refused = approved(binding, policy_name, approval_id_raw)
    if not request or not view then return assert(refused) end
    if view.state ~= "decided" or view.decision ~= "approved" then
        return {ok = true, value = {approval_id = view.approval_id, status = view.decision or view.state}}
    end
    local resource = check_resource(binding, request)
    if not resource.ok then return resource end
    if not request.grant_source then
        local checked = approvals(binding)("grant", {operation = "check", workspace_id = binding.workspace_id, grant_id = tostring(view.approval_id) .. ":grant"})
        local held = checked.ok and bounds.object(checked.value) or nil
        local expires = held and bounds.integer(held.until_ms)
        if not expires then return checked.ok and fail("UNAVAILABLE", "the capability grant has no end") or checked end
        return {ok = true, value = {approval_id = view.approval_id, status = "granted", expires_at = clock.stamp(expires),
            tools = request.tools}}
    end
    local write, write_error = capability.grant_write(request, binding.workspace_id, binding.subject)
    if not write then return fail("DENIED", write_error or "approved capability writes no grant") end
    local spent = spend(binding, view, capability.effect_key(request))
    if not spent.ok then return spent end
    local granted = grant(binding, write)
    if not granted.ok then return granted end
    local row = bounds.object(granted.value)
    local grant_id = row and bounds.id(row.grant_id)
    if not grant_id then return fail("UNAVAILABLE", "grant write returned no grant") end
    return {ok = true, value = {approval_id = view.approval_id, status = "granted", grant_id = grant_id,
        expires_at = row.expires_at, authorization_epoch = row.authorization_epoch}}
end
-- held: the approved capability one tool call exercises, re-measured against
-- the current catalog; the call is one use of its grant.
function M.held(binding: Binding, policy_name: string, approval_id_raw: unknown, tool: string): (capability.ElevationRequest?, Reply?)
    local request, view, refused = approved(binding, policy_name, approval_id_raw)
    if not request or not view then return nil, refused end
    if view.state ~= "decided" or view.decision ~= "approved" then return nil, fail("DENIED", "the capability is not approved") end
    if not bounds.member(tool, request.tools) then return nil, fail("DENIED", "the approved capability is not exercised through " .. tool) end
    local spent = spend(binding, view, tool .. ":" .. assert(uuid.v7()))
    if not spent.ok then return nil, spent end
    return request, nil
end
return M

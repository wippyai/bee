-- SPDX-License-Identifier: MIT
-- An MCP binding requests host-declared traits through the approval owner, and
-- the person's decision writes the binding's grant.
local hash = require("hash")
local bounds = require("bounds")
local ended = require("ended")
local grants = require("grants")
local capability_model = require("capability_model")
local surface = require("surface")
local trait_access = require("trait_access")
local agent_trait = require("agent_trait")
local subject_call = require("subject_call")
local M = {}
M.ACCESS_CALL_POLICY = "bee.gateway.security:access_call_policy"
type Object = {[string]: unknown}
type Binding = {binding_id: string, subject: string, action_id: string, attempt_id: string, thread_id: string, workspace_id: string?, hooks: {string}?}
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
local NO_WORKSPACE = "this binding names no workspace to request MCP access in"
local fail = subject_call.fail
local function proposal(binding: Binding, configuration: surface.Surface, digest: string,
    capability: Object, unlisted: boolean): Object
    local declarations: {agent_trait.Declaration} = {}
    local scope = bounds.object(capability.scope)
    for _, id in ipairs(scope and bounds.ids(scope.traits, true) or {}) do
        for _, trait in ipairs(configuration.catalog.traits) do
            if trait.id == id and trait.application_ref ~= nil then declarations[#declarations + 1] = trait end
        end
    end
    return {kind = "operation", ref = "bee.gateway:access", revision = capability_model.REVISION,
        payload = {action_id = binding.action_id, attempt_id = binding.attempt_id, binding_id = binding.binding_id, subject = binding.subject, thread_id = binding.thread_id,
            configuration_digest = digest, capability = capability, fixed_context = configuration.fixed_context,
            session_ref = trait_access.session(binding), declarations = declarations, unlisted = unlisted or nil}}
end
function M.request(binding: Binding, configuration: surface.Surface, digest: string, raw: unknown): Reply
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"idempotency_key", "traits", "reason"}) then return fail("INVALID", "access request needs idempotency_key, traits and reason") end
    local access = configuration.access
    if not access then return fail("DENIED", "this agent has no requestable MCP access") end
    local workspace_id = binding.workspace_id
    if not workspace_id then return fail("DENIED", NO_WORKSPACE) end
    local key, reason = bounds.id(request.idempotency_key), bounds.text(request.reason, 1024)
    local traits, traits_error = bounds.ids(request.traits, true)
    if not key or not reason or #reason == 0 or not traits or #traits == 0 then return fail("INVALID", traits_error or "access request fields are invalid") end
    table.sort(traits)
    local unlisted = false
    local granted, grant_error = surface.grant(configuration, traits)
    if not granted then
        local _, unlisted_error = surface.unlisted(configuration, traits)
        if unlisted_error then return fail("DENIED", unlisted_error) end
        unlisted = true
    end
    local capability, capability_error = capability_model.traits(binding.binding_id, traits)
    if not capability then return fail("INVALID", capability_error or "invalid MCP capability") end
    local request_key, key_error = hash.sha256(binding.binding_id .. ":" .. key)
    if not request_key then return fail("INVALID", tostring(key_error)) end
    -- The person reads what the agent could do by the traits' titles; the
    -- trait ids stay in the proposal.
    local titles: {string} = {}
    local review_titles: {string} = {}
    local has_extension, retains_originals = false, false
    for _, id in ipairs(traits) do
        local title = id
        for _, trait in ipairs(configuration.catalog.traits) do
            if trait.id == id then
                title = trait.title
                if trait.application_ref ~= nil then
                    has_extension = has_extension or #(trait.listens or {}) > 0 or #(trait.hooks or {}) > 0
                    for _, point in ipairs(trait.hooks or {}) do
                        if point == "tool.after" then retains_originals = true end
                    end
                    local live, err = trait_access.review(trait)
                    if not live then return fail("UNSUPPORTED_CAPABILITY", err or "trait unavailable") end
                    local unsupported = trait_access.supported(live, trait_access.session(binding), workspace_id, binding.hooks)
                    if unsupported then return fail("UNSUPPORTED_CAPABILITY", unsupported) end
                    title = title .. " (app " .. tostring(trait.application_ref) .. " @ " .. tostring(trait.application_revision)
                        .. "; tools: " .. table.concat(trait.tools, ", ")
                    if #(trait.listens or {}) > 0 then title = title .. "; listens: " .. table.concat(trait.listens or {}, ", ") end
                    if #(trait.hooks or {}) > 0 then title = title .. "; hooks: " .. table.concat(trait.hooks or {}, ", ") end
                    title = title .. ")"
                end
            end
        end
        titles[#titles + 1] = title
        for _, trait in ipairs(configuration.catalog.traits) do if trait.id == id then review_titles[#review_titles + 1] = trait.title end end
    end
    local exposure = has_extension and " Listening and hooks include the content of the declared events." or ""
    if retains_originals then exposure = exposure .. " When an app replaces a tool result, originals are stored under its trait consent." end
    local requested_proposal = proposal(binding, configuration, digest, capability, unlisted)
    local payload = assert(bounds.object(requested_proposal.payload))
    local question = unlisted and "Add " .. table.concat(review_titles, ", ") .. ", not on this agent's profile, to this session?"
        or "Let this agent session use " .. table.concat(review_titles, ", ") .. "?"
    payload.review = {title = question,
        access = table.concat(review_titles, ", "), reason = reason, exposure = exposure}
    return subject_call.approvals(binding, M.ACCESS_CALL_POLICY)("request", {workspace_id = workspace_id, idempotency_key = "mcp:" .. request_key,
        request_kind = "permission", policy = access.policy, proposal = requested_proposal,
        prompt = {text = (unlisted and "Add " .. table.concat(titles, ", ") .. ", not on this agent's profile, to this session?"
            or "Let this agent session use " .. table.concat(titles, ", ") .. "?") .. exposure .. " It asks: " .. reason}, thread_id = binding.thread_id})
end
-- status reads the person's decision for a request this binding made.
function M.status(binding: Binding, approval_id: string): (string?, string?, Reply?)
    local reply = subject_call.approvals(binding, M.ACCESS_CALL_POLICY)("read", {approval_id = approval_id})
    if not reply.ok then return nil, nil, reply end
    local view = bounds.object(reply.value)
    local requested = view and bounds.object(view.proposal)
    local payload = requested and bounds.object(requested.payload)
    if not view or not requested or not payload or requested.ref ~= "bee.gateway:access" or view.approval_id ~= approval_id
        or view.requester_id ~= binding.subject or payload.binding_id ~= binding.binding_id or view.thread_id ~= binding.thread_id then
        return nil, nil, fail("DENIED", "approval does not belong to this agent and MCP configuration")
    end
    if view.decision ~= "denied" then return tostring(view.decision or view.state), nil, nil end
    local response = bounds.object(view.response)
    local reason = response and bounds.text(response.reason, 512)
    return "denied", reason and #reason > 0 and reason or "The person declined this access request.", nil
end
-- The gateway rows an access decision writes, inside its transaction. current
-- names the digest of the binding's declared surface while it admits calls.
type AccessRows = {
    current: (binding_id: string, subject: string) -> (string?, string?),
    grant: (binding_id: string, approval_id: string, proposal_digest: string, traits: {string}) -> string?,
}
-- resolve reads whether each app trait of a request is still the one it
-- declared, before the decision's transaction.
type Resolved = {refused: string?}
function M.resolve(payload: Object): Resolved
    for _, raw in ipairs(bounds.array(payload.declarations, 16) or {}) do
        local declared, invalid = agent_trait.declaration(raw)
        if not declared then return {refused = "INVALID_STATE: " .. tostring(invalid)} end
        local live, err = trait_access.review(declared)
        if not live then return {refused = "DENIED: " .. (err or "person re-approval required")} end
    end
    return {}
end
-- decided grants the traits the person approved to the binding that asked. The
-- binding must still admit calls under the configuration the person reviewed.
function M.decided(rows: AccessRows, issue: grants.Issue, request: ended.Ended, resolved: Resolved?): string?
    if request.outcome ~= "approved" then return nil end
    if not resolved then return "INTERNAL: the access request was not resolved before its decision" end
    if resolved.refused then return resolved.refused end
    local payload = request.payload
    local binding, subject = bounds.id(payload.binding_id), bounds.id(payload.subject)
    local capability = bounds.object(payload.capability)
    local scope = capability and bounds.object(capability.scope)
    local traits = scope and bounds.ids(scope.traits, true)
    if not binding or subject ~= request.requester_id or not traits or #traits == 0 then return "INVALID_STATE: the access request is malformed" end
    local digest, refused = rows.current(binding, request.requester_id)
    if not digest then return refused or "DENIED: agent binding is no longer current" end
    if digest ~= payload.configuration_digest then return "CONFLICT: MCP declaration changed" end
    -- An agent session's access lasts for the session: the bindings its
    -- restarts admit carry it, as do extension traits for any subject.
    local session = bounds.id(payload.session_ref)
    local lasting = session ~= nil and session:match("^bs:") ~= nil
    for _, raw in ipairs(bounds.array(payload.declarations, 16) or {}) do
        local declared = agent_trait.declaration(raw)
        lasting = lasting or (declared ~= nil and (#(declared.listens or {}) > 0 or #(declared.hooks or {}) > 0))
    end
    table.sort(traits)
    local problem = issue({domain = "gateway_access", audience = binding,
        terms = lasting and {kind = "session", session_ref = session, time_basis = "absolute"} or {kind = "binding", time_basis = "absolute"},
        metadata = {binding_id = binding, configuration_digest = digest, traits = traits}})
    return problem or rows.grant(binding, request.approval_id, request.proposal_digest, traits)
end
return M

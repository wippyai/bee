local sql = require("sql")
local hash = require("hash")
local security = require("security")
local grants = require("grants")
local bounds = require("bounds")
local canonical = require("canonical")
local resources = require("resources")
local M = {}
M.VERSION = 2
-- RELAY is the permission to ask on behalf of the session a request names
-- as its origin; that session then hears the request's outcome.
M.RELAY = "bee.approvals.relay_session"
type Object = {[string]: unknown}
type Contract = {value: Object, encoded: string, reviewed_digest: string, requesting_session: string?}
-- requesting_session: the agent session a request speaks for, the requester
-- itself when it is a session, or the origin session a permitted relay names.
local function requesting_session(actor: string, origin: Object): string?
    if actor:match("^bs:") then return actor end
    local session = bounds.id(origin.session_id)
    if session and session:match("^bs:") and security.can(M.RELAY, session) then return session end
    return nil
end
function M.principal(actor: string): Object
    local current = security.actor()
    local definition: string? = nil
    local kind: string? = nil
    if current and current:id() == actor then
        local metadata = bounds.object(current:meta())
        definition = metadata and bounds.id(metadata.definition_id) or nil
        kind = metadata and metadata.actor_kind == "bee_owner" and "bee_owner" or nil
    end
    return {actor_id = actor, definition_id = definition, actor_kind = kind, provenance = "authenticated_local_actor"}
end
function M.prepare(actor: string, request: Object, proposal: Object, proposal_digest: string, policy: resources.Policy): (Contract?, string?)
    if request.contract_version ~= nil and request.contract_version ~= M.VERSION then return nil, "unsupported approval contract version" end
    local subject = bounds.object(request.subject == nil and {principal_id = actor} or request.subject)
    if not subject or bounds.fields(subject, {"principal_id", "audience"}) or not bounds.id(subject.principal_id) then return nil, "subject needs a principal_id and optional audience" end
    if subject.audience ~= nil and not bounds.id(subject.audience) then return nil, "subject audience is invalid" end
    local origin = bounds.object(request.origin == nil and {} or request.origin)
    if not origin or bounds.fields(origin, {"app_id", "session_id", "thread_id", "action_id", "attempt_id", "instance_id"}) then return nil, "origin is invalid" end
    for _, value in pairs(origin) do if not bounds.id(value) then return nil, "origin identifiers are invalid" end end
    local scope = bounds.object(request.scope == nil and {type = "exact", parameters = proposal} or request.scope)
    local scope_type = scope and bounds.id(scope.type) or nil
    local parameters = scope and bounds.object(scope.parameters) or nil
    if not scope or not scope_type or not parameters or bounds.fields(scope, {"type", "parameters", "adapter_version", "adapter_digest"}) then return nil, "scope needs registered type and parameters" end
    local registered, scope_error = resources.scope(scope_type)
    if not registered then return nil, scope_error end
    if scope.adapter_version ~= nil and scope.adapter_version ~= registered.version then return nil, "scope adapter version differs" end
    if scope.adapter_digest ~= nil and scope.adapter_digest ~= registered.digest then return nil, "scope adapter digest differs" end
    scope = {type = scope_type, parameters = parameters, adapter_version = registered.version, adapter_digest = registered.digest, match = "exact"}
    local evidence, evidence_error = bounds.array(request.evidence == nil and {} or request.evidence, 64)
    if not evidence then return nil, tostring(evidence_error or "evidence must be a list") end
    for _, raw in ipairs(evidence) do
        local ref = bounds.object(raw)
        local digest = ref and bounds.text(ref.digest, 64) or nil
        if not ref or bounds.fields(ref, {"ref", "digest", "kind"}) or not bounds.id(ref.ref) or not digest or #digest ~= 64 or not digest:match("^[0-9a-f]+$") then return nil, "evidence requires a reference and sha256 digest" end
        if ref.kind ~= nil and not bounds.id(ref.kind) then return nil, "evidence kind is invalid" end
    end
    local presentation = request.presentation == nil and "inbox" or bounds.member(request.presentation, {"inline", "dialog", "inbox"})
    if not presentation then return nil, "presentation must be inline, dialog or inbox" end
    local value: Object = {requester = M.principal(actor), subject = subject, origin = origin,
        provenance = {kind = "authenticated_local", requester = actor}, action = proposal, action_digest = proposal_digest,
        proposal_revision = proposal.revision, scope = scope, evidence = evidence, presentation = presentation,
        prompt = request.prompt, response_schema = request.response_schema or {}, policy_snapshot = policy,
        policy_digest = hash.sha256(canonical.encode(policy) or ""),
        reviewed_required = request.subject ~= nil or request.scope ~= nil or request.evidence ~= nil}
    local encoded, encode_error = canonical.encode(value, 32768)
    if not encoded then return nil, tostring(encode_error) end
    local reviewed, hash_error = hash.sha256(encoded)
    if not reviewed or hash_error then return nil, "reviewed digest failed" end
    return {value = value, encoded = encoded, reviewed_digest = reviewed,
        requesting_session = requesting_session(actor, origin)}, nil
end
-- Fetched holds what several requests are decoded with: their grants, read in
-- one query, and the host's policies once a request needs them, so a listing
-- neither queries nor scans the registry per request.
type Fetched = {grants: {[string]: {unknown}}, policies: {[string]: resources.Policy}?}
function M.fetch(tx: sql.Transaction, ids: {string}): (Fetched?, string?)
    local fetched: Fetched = {grants = {}}
    if #ids == 0 then return fetched, nil end
    local rows, err = tx:query("SELECT * FROM bee_approval_grants WHERE approval_id IN (" .. string.rep("?,", #ids):sub(1, -2) .. ")", ids)
    if not rows or err then return nil, "read lifecycle records" end
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        local id = row and bounds.id(row.approval_id)
        if id then fetched.grants[id] = fetched.grants[id] or {}; table.insert(fetched.grants[id], raw) end
    end
    return fetched, nil
end
function M.grants(tx: sql.Transaction, approval_id: string, fetched: Fetched?): ({unknown}?, string?)
    if fetched then return fetched.grants[approval_id] or {}, nil end
    local rows, grant_error = tx:query("SELECT * FROM bee_approval_grants WHERE approval_id = ?", {approval_id})
    if not rows or grant_error then return nil, "read lifecycle records" end
    return rows, nil
end
-- decide writes the immutable decision of a request being decided and, for an
-- approved permission no owner's rows carry, the grant its requester may use
-- once, unless a window grant already covers it.
type Decided = {approval_id: string, revision: integer, decision: string, actor: string, reason: string, at: string,
    owned: boolean, window_id: string?, assurance: Object?, once_until_ms: integer}
function M.decide(tx: sql.Transaction, row: Object, decided: Decided): (string?, string?)
    local decision_id = decided.approval_id .. ":decision:" .. tostring(decided.revision)
    local principal = M.principal(decided.actor)
    local grant_id = decided.approval_id .. ":grant"
    local kind = decided.decision == "denied" and "deny" or (row.request_kind == "question" and "answer" or (decided.window_id and "allow_grant" or "allow_once"))
    if kind == "allow_once" and decided.owned then
        local granted, read_error = grants.read(tx, grant_id)
        if read_error then return nil, read_error end
        if granted then kind = "allow_grant" end
    elseif kind == "allow_once" then
        local contract = bounds.object(row.contract)
        local subject, scope = contract and bounds.object(contract.subject), contract and bounds.object(contract.scope)
        if not subject or not scope then return nil, "decision grant authority is corrupt" end
        local create_error = grants.create(tx, {grant_id = grant_id, approval_id = decided.approval_id, decision_id = decision_id,
            domain = "decision", owner_node = tostring(row.owner_node), workspace_id = tostring(row.workspace_id), requester_id = tostring(row.requester_id),
            granted_by = decided.actor, granted_definition = bounds.id(principal.definition_id), subject = subject, scope = scope,
            terms = {kind = "once", time_basis = "absolute"}, provenance = {kind = "decision", approval_id = decided.approval_id, reviewed_digest = row.reviewed_digest},
            metadata = {}, state = "active", revision = 1, used = 0, until_ms = decided.once_until_ms, max_uses = 1, created_at = decided.at})
        if create_error then return nil, create_error end
    end
    return canonical.encode({decision_id = decision_id, revision = decided.revision, kind = kind, decider = principal,
        reviewed_revision = decided.revision - 1, reason = decided.reason, assurance = decided.assurance or {kind = "policy_decision"}}, 8192)
end
return M

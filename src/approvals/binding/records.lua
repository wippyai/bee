-- MIT. Records for the approvals authority.
local sql = require("sql")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
local values = require("values")
local resources = require("resources")
local store = require("store")
local windows = require("windows")
local lifecycle = require("lifecycle")
local handlers = require("handlers")
local part_model = require("part_model")
local part_values = require("part_values")
local states = require("states")
local M = {}
type Object = part_model.Object
type Decision = part_model.Decision
type DecisionRecord = part_model.DecisionRecord
type Row = part_model.Row
type ApprovalView = part_model.ApprovalView
local DECISION_KINDS = {"allow_once", "allow_grant", "deny", "answer"}
local text = part_values.text
local digest_of = part_values.digest_of
local function decision_view(row: Row): {unknown}
    local d = row.decision_record
    if not d then return {} end
    return {{decision_id = d.decision_id, approval_id = row.approval_id, revision = d.revision,
        kind = d.kind, decider_json = canonical.encode(d.decider), reviewed_digest = row.reviewed_digest,
        reviewed_revision = d.reviewed_revision, reason = d.reason,
        assurance_json = canonical.encode(d.assurance), response_json = row.response_json,
        created_at = row.decided_at}}
end
function M.view(row: Row): ApprovalView
    return {request_digest = row.request_digest, lifecycle_records = {decisions = decision_view(row), grants = row.lifecycle_grants}, contract_version = row.contract_version, contract = row.contract, reviewed_digest = row.reviewed_digest, effect = row.effect, window_grant = row.window_grant, allowed_by_grant = row.allowed_by_grant, window_max_ttl_ms = row.window_max_ttl_ms, reallow = row.reallow, approval_id = row.approval_id, owner_node = row.owner_node, workspace_id = row.workspace_id,
        requesting_session = row.requesting_session,
        requester_id = row.requester_id, request_kind = row.request_kind, policy = row.policy, proposal = row.proposal, proposal_digest = row.proposal_digest,
        prompt = row.prompt, response_schema = row.response_schema, thread_id = row.thread_id, binding = row.binding, revision = row.revision, state = row.state,
        decision = row.decision, decider_id = row.decider_id, decided_at = row.decided_at, response = row.response,
        effect_completed_at = row.effect_completed_at,
        effect_result = row.effect_result,
        expires_at = row.expires_at, created_at = row.created_at, updated_at = row.updated_at}
end
local function policies_of(fetched: lifecycle.Fetched?): ({[string]: resources.Policy}?, string?)
    if fetched and fetched.policies then return fetched.policies, nil end
    local policies, err = resources.policies()
    if fetched then fetched.policies = policies end
    return policies, err
end
local function proposal_of(value: unknown): (Object?, string?, string?, string?)
    local object = bounds.object(value)
    if not object then return nil, nil, nil, "proposal must be an object" end
    local unknown_field = bounds.fields(object, {"kind", "ref", "revision", "action_id", "input_digest", "payload"})
    if unknown_field then return nil, nil, nil, "proposal: " .. unknown_field end
    local kind = bounds.member(object.kind, part_model.PROPOSAL_KINDS)
    if not kind then return nil, nil, nil, "proposal kind must be operation or attempt" end
    local ref, revision = bounds.id(object.ref), bounds.id(object.revision)
    if not ref then return nil, nil, nil, "proposal ref is not an identifier" end
    if not revision then return nil, nil, nil, "proposal revision is not an identifier" end
    local action_id, action_valid = values.optional_id(object, "action_id")
    if not action_valid then return nil, nil, nil, "proposal action_id is not an identifier" end
    if action_id and kind ~= "attempt" then return nil, nil, nil, "proposal action_id belongs to an attempt proposal" end
    local input_digest: string? = nil
    if object.input_digest ~= nil then
        input_digest = text(object.input_digest)
        if not input_digest or not input_digest:match("^%x+$") or #input_digest ~= 64 then return nil, nil, nil, "proposal input_digest must be a sha256 hex digest" end
    end
    local payload = bounds.object(object.payload == nil and {} or object.payload)
    if not payload then return nil, nil, nil, "proposal payload must be an object" end
    local proposal: Object = {kind = kind, ref = ref, revision = revision, action_id = action_id, input_digest = input_digest, payload = payload}
    local digest, encoded, digest_error = digest_of(proposal, part_model.MAX_PROPOSAL_BYTES)
    if not digest or not encoded then return nil, nil, nil, "proposal: " .. tostring(digest_error) end
    return proposal, digest, encoded, nil
end
local function stored(raw: Object, key: string): unknown
    local encoded = raw[key]
    return type(encoded) == "string" and json.decode(encoded) or nil
end
-- decision_of reads the immutable decision embedded in a decided request.
local function decision_of(raw: Object, approval_id: string, revision: integer): DecisionRecord?
    local d = bounds.object(stored(raw, "decision_json"))
    local id, at = d and bounds.id(d.decision_id), d and bounds.integer(d.revision)
    local kind, decider = d and bounds.member(d.kind, DECISION_KINDS), d and bounds.object(d.decider)
    local assurance = d and bounds.object(d.assurance)
    if not d or not id or not at or at < 2 or at > revision or id ~= approval_id .. ":decision:" .. tostring(at) or not kind
        or not decider or decider.actor_id ~= raw.decider_id or type(d.reason) ~= "string" or not assurance then return nil end
    return {decision_id = id, revision = at, kind = kind, decider = decider, reviewed_revision = at - 1, reason = tostring(d.reason), assurance = assurance}
end
-- decode_row types one stored request. The store writes every column itself,
-- so a row that does not read back as it was written is corrupt.
local function decode_row(value: unknown, tx: sql.Transaction, fetched: lifecycle.Fetched?): (Row?, string?)
    local raw = bounds.object(value)
    if not raw then return nil, "approval row is not an object" end
    local approval_id, owner_node, workspace_id = bounds.id(raw.approval_id), bounds.id(raw.owner_node), bounds.id(raw.workspace_id)
    local requester_id, policy = bounds.id(raw.requester_id), bounds.id(raw.policy)
    local kind, state = states.request_kind(raw.request_kind), states.approval_state(raw.state)
    local revision, expires_ms = bounds.integer(raw.revision), bounds.integer(raw.expires_ms)
    local proposal, prompt = bounds.object(stored(raw, "proposal_json")), values.content(stored(raw, "prompt_json"))
    local response_schema, contract = bounds.object(stored(raw, "response_schema_json")), bounds.object(stored(raw, "contract_json"))
    if not approval_id or not owner_node or not workspace_id or not requester_id or not policy or not kind or not state
        or not revision or not expires_ms or not proposal or not prompt or not response_schema or not contract
        or raw.contract_version ~= lifecycle.VERSION then return nil, "approval row is corrupt" end
    local decision: Decision? = nil
    if raw.decision == "approved" then decision = "approved" elseif raw.decision == "denied" then decision = "denied" end
    local decision_record = state == "decided" and decision_of(raw, approval_id, revision) or nil
    if state == "decided" and (not decision or not decision_record) then return nil, "approval decision is corrupt" end
    local result: Object? = nil
    if raw.effect_state ~= nil then
        result = bounds.object(stored(raw, "effect_result_json"))
        if not result then return nil, "approval outcome is corrupt" end
    end
    -- The window scope matters to a pending request, which may be allowed by
    -- an earlier window, and to a decided request holding one.
    local owned = handlers.find(proposal.ref) ~= nil
    local grant: windows.Grant? = nil
    local prior = false
    if raw.window_grant_id ~= nil then
        local loaded, read_error = store.window(tx, tostring(raw.window_grant_id))
        if not loaded then return nil, read_error or "approval window is missing" end
        grant = loaded
    elseif state == "pending" and not owned then
        local digest, scope_error = windows.scope_digest(proposal)
        if not digest then return nil, scope_error end
        local previous, previous_error = store.matching_windows(tx, owner_node, workspace_id, requester_id, policy, digest)
        if not previous then return nil, previous_error end
        prior = #previous > 0
    end
    -- A window lasts at most as long as the policy allows, and only a permission
    -- whose exact proposal is all the person reviews can have one.
    local maximum = 0
    if kind == "permission" and not owned and contract.reviewed_required ~= true then
        local policies, policies_error = policies_of(fetched)
        if not policies then return nil, policies_error end
        maximum = policies[policy] and policies[policy].max_ttl_ms or 0
    end
    local granted, grants_error = lifecycle.grants(tx, approval_id, fetched)
    if not granted then return nil, grants_error end
    return {lifecycle_grants = granted, decision_record = decision_record, contract_version = lifecycle.VERSION, contract = contract,
        reviewed_digest = tostring(raw.reviewed_digest), effect = result and {state = raw.effect_state, receipt = result} or nil,
        window_grant = grant, allowed_by_grant = bounds.id(raw.allowed_by_grant), window_max_ttl_ms = maximum, reallow = prior,
        approval_id = approval_id, owner_node = owner_node, workspace_id = workspace_id, requester_id = requester_id,
        requester_key = tostring(raw.requester_key), request_digest = tostring(raw.request_digest), request_kind = kind, policy = policy,
        proposal = proposal, proposal_digest = tostring(raw.proposal_digest), prompt = prompt, response_schema = response_schema,
        thread_id = bounds.id(raw.thread_id), binding = bounds.object(stored(raw, "binding_json")), revision = revision, state = state,
        decision = decision, decider_id = bounds.id(raw.decider_id), decided_at = bounds.timestamp(raw.decided_at),
        response_json = type(raw.response_json) == "string" and raw.response_json or nil, response = stored(raw, "response_json"),
        expires_ms = expires_ms, expires_at = tostring(raw.expires_at), created_at = tostring(raw.created_at), updated_at = tostring(raw.updated_at),
        effect_completed_at = bounds.timestamp(raw.effect_completed_at), effect_result = result, requesting_session = bounds.id(raw.requesting_session)}, nil
end
local function load(tx: sql.Transaction, approval_id: string): (Row?, string?)
    local raw, err = store.request(tx, approval_id)
    if err then return nil, err end
    if raw == nil then return nil, nil end
    return decode_row(raw, tx)
end
M.decode_row = decode_row
M.load = load
M.proposal_of = proposal_of
return M

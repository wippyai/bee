-- MIT. Projections for the approvals authority.
local sql = require("sql")
local bounds = require("bounds")
local canonical = require("canonical")
local store = require("store")
local logger = require("logger")
local ingress = require("ingress")
local lifecycle = require("lifecycle")
local part_model = require("part_model")
local part_authority = require("part_authority")
local part_records = require("part_records")
local part_values = require("part_values")
local handlers = require("handlers")
local M = {}
type Object = part_model.Object
type Row = part_model.Row
local stamp = part_values.stamp
local text = part_values.text
local load = part_records.load
-- The thread projection names the outcome: a decision by its value, a
-- withdrawal as cancelled.
local function thread_state(state: string, decision: string?): string
    if state == "decided" then return decision or "denied" end
    if state == "withdrawn" then return "cancelled" end
    return state
end
-- What a thread may be when a decision reaches it that leaves nobody there to
-- tell. Any other refusal is a fault that rolls the decision back.
local UNREACHABLE: {[string]: boolean} = {NOT_FOUND = true, INVALID_STATE = true, LIMIT_EXCEEDED = true}
-- record_thread commits one record of the change to its thread, with it.
local function record_thread(tx: sql.Transaction, row: Row, event_id: string, kind: ingress.Kind, body: Object): string?
    local thread_id = text(row.thread_id)
    if not thread_id then return nil end
    local binding = row.binding
    local context: Object? = nil
    if binding and binding.attempt_id then context = {action_id = binding.action_id, attempt_id = binding.attempt_id} end
    local result = ingress.project(tx, part_model.WORKER_NAME, {thread_id = thread_id, event_id = event_id, kind = kind, body = body, context = context})
    if result.ok then return nil end
    if not UNREACHABLE[tostring(result.code)] then return "STORAGE: record approval in its thread: " .. tostring(result.message) end
    logger:warn("Approval change not recorded in its thread", {approval_id = row.approval_id, thread_id = thread_id, code = result.code, cause = result.message})
    return nil
end
-- A transition record owes nobody anything: only a message commit creates
-- the recipient obligation the delivery layer carries. So the outcome is
-- also addressed to the requester, who is the thread member that asked.
local function notice_of(row: Row, revision: integer, outcome: string): Object
    local approval_id = text(row.approval_id) or ""
    return {message_id = approval_id .. ":" .. tostring(revision) .. ":notice", message_kind = "notification",
        recipient_ids = {text(row.requester_id) or ""}, content = {text = "Approval " .. approval_id .. " is " .. outcome .. "."}}
end
-- record_change commits the thread records of one revision with it. Every
-- terminal outcome is announced, a denial and an expiry as much as an
-- approval: what leaves an agent waiting is not the refusal but the silence.
local function record_change(tx: sql.Transaction, row: Row, revision: integer, state: string, decision: string?, body: Object): string?
    local event_id = row.approval_id .. ":" .. tostring(revision)
    local problem = record_thread(tx, row, event_id, state == "pending" and "approval.request" or "approval.transition", body)
    if problem or state == "pending" then return problem end
    return record_thread(tx, row, event_id .. ":notice", "message", notice_of(row, revision, thread_state(state, decision)))
end
local function transition_body(row: Row, state: string, decision: string?, decider: string?, response: unknown, reason: string): Object
    return {approval_id = row.approval_id, expected_revision = row.revision, state = thread_state(state, decision), decider_id = decider, response = response, reason = reason}
end
-- commit_owner lets the owner of the request's operation write its rows for
-- the outcome in this transaction and returns that owner. resolved is what the
-- owner read of the world before the transaction began.
local function commit_owner(tx: sql.Transaction, row: Row, outcome: string, decider: string?, response: unknown, now: integer, resolved: handlers.Resolved?): (handlers.Handler?, string?)
    local owner = handlers.find(row.proposal.ref)
    if not owner then return nil, nil end
    local problem = owner.commit(tx, {approval_id = row.approval_id, owner_node = row.owner_node, workspace_id = row.workspace_id,
        requester_id = row.requester_id, requester_definition = bounds.id((bounds.object(row.contract.requester) or {}).definition_id), outcome = outcome, decider_id = decider,
        decider_definition = decider and part_authority.authenticated_definition(decider) or nil,
        decision_id = row.approval_id .. ":decision:" .. tostring(row.revision + 1), operation = tostring(row.proposal.ref),
        input_digest = text(row.proposal.input_digest), payload = bounds.object(row.proposal.payload) or {}, proposal = row.proposal,
        proposal_digest = row.proposal_digest, reviewed_digest = row.reviewed_digest, response = response, at = stamp(now)}, resolved)
    return owner, problem
end
-- Moves one pending request to a terminal state at the next revision.
local function settle(tx: sql.Transaction, row: Row, state: string, decision: string?, decider: string?, response: unknown, actor: string, reason: string, now: integer, window_id: string?, assurance: Object?, resolved: handlers.Resolved?): (Row?, string?)
    local approval_id = text(row.approval_id) or ""
    local revision = row.revision + 1
    local body = transition_body(row, state, decision, decider, response, reason)
    local owner, refused = commit_owner(tx, row, decision or state, decider, response, now, resolved)
    if refused then return nil, refused end
    local decision_json: string? = nil
    if state == "decided" and decision then
        local snapshot = bounds.object(row.contract.policy_snapshot)
        local recorded, decide_error = lifecycle.decide(tx, part_records.view(row), {approval_id = approval_id, revision = revision, decision = decision,
            actor = actor, reason = reason, at = stamp(now), owned = owner ~= nil or row.proposal.ref == "bee.approvals:confirmation", window_id = window_id, assurance = assurance,
            once_until_ms = now + (snapshot and bounds.integer(snapshot.max_ttl_ms) or part_model.DEFAULT_TTL_MS)})
        if not recorded then return nil, decide_error end
        decision_json = recorded
    end
    local change_error = record_change(tx, row, revision, state, decision, body)
    if change_error then return nil, change_error end
    local response_json: string? = nil
    if response ~= nil then
        local encoded, encode_error = canonical.encode(response)
        if not encoded then return nil, "encode approval response: " .. tostring(encode_error) end
        response_json = encoded
    end
    local decided_at: string? = nil
    if state == "decided" then decided_at = stamp(now) end
    -- The asking session hears an approval whose work an owner still has to do
    -- when that work is done.
    local notice = row.requesting_session ~= nil and not (decision == "approved" and owner ~= nil and owner.worker ~= nil)
    local update_error = store.transition(tx, approval_id, revision, state, decision, decider, decided_at, response_json, decision_json, stamp(now), notice)
    if update_error then return nil, update_error end
    return load(tx, approval_id)
end
-- Returns the current row and whether this call enforced the deadline.
local function expire_if_due(tx: sql.Transaction, row: Row, now: integer): (Row?, string?, boolean)
    if row.state ~= "pending" or row.expires_ms > now then return row, nil, false end
    local settled, err = settle(tx, row, "expired", nil, nil, nil, row.owner_node, "deadline passed at the owner", now)
    return settled, err, settled ~= nil
end
M.expire_if_due = expire_if_due
M.record_change = record_change
M.settle = settle
return M

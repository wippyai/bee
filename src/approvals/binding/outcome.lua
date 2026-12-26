-- MIT. An owner reports what became of a decision its rows carried out, in
-- the transaction that settles those rows.
local sql = require("sql")
local json = require("json")
local hash = require("hash")
local grants = require("grants")
local bounds = require("bounds")
local canonical = require("canonical")
local store = require("store")
local M = {}
type State = "succeeded" | "failed" | "canceled"
function M.report(tx: sql.Transaction, approval_id: string, state: State, result: {[string]: unknown}, at: string): string?
    local encoded, encode_error = canonical.encode(result, 8192)
    if not encoded then return encode_error or "encode approval outcome" end
    return store.complete(tx, approval_id, state, encoded, at)
end
-- Decision is the person's approval of one request, as its requester may act
-- on it: read in the transaction that acts, so a changed request is never used.
type Decision = {approval_id: string, workspace_id: string, proposal: {[string]: unknown}, decision_id: string,
    decider_id: string, decider_definition: string?, decided_at: string}
local function approved(tx: sql.Transaction | sql.DB, approval_id: string, workspace_id: string, requester_id: string): (Decision?, string?)
    local rows, err = tx:query([[SELECT state, decision, proposal_json, decision_json, decided_at FROM bee_approval_requests
        WHERE approval_id = ? AND workspace_id = ? AND requester_id = ?]], {approval_id, workspace_id, requester_id})
    if not rows or err then return nil, "STORAGE: read person approval: " .. tostring(err) end
    if #rows ~= 1 then return nil, "NOT_FOUND: this caller asked no such request here" end
    if rows[1].state == "pending" then return nil, "CONFLICT: the request is still pending in Needs you" end
    if rows[1].decision ~= "approved" then return nil, "DENIED: the person has not approved this request (" .. tostring(rows[1].decision or rows[1].state) .. ")" end
    local proposal = bounds.object(json.decode(tostring(rows[1].proposal_json)))
    local record = bounds.object(json.decode(tostring(rows[1].decision_json)))
    local decider = record and bounds.object(record.decider)
    local decision_id, decider_id = record and bounds.id(record.decision_id), decider and bounds.id(decider.actor_id)
    local decided_at = bounds.timestamp(rows[1].decided_at)
    if not proposal or not decider or not decision_id or not decider_id or not decided_at then return nil, "STORAGE: person approval is corrupt" end
    return {approval_id = approval_id, workspace_id = workspace_id, proposal = proposal, decision_id = decision_id,
        decider_id = decider_id, decider_definition = bounds.id(decider.definition_id), decided_at = decided_at}, nil
end
-- spend uses the approval's one grant on the caller's operation, with the
-- rows of that operation. A revoked or expired approval grants nothing.
function M.spend(tx: sql.Transaction, approval_id: string, workspace_id: string, requester_id: string, operation: string, now: integer): (Decision?, string?)
    local decision, refused = approved(tx, approval_id, workspace_id, requester_id)
    if not decision then return nil, refused end
    local grant, read_error = grants.read(tx, approval_id .. ":grant")
    if not grant or grant.workspace_id ~= workspace_id then return nil, read_error or "DENIED: the approval grants no use" end
    local digest, encode_error = canonical.encode(decision.proposal)
    local measured = digest and hash.sha256(digest)
    if not measured then return nil, "STORAGE: " .. tostring(encode_error or "measure approved operation") end
    local replayed, use_error = grants.use(tx, grant, operation, measured, grant.revision, requester_id, now)
    if replayed == nil then return nil, use_error end
    return decision, nil
end
return M

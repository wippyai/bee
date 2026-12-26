-- MIT. What a revoked grant ends: the attempts that hold it or rest on it.
-- It runs in the transaction that revokes, and only changes their rows;
-- supervision reads those rows and stops the processes.
local sql = require("sql")
local bounds = require("bounds")
local store = require("store")
local M = {}
local RESTING = [[SELECT attempt_id, execution_state FROM bee_attempts WHERE execution_state IN ('intended', 'starting', 'running') AND (
    json_extract(trust_json, '$.grant_id') = ? OR json_extract(trust_json, '$.parent_grant_id') = ?
    OR attempt_id IN (SELECT requester_id FROM bee_approval_grants WHERE domain = 'attempt' AND (grant_id = ? OR json_extract(provenance_json, '$.approving_grant_id') = ?)))]]
function M.revoked(tx: sql.Transaction | sql.DB, grant_id: string, what: string): string?
    local rows, read_error = tx:query(RESTING, {grant_id, grant_id, grant_id, grant_id})
    if not rows then return "read attempts of a revoked grant: " .. tostring(read_error) end
    for _, row in ipairs(rows) do
        local id = bounds.id(row.attempt_id)
        if not id then return "attempt identity is corrupt" end
        local waiting = row.execution_state == "intended"
        local changed = store.change(tx, id, {change = waiting and "revoke_unstarted" or "revoke",
            evidence = {kind = waiting and "child.not_started" or "grant.revoked", detail = what .. " was revoked"}})
        if not changed.ok then return tostring(changed.code) .. ": " .. tostring(changed.message) end
    end
    return nil
end
return M

-- MIT. What ends the attempts that rest on something taken back: a revoked
-- grant they hold, a credential they were given that got another source or
-- value. It runs in the transaction that takes it back, and only changes their
-- rows; supervision reads those rows and stops the processes.
local sql = require("sql")
local bounds = require("bounds")
local store = require("store")
local M = {}
type Store = sql.Transaction | sql.DB
-- An attempt that is stopping is already to end, unless it only waits for
-- what its ended agent left.
local LIVE = "SELECT attempt_id, execution_state FROM bee_attempts WHERE (execution_state IN ('intended', 'starting', 'running') OR (execution_state = 'stopping' AND exit_source IS NOT NULL)) AND "
local RESTING = LIVE .. [[(json_extract(trust_json, '$.grant_id') = ? OR json_extract(trust_json, '$.parent_grant_id') = ?
    OR attempt_id IN (SELECT requester_id FROM bee_approval_grants WHERE domain = 'attempt' AND (grant_id = ? OR json_extract(provenance_json, '$.approving_grant_id') = ?)))]]
local SECRET = LIVE .. "EXISTS (SELECT 1 FROM bee_attempt_texts t, json_each(t.body, '$.secrets') WHERE t.attempt_id = bee_attempts.attempt_id AND t.part = 'spec' AND "
local GIVEN = SECRET .. "json_extract(value, '$.workspace_id') = ? AND json_extract(value, '$.name') = ?)"
local HOLDING = SECRET .. "json_extract(value, '$.workspace_id') = ? AND json_extract(value, '$.source_ref') = ?)"
local function finish(tx: Store, statement: string, args: {unknown}, kind: string, detail: string): string?
    local rows, read_error = tx:query(statement, args)
    if not rows then return "read the attempts to end: " .. tostring(read_error) end
    for _, row in ipairs(rows) do
        local id = bounds.id(row.attempt_id)
        if not id then return "attempt identity is corrupt" end
        local waiting = row.execution_state == "intended"
        local changed = store.change(tx, id, {change = waiting and "revoke_unstarted" or "revoke",
            evidence = {kind = waiting and "child.not_started" or kind, detail = detail}})
        if not changed.ok then return tostring(changed.code) .. ": " .. tostring(changed.message) end
    end
    return nil
end
-- A grant ends when it is revoked and when its time is over.
function M.ended(tx: Store, grant_id: string, state: "revoked" | "expired", what: string): string?
    return finish(tx, RESTING, {grant_id, grant_id, grant_id, grant_id}, "grant." .. state, what .. (state == "revoked" and " was revoked" or " expired"))
end
local function replaced(name: string): string return "credential " .. name .. " was replaced; start the agent again to use the new one" end
function M.replaced_source(tx: Store, workspace_id: string, name: string): string?
    return finish(tx, GIVEN, {workspace_id, name}, "credential.replaced", replaced(name))
end
function M.replaced_value(tx: Store, workspace_id: string, source_ref: string, name: string): string?
    return finish(tx, HOLDING, {workspace_id, source_ref}, "credential.replaced", replaced(name))
end
return M

-- MIT. Hub changes the person approved and the gateway has yet to make. A row
-- is written by the decision and leaves with the change's outcome, so a crash
-- between the two leaves work the owner repeats under the same plan digest.
local sql = require("sql")
local bounds = require("bounds")
local clock = require("clock")
local database = require("database")
local transaction = require("transaction")
local outcome = require("outcome")
local M = {}
type Kind = "installation" | "publication"
type Change = {approval_id: string, binding_id: string}
type Rows = {add: (approval_id: string, kind: Kind, binding_id: string) -> string?}
function M.rows(tx: sql.Transaction): Rows
    return {add = function(approval_id: string, kind: Kind, binding_id: string): string?
        local _, err = tx:execute("INSERT INTO bee_gateway_hub_changes (approval_id, kind, binding_id) VALUES (?, ?, ?)", {approval_id, kind, binding_id})
        return err and "STORAGE: record approved Hub change: " .. tostring(err) or nil
    end}
end
-- pending lists the changes of one kind, or of either, still to be made.
function M.pending(kind: Kind?): ({Change}?, string?)
    local db, open_error = database.open()
    if not db then return nil, open_error end
    local rows, err = db:query("SELECT approval_id, binding_id FROM bee_gateway_hub_changes WHERE ? IS NULL OR kind = ? ORDER BY rowid LIMIT 64", {kind or sql.NULL, kind or sql.NULL})
    db:release()
    if not rows or err then return nil, "read approved Hub changes: " .. tostring(err) end
    local changes: {Change} = {}
    for _, row in ipairs(rows) do
        local id, binding = bounds.id(row.approval_id), bounds.id(row.binding_id)
        if not id or not binding then return nil, "approved Hub change is corrupt" end
        changes[#changes + 1] = {approval_id = id, binding_id = binding}
    end
    return changes, nil
end
-- finish records what became of the change and retires its row together.
function M.finish(approval_id: string, state: outcome.State, result: {[string]: unknown}): string?
    local db, open_error = database.open()
    if not db then return open_error end
    local settled = transaction.release(db, "gateway", transaction.write(db, "gateway", function(tx: sql.Transaction): transaction.Result
        local problem = outcome.report(tx, approval_id, state, result, clock.stamp(clock.milliseconds()))
        if problem then return transaction.failure("STORAGE", problem) end
        local _, err = tx:execute("DELETE FROM bee_gateway_hub_changes WHERE approval_id = ?", {approval_id})
        if err then return transaction.failure("STORAGE", "retire approved Hub change: " .. tostring(err)) end
        return transaction.success(true, false)
    end))
    return not settled.ok and (settled.message or "record Hub change outcome") or nil
end
return M

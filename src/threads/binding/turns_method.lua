-- MIT. What the agent's window and its permission hook read and record of the
-- turn they hold: each needs the Sessions owner's scope and names its turn by
-- the claim it was given.
local sql = require("sql")
local access = require("access")
local boundary = require("boundary")
local bounds = require("bounds")
local journal = require("journal")
local observation = require("observation")
local transaction = require("transaction")
local types = require("types")
local work_queries = require("work_queries")
local work_store = require("work_store")
type Result = transaction.Result
type Principal = access.Principal
type Object = {[string]: unknown}
type Operation = (sql.Transaction, Principal, Object) -> Result

local function run(fields: {string}, raw: unknown, operation: Operation, open: (sql.DB, transaction.Body) -> Result): types.Reply
    return boundary.run(function(db: sql.DB, _: string, request: unknown): Result
        local who, unknown_caller = access.sessions_principal()
        if not who then return transaction.failure("DENIED", tostring(unknown_caller)) end
        local input = bounds.object(request)
        if not input or bounds.fields(input, fields) then return transaction.failure("INVALID_ARGUMENT", "request must be an object with the exact fields for this operation") end
        return open(db, function(tx: sql.Transaction): Result return operation(tx, who, input) end)
    end, raw)
end

local function claimed(tx: sql.Transaction, who: Principal, input: Object): (work_store.Active?, Result?)
    local turn, claim = bounds.line(input.turn, 256), bounds.line(input.claim, 128)
    if not turn or not claim then return nil, transaction.failure("INVALID_ARGUMENT", "a turn is named with its claim") end
    return work_store.claimed(tx, who, turn, claim)
end

local M = {}

function M.turn_pull(raw: unknown): types.Reply
    return run({"turn", "claim"}, raw, function(tx: sql.Transaction, who: Principal, input: Object): Result
        local active, refused = claimed(tx, who, input)
        if not active then return assert(refused) end
        local checkpoint, corrupt = journal.checkpoint(active.turn.checkpoint_json)
        if corrupt then return transaction.failure("INTERNAL", corrupt) end
        return transaction.success({session = active.session.session_ref, phase = active.turn.phase, checkpoint = checkpoint}, false)
    end, transaction.read)
end

function M.turn_observation(raw: unknown): types.Reply
    return run({"turn", "claim", "operation_key", "observation", "checkpoint"}, raw, function(tx: sql.Transaction, who: Principal, input: Object): Result
        local observed, observation_error = observation.decode(input.observation)
        local key, checkpoint = bounds.line(input.operation_key, 128), bounds.object(input.checkpoint)
        if not observed or not key or (input.checkpoint ~= nil and not checkpoint) then
            return transaction.failure("INVALID_ARGUMENT", observation_error or "turn observation fields are invalid")
        end
        local active, refused = claimed(tx, who, input)
        if not active then return assert(refused) end
        return work_store.observe(tx, who, active, observed, checkpoint, key)
    end, transaction.write)
end

function M.operation_lookup(raw: unknown): types.Reply
    return run({"operation_key"}, raw, function(tx: sql.Transaction, who: Principal, input: Object): Result
        local key = bounds.line(input.operation_key, 128)
        if not key then return transaction.failure("INVALID_ARGUMENT", "operation_key is invalid") end
        local found, refused = work_queries.operation(tx, who, "operation_key", key)
        return refused or transaction.success(found, false)
    end, transaction.read)
end

return M

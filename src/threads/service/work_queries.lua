-- MIT. Work observations and history queries.
local sql = require("sql")
local journal = require("journal")
local transaction = require("transaction")
local bounds = require("bounds")
local commits = require("commits")
local part_session_store = require("part_session_store")
local part_work_records = require("part_work_records")
local M = {}
type Result = part_session_store.Result
type Row = part_session_store.Row
local failure = part_session_store.failure
local object = part_session_store.object
local has_only = part_session_store.has_only
local text = part_session_store.text
local ref = part_session_store.ref
local integer = part_session_store.integer
local authenticated = part_session_store.authenticated
local target_workspace = part_session_store.target_workspace
local missing_request = part_session_store.missing_request
local decode_json = part_session_store.decode_json
local MAX_REF_BYTES = part_work_records.MAX_REF_BYTES
type Work = journal.Work
local MAX_FEED_PAGE = 64
M.MAX_AWAITED_WORKS = 64

local function work_value(work: Work): (Row?, string?)
    local input, input_error = decode_json(work.input_json)
    if input_error then return nil, input_error end
    local value: Row = {work = work.work_ref, session = work.session_ref, sequence = work.sequence, revision = work.revision,
        phase = work.phase, input = input, input_digest = work.input_digest, output_schema = work.output_schema,
        sender = {kind = work.sender_kind, id = work.sender_id}, operation = work.operation_ref,
        created_at = work.created_at}
    local budget, budget_error = decode_json(work.budget_json)
    if budget_error or not object(budget) then return nil, "work budget is corrupt" end
    if next(object(budget) or {}) ~= nil then value.budgets = {turn = budget} end
    if work.result_json then
        local result, result_error = decode_json(work.result_json)
        if result_error then return nil, result_error end
        value.result = result
    end
    if work.uncertainty_json then
        local uncertainty, uncertainty_error = decode_json(work.uncertainty_json)
        if uncertainty_error then return nil, uncertainty_error end
        value.uncertainty = uncertainty
    end
    return value, nil
end

-- describe_work reads one work as work_describe reports it, with the thread
-- of its session.
local function describe_work(tx: sql.Transaction, work_ref: string, workspace: string): (Row?, string?, Result?)
    local work, query_error = journal.work(tx, work_ref, target_workspace(work_ref, workspace))
    if query_error then return nil, nil, transaction.storage_failure(query_error) end
    if not work then return nil, nil, failure("NOT_FOUND", "work does not exist") end
    local value, value_error = work_value(work)
    if not value then return nil, nil, failure("INTERNAL", value_error or "decode work") end
    local execution, execution_error = journal.work_execution(tx, work_ref)
    if execution_error then return nil, nil, transaction.storage_failure(execution_error) end
    if execution then
        value.cancelling = execution.cancellation_work_ref ~= nil
        if execution.cancellation_work_ref ~= nil and type(execution.cancellation_reason) == "string" then
            value.cancel_reason = execution.cancellation_reason
        end
        if execution.turn_ref ~= nil then
            value.turn = execution.turn_ref
            value.claim = execution.claim_token
            value.owner_epoch = execution.owner_epoch
            value.turn_phase = execution.turn_phase
            if type(execution.checkpoint_json) == "string" then
                local checkpoint, checkpoint_error = decode_json(execution.checkpoint_json)
                if checkpoint_error then return nil, nil, failure("INTERNAL", checkpoint_error) end
                value.checkpoint = checkpoint
            end
        end
    end
    local session, session_error = journal.session(tx, work.session_ref, nil)
    if session_error then return nil, nil, transaction.storage_failure(session_error) end
    if not session then return nil, nil, failure("INTERNAL", "work session does not exist") end
    return value, session.thread_id, nil
end

function M.work_describe(db: sql.DB, actor: string, request: unknown): Result
    local _, workspace, denied = authenticated(actor)
    if denied then return denied end
    local workspace = assert(workspace)
    local input = object(request)
    local work_ref = input and has_only(input, {work = true}) and ref(input.work) or nil
    if not work_ref then return missing_request() end
    return transaction.read(db, function(tx: sql.Transaction): Result
        local value, _, refused = describe_work(tx, work_ref, workspace)
        if not value then return refused or failure("INTERNAL", "work is unavailable") end
        return transaction.success(value, false)
    end)
end

-- A work has an outcome once it holds a result or uncertainty evidence.
local function has_outcome(value: Row): boolean
    return value.result ~= nil or value.uncertainty ~= nil
end

-- work_await reports the listed works once any of them has an outcome, or
-- when the wait ends with timed_out. Every change to a work commits a record
-- on its session's thread in the same transaction, so the wait wakes on those
-- threads' commits and reads again. It claims and changes nothing, and its
-- end cancels no work.
function M.work_await(db: sql.DB, actor: string, request: unknown): Result
    local _, workspace, denied = authenticated(actor)
    if denied then return denied end
    local workspace = assert(workspace)
    local input = object(request)
    if not input or not has_only(input, {works = true, wait_ms = true, transport_budget_ms = true}) then return missing_request() end
    local listed = bounds.dense_list(input.works, M.MAX_AWAITED_WORKS, "works")
    if not listed or #listed == 0 then
        return failure("INVALID_ARGUMENT", "works must list 1 to " .. tostring(M.MAX_AWAITED_WORKS) .. " work refs")
    end
    local works: {string} = {}
    local seen: {[string]: boolean} = {}
    for index, raw in ipairs(listed) do
        local work_ref = ref(raw)
        if not work_ref or seen[work_ref] then return failure("INVALID_ARGUMENT", "works must be distinct work refs") end
        seen[work_ref] = true
        works[index] = work_ref
    end
    local wait_ms = bounds.integer(input.wait_ms)
    if not wait_ms or wait_ms < 0 then return failure("INVALID_ARGUMENT", "wait_ms must be a nonnegative integer") end
    local budget: integer? = nil
    if input.transport_budget_ms ~= nil then
        budget = bounds.integer(input.transport_budget_ms)
        if not budget or budget < 0 then return failure("INVALID_ARGUMENT", "transport_budget_ms must be a nonnegative integer") end
    end
    local effective = commits.effective_wait(wait_ms, budget)
    local threads: {string} = {}
    -- read reports every work; the final read of a wait without an outcome
    -- reports timed_out.
    local function read(final: boolean): Result
        return transaction.read(db, function(tx: sql.Transaction): Result
            local values: {Row} = {}
            local reached = false
            local known: {[string]: boolean} = {}
            local found: {string} = {}
            for index, work_ref in ipairs(works) do
                local value, thread_id, refused = describe_work(tx, work_ref, workspace)
                if not value or not thread_id then return refused or failure("INTERNAL", "work is unavailable") end
                values[index] = value
                reached = reached or has_outcome(value)
                if not known[thread_id] then known[thread_id], found[#found + 1] = true, thread_id end
            end
            threads = found
            return transaction.success({works = values, timed_out = final and not reached}, false)
        end)
    end
    local function pending(result: Result): boolean
        if not result.ok then return false end
        local value = assert(object(result.value))
        if value.timed_out == true then return false end
        for _, work in ipairs(bounds.array(value.works, M.MAX_AWAITED_WORKS) or {}) do
            local row = object(work)
            if row and has_outcome(row) then return false end
        end
        return true
    end
    local first = read(effective == 0)
    if not pending(first) then return first end
    return commits.await(threads, effective, pending, read, function(message: string): Result
        return failure("INTERNAL", message)
    end)
end

function M.work_history(db: sql.DB, actor: string, request: unknown): Result
    local _, workspace, denied = authenticated(actor)
    if denied then return denied end
    local workspace = assert(workspace)
    local input = object(request)
    if not input or not has_only(input, {session = true, cursor = true, limit = true}) then return missing_request() end
    local session_ref = ref(input.session)
    local cursor: integer? = input.cursor == nil and 0 or integer(input.cursor)
    local limit: integer? = input.limit == nil and 64 or integer(input.limit)
    if not session_ref or not cursor or cursor < 0 or not limit or limit < 1 or limit > 64 then return missing_request() end
    return transaction.read(db, function(tx: sql.Transaction): Result
        local session, session_error = journal.session(tx, session_ref, target_workspace(session_ref, workspace))
        if session_error then return transaction.storage_failure(session_error) end
        if not session then return failure("NOT_FOUND", "session does not exist") end
        local rows, query_error = journal.work_history(tx, session_ref, cursor, limit + 1)
        if query_error or not rows then return transaction.storage_failure("read session work history") end
        local items: {Row} = {}
        local more = #rows > limit
        for index = 1, math.min(#rows, limit) do
            local row = rows[index]
            local input_value, decode_error = decode_json(tostring(row.input_json))
            if decode_error then return failure("INTERNAL", decode_error) end
            items[#items + 1] = {work = row.work_ref, sequence = row.sequence, input = input_value, created_at = row.created_at}
        end
        return transaction.success({items = items, next = more and items[#items].sequence or nil}, false)
    end)
end

M.failure = failure
M.object = object
M.has_only = has_only
M.text = text
M.ref = ref
M.integer = integer
M.authenticated = authenticated
M.target_workspace = target_workspace
M.missing_request = missing_request
M.decode_json = decode_json
M.MAX_REF_BYTES = MAX_REF_BYTES
M.MAX_FEED_PAGE = MAX_FEED_PAGE
M.work_value = work_value
M.describe_work = describe_work
M.has_outcome = has_outcome
return M

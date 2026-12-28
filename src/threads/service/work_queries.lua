-- MIT. What a principal reads of works and operations.
local sql = require("sql")
local access = require("access")
local journal = require("journal")
local transaction = require("transaction")
local commits = require("commits")
local records = require("records")
local record_values = require("record_values")
local work_store = require("work_store")
local M = {}
type Result = transaction.Result
type Row = {[string]: unknown}
type Principal = access.Principal
type Evidence = work_store.Evidence
type Sender = {kind: "session" | "principal", id: string}
type Described = {work: string, session: string, thread_id: string, sequence: integer, revision: integer, phase: string, input: unknown,
    input_digest: string, output_schema: string, sender: Sender, operation: string, created_at: string, result: work_store.Settled?,
    uncertainty: Evidence?, cancelling: boolean, turn: string?, claim: string?, checkpoint: Row?}
type Awaited = {works: {Described}, timed_out: boolean}
type Page = {items: {{work: string, sequence: integer, input: unknown, created_at: string}}, next: integer?}
type Operation = {found: boolean, operation_key: string?, operation: string?, operation_ref: string?, target: string?, committed_at: string?, receipt: Row?}
local failure = records.failure
local storage = transaction.statement_failure
M.MAX_AWAITED_WORKS = 64
M.MAX_HISTORY = 64

-- stored_result reads the result a work settled with, its usage counted.
local function stored_result(encoded: string): (work_store.Settled?, string?)
    local decoded, corrupt = records.decode_json(encoded)
    if corrupt then return nil, corrupt end
    local result = records.object(decoded)
    if not result then return nil, "stored work result is corrupt" end
    if result.state == "succeeded" then
        local used, invalid = record_values.usage(result.usage or {})
        if not used then return nil, "stored work usage is corrupt: " .. tostring(invalid) end
        result.usage = used
    end
    return result :: work_store.Settled, nil
end

function M.describe(tx: sql.Transaction, who: Principal, work_ref: string): (Described?, Result?)
    local work, query_error = journal.work(tx, work_ref, access.visible(who, work_ref))
    if not work then return nil, records.missing(query_error, "work") end
    local session, session_error = journal.session(tx, work.session_ref, nil)
    if not session then return nil, records.missing(session_error, "work session") end
    local execution, execution_error = journal.work_execution(tx, work_ref)
    if not execution then return nil, storage(execution_error or "read work execution") end
    local input, corrupt = records.decode_json(work.input_json)
    local value: Described = {work = work.work_ref, session = work.session_ref, thread_id = session.thread_id, sequence = work.sequence,
        revision = work.revision, phase = work.phase, input = input, input_digest = work.input_digest, output_schema = work.output_schema,
        sender = {kind = work.sender_kind, id = work.sender_id}, operation = work.operation_ref, created_at = work.created_at,
        cancelling = execution.cancellation_work_ref ~= nil}
    if work.result_json then
        local result, result_error = stored_result(work.result_json)
        value.result, corrupt = result, corrupt or result_error
    end
    if work.uncertainty_json then
        local evidence, evidence_error = records.decode_json(work.uncertainty_json)
        value.uncertainty, corrupt = evidence :: Evidence, corrupt or evidence_error
    end
    if execution.turn_ref ~= nil then
        value.turn, value.claim = tostring(execution.turn_ref), tostring(execution.claim_token)
        local checkpoint, checkpoint_error = journal.checkpoint(execution.checkpoint_json)
        value.checkpoint, corrupt = checkpoint, corrupt or checkpoint_error
    end
    if corrupt then return nil, failure("INTERNAL", corrupt) end
    return value, nil
end

-- Blocking is what a caller records while a read blocks: called with the time
-- it may block, it returns what releases the record, or why it was not made.
type Blocking = (integer) -> (() -> (), Result?)

-- await reports the listed works once any of them has a result or evidence
-- that its outcome is uncertain, or when the wait ends with timed_out. Every
-- change to a work commits a record on its session's thread, so the wait
-- wakes on those threads' commits and reads again. It changes nothing, and
-- its end cancels no work.
function M.await(db: sql.DB, who: Principal, works: {string}, wait_ms: integer, blocking: Blocking?): Result
    local threads: {string} = {}
    local reached = false
    local function read(final: boolean): Result
        return transaction.read(db, function(tx: sql.Transaction): Result
            local values: {Described} = {}
            local known: {[string]: boolean} = {}
            threads, reached = {}, false
            for index, work_ref in ipairs(works) do
                local value, refused = M.describe(tx, who, work_ref)
                if not value then return assert(refused) end
                values[index] = value
                reached = reached or value.result ~= nil or value.uncertainty ~= nil
                if not known[value.thread_id] then known[value.thread_id], threads[#threads + 1] = true, value.thread_id end
            end
            local awaited: Awaited = {works = values, timed_out = final and not reached}
            return transaction.success(awaited, false)
        end)
    end
    local function pending(result: Result): boolean
        return result.ok and not reached and not (result.value :: Awaited).timed_out
    end
    local effective = commits.effective_wait(wait_ms, nil)
    local first = read(effective == 0)
    if not pending(first) then return first end
    local release: (() -> ())? = nil
    if blocking then
        local recorded, refused = blocking(effective)
        if refused then return refused end
        release = recorded
    end
    local function wait(): Result
        return commits.await(threads, effective, pending, read, function(message: string): Result
            return failure("UNAVAILABLE", message)
        end)
    end
    if not release then return wait() end
    return commits.holding(release, wait)
end

function M.history(tx: sql.Transaction, who: Principal, session_ref: string, cursor: integer, limit: integer): (Page?, Result?)
    local session, session_error = journal.session(tx, session_ref, access.visible(who, session_ref))
    if not session then return nil, records.missing(session_error, "session") end
    local rows, query_error = journal.work_history(tx, session_ref, cursor, limit + 1)
    if not rows then return nil, storage(query_error or "read session work history") end
    local page: Page = {items = {}}
    for index = 1, math.min(#rows, limit) do
        local row = rows[index]
        local input, decode_error = records.decode_json(tostring(row.input_json))
        if decode_error then return nil, failure("INTERNAL", decode_error) end
        page.items[index] = {work = tostring(row.work_ref), sequence = records.integer(row.sequence) or 0, input = input, created_at = tostring(row.created_at)}
    end
    if #rows > limit then page.next = page.items[#page.items].sequence end
    return page, nil
end

-- operation is the receipt of one of the principal's own keyed operations.
function M.operation(tx: sql.Transaction, who: Principal, by: "operation_ref" | "operation_key", value: string): (Operation?, Result?)
    local row, query_error = journal.operation(tx, who.workspace, who.id, by, value)
    if query_error then return nil, storage(query_error) end
    if not row then
        if by == "operation_ref" then return nil, failure("NOT_FOUND", "operation does not exist") end
        return {found = false, operation_key = value}, nil
    end
    local receipt = records.object(records.decode_json(tostring(row.receipt_json)))
    if not receipt then return nil, failure("INTERNAL", "operation receipt is corrupt") end
    return {found = true, operation_key = tostring(row.operation_key), operation = tostring(row.operation), operation_ref = tostring(row.operation_ref),
        target = tostring(row.target_ref), committed_at = tostring(row.committed_at), receipt = receipt}, nil
end

return M

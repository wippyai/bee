-- MIT. What every Sessions write shares: the principal's reach, the keyed
-- operation with its replayed receipt, and the event it appends to the
-- session's thread.
local sql = require("sql")
local json = require("json")
local hash = require("hash")
local uuid = require("uuid")
local system = require("system")
local access = require("access")
local journal = require("journal")
local transaction = require("transaction")
local thread_owner = require("thread_owner")
local record = require("record")
local record_types = require("record_types")
local bounds = require("bounds")
local record_bounds = require("record_bounds")
local canonical = require("canonical")
local time = require("time")
local M = {}
type Result = transaction.Result
type Row = {[string]: unknown}
type Principal = access.Principal
type Session = journal.Session
-- An operation is one keyed request of a principal: its reference names the
-- events it appends, its key replays its receipt. An operation without a key
-- keeps no receipt.
type Operation = {actor: string, workspace: string, node: string, ref: string, now: string, name: string, key: string?, digest: string?}
local MAX_VALUE_BYTES = 65536
-- A work input is JSON of at most this many bytes: the encoding of a 64 KiB
-- text whose every byte is escaped, which is six bytes at most.
M.MAX_INPUT_BYTES = 6 * 65536
M.failure = transaction.failure

function M.object(value: unknown): Row?
    if type(value) ~= "table" then return nil end
    return value
end

function M.text(value: unknown, maximum: integer): string?
    if type(value) ~= "string" or #value == 0 or #value > maximum or value:find("%c") then return nil end
    return value
end

function M.integer(value: unknown): integer?
    if type(value) ~= "number" or value ~= math.floor(value) or value < 0 or value > bounds.MAX_SAFE_INTEGER then return nil end
    return math.floor(value)
end

function M.now_ms(): integer
    return math.floor(time.now():unix_nano() / 1000000)
end

function M.encode(value: unknown, maximum: integer?): (string?, string?)
    return canonical.encode(value, maximum or MAX_VALUE_BYTES, record_bounds.MAX_JSON_DEPTH)
end

function M.decode_json(value: string): (unknown, string?)
    local decoded, decode_error = json.decode(value)
    if decode_error then return nil, "stored JSON is corrupt" end
    return decoded, nil
end

function M.digest(value: string): string
    return assert(hash.sha256(value))
end

function M.allocate_id(): string
    return assert(uuid.v7())
end

function M.qualified(prefix: string, node: string, workspace: string, id: string): string
    return prefix .. ":" .. node .. ":" .. workspace .. ":" .. id
end

-- missing is why a read answered no row: it failed, or there is none.
function M.missing(err: string?, what: string): Result
    if err then return transaction.statement_failure(err) end
    return transaction.failure("NOT_FOUND", what .. " does not exist")
end

local function start(who: Principal, workspace: string, name: string, key: string?, digest: string?): (Operation?, Result?)
    local node, node_error = system.node.id()
    if node_error or not node or not M.text(node, 160) then return nil, M.failure("UNAVAILABLE", "node identity is unavailable") end
    return {actor = who.id, workspace = workspace, node = node, ref = M.qualified("bo", node, workspace, M.allocate_id()),
        now = transaction.now(), name = name, key = key, digest = digest}, nil
end

-- step is an operation the owner takes on its own, whose repeat the state it
-- changes already refuses.
function M.step(who: Principal, workspace: string, name: string): (Operation?, Result?)
    return start(who, workspace, name, nil, nil)
end

-- begin opens a keyed operation. The same request under its key answers the
-- stored receipt; another request under that key conflicts.
function M.begin(tx: sql.Transaction, who: Principal, workspace: string, name: string, key: string, arguments: unknown): (Operation?, Result?)
    local request, encode_error = M.encode({operation = name, arguments = arguments})
    if not request then return nil, M.failure("INTERNAL", encode_error or "operation arguments are not encodable") end
    local digest = M.digest(request)
    local row, query_error = journal.operation_receipt(tx, workspace, who.id, key)
    if query_error then return nil, transaction.statement_failure(query_error) end
    if not row then return start(who, workspace, name, key, digest) end
    if row.operation ~= name or row.request_digest ~= digest then
        return nil, M.failure("CONFLICT", "operation key already names a different request")
    end
    local receipt = M.object(M.decode_json(tostring(row.receipt_json)))
    if not receipt then return nil, M.failure("INTERNAL", "operation receipt is corrupt") end
    return nil, transaction.success(receipt, true)
end

-- finish stores the receipt an operation answers and replays from then on.
function M.finish(tx: sql.Transaction, op: Operation, target: string, receipt: Row): Result
    if op.key and op.digest then
        local receipt_json, encode_error = M.encode(receipt)
        if not receipt_json then return M.failure("INTERNAL", "encode operation receipt: " .. tostring(encode_error)) end
        local err = journal.insert_operation(tx, op.workspace, op.actor, op.key, op.ref, op.name, op.digest, target, receipt_json, op.now)
        if err then return transaction.statement_failure(err) end
    end
    return transaction.success(receipt, false)
end

-- append commits one event of an operation on the session's thread.
function M.append(tx: sql.Transaction, session: Session, op: Operation, kind: string, subject: string, revision: integer, data: unknown): (string?, integer, Result?)
    local payload_json, payload_error = M.encode({kind = kind, session_ref = session.session_ref, subject = subject, revision = revision, operation = op.ref, data = data}, record_bounds.MAX_RECORD_BYTES - 1024)
    if not payload_json then return nil, 0, M.failure("INTERNAL", "encode journal event: " .. tostring(payload_error)) end
    local head, head_error = journal.head(tx, session.thread_id)
    local previous = head and M.integer(head.head_sequence)
    if not previous then return nil, 0, transaction.statement_failure(head_error or "session journal head is missing") end
    local sequence, record_id = previous + 1, M.allocate_id()
    local payload: record_types.RecordPayload = {kind = "observation", body = {type = "extension", event_key = record_id, observed_at = op.now,
        data = {type = "extension", event_name = "bee.sessions.event", event_revision = "1", payload_json = payload_json}}}
    local envelope: record_types.RecordEnvelope = {schema_revision = record_bounds.SCHEMA_REVISION, record_id = record_id,
        thread_id = session.thread_id, sequence = sequence, recorded_at = op.now, producer_id = op.actor, source = "bee"}
    local record_json, encode_error = record.encode_parts(envelope, payload)
    if not record_json then return nil, 0, M.failure("INTERNAL", "encode canonical journal record: " .. tostring(encode_error)) end
    local insert_error = transaction.insert_record(tx, {record_id = record_id, thread_id = session.thread_id, sequence = sequence,
        kind = "observation", producer_id = op.actor, source = "bee", event_scope = "sessions", event_key = record_id,
        record_json = record_json, committed_at = op.now})
    if insert_error then return nil, 0, transaction.statement_failure(insert_error) end
    return record_id, sequence, nil
end

function M.current_epoch(tx: sql.Transaction): (integer?, Result?)
    local epoch, owner_error = thread_owner.current(tx)
    if not epoch or epoch < 1 then return nil, M.failure("UNAVAILABLE", owner_error or "thread owner epoch is not established") end
    return epoch, nil
end

return M

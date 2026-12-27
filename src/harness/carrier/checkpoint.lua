-- MIT. The carrier checkpoint: everything a replacement carrier needs to
-- continue from acknowledged output without a second look at the bytes. What
-- the attempt runs is in its spec, never here.
local bounds = require("bounds")
local canonical = require("canonical")
local driver_types = require("driver_types")
local M = {}
M.REVISION = "bee.carrier.checkpoint@1"
-- Carry bytes per stream: a frame the carrier cannot checkpoint is never
-- acknowledged, so the framing bound equals this.
M.MAX_CARRY_BYTES = 16384
M.MAX_PENDING_WRITES = 8
M.MAX_PENDING_WRITE_BYTES = 65536
M.MAX_PERMISSIONS = 4
-- A prompt quotes what the provider asked, which its stream frame bounds.
M.MAX_PROMPT_BYTES = 65536
M.MAX_NORMALIZER_STATE_BYTES = 32768
M.MAX_TERMINAL_BYTES = 8192
type Object = {[string]: unknown}
-- Where a partly committed envelope stands: events before events_committed
-- are in the thread; the rest are re-derived from the carry on resume.
type EventCursor = {envelope_index: integer, events_committed: integer}
-- A write whose intent is committed and whose acceptance is not yet
-- recorded; a resuming carrier asks the runner before deciding.
type PendingWrite = {write_id: string, input_digest: string, data: string, dispatched: boolean}
-- consumed: an approved effect consumed at the owner; declined: a denial or
-- expiry answered without any effect, never an authorization to act.
type PermissionPhase = "intended" | "requested" | "decided" | "consumed" | "declined" | "written" | "acknowledged" | "closed"
type PermissionDecision = "approved" | "denied" | "expired" | "withdrawn"
-- One permission exchange from the request the harness emitted to the
-- response the carrier wrote: every key is derived once and kept, so a
-- replacement asks the approval owner and the runner about the same
-- request, effect and write rather than inventing new ones.
type Permission = {lease_ref: string?,
    permission_request_id: string,
    correlation_id: string,
    acknowledgment_id: string?,
    tool_name: string,
    input_digest: string,
    prompt: string,
    proposal_digest: string,
    idempotency_key: string,
    effect_key: string,
    write_id: string,
    phase: PermissionPhase,
    approval_id: string?,
    decision: PermissionDecision?,
    response: string?,
    deadline_ms: integer?,
}
type Output = "open" | "complete" | "truncated"
type Checkpoint = {
    schema_revision: string,
    pending_writes: {PendingWrite},
    permissions: {Permission},
    consumed: {stdout: integer, stderr: integer},
    carry: string,
    envelope_index: integer,
    event_cursor: EventCursor?,
    normalizer_state: Object?,
    terminal: driver_types.Terminal?,
    -- stream_ended: the terminal was derived from the end of stdout, not
    -- read from an envelope, so it decides only after exit and the drain.
    stream_ended: boolean?,
    -- A frame exceeded the runner's unacknowledged window. Skip to its
    -- newline after restart without retaining unbounded partial bytes.
    dropping_stdout: boolean?,
    hint_subscription: string?,
    output: Output?,
    -- input_closed: the owner closed the child's stdin after settlement;
    -- a recovered carrier never writes to that session again.
    input_closed: boolean?,
    -- gateway_binding: the gateway binding this attempt was admitted under;
    -- an identifier, never a token.
    gateway_binding: string?,
}
type AttemptState = "prepared" | "running" | "ended"
-- An attempt as its thread keeps it: its carrier's fence, and what the last
-- one stored.
type Claim = {attempt_id: string, carrier_epoch: integer, checkpoint_revision: integer, checkpoint: Checkpoint?,
    attempt_state: AttemptState, open_turn_id: string?}
local function bounded_object(value: unknown, label: string, maximum: integer): (Object?, string?)
    local object = bounds.object(value)
    if not object then return nil, label .. " must be an object" end
    local encoded, encode_error = canonical.encode(object)
    if not encoded then return nil, label .. " is not valid JSON: " .. tostring(encode_error) end
    if #encoded > maximum then return nil, label .. " exceeds " .. tostring(maximum) .. " bytes" end
    return object, nil
end
function M.decode_terminal(value: unknown): (driver_types.Terminal?, string?)
    local object, object_error = bounded_object(value, "terminal", M.MAX_TERMINAL_BYTES)
    if not object then return nil, object_error end
    return driver_types.decode_terminal(object)
end
function M.normalizer_state(value: unknown): (Object?, string?)
    return bounded_object(value, "normalizer_state", M.MAX_NORMALIZER_STATE_BYTES)
end
function M.new(gateway_binding: string?): Checkpoint
    return {schema_revision = M.REVISION, pending_writes = {}, permissions = {}, consumed = {stdout = 0, stderr = 0}, carry = "", envelope_index = 0,
        gateway_binding = gateway_binding}
end
local function flag(object: Object, name: string): (boolean?, string?)
    local value: unknown = object[name]
    if value ~= nil and type(value) ~= "boolean" then return nil, name .. " must be a boolean" end
    return value, nil
end
local function identifier(object: Object, name: string): (string?, string?)
    local value, valid = bounds.optional_id(object, name)
    if not valid then return nil, name .. " is not an identifier" end
    return value, nil
end
local function phase(value: unknown): PermissionPhase?
    if value == "intended" then return "intended" end
    if value == "requested" then return "requested" end
    if value == "decided" then return "decided" end
    if value == "consumed" then return "consumed" end
    if value == "declined" then return "declined" end
    if value == "written" then return "written" end
    if value == "acknowledged" then return "acknowledged" end
    if value == "closed" then return "closed" end
    return nil
end
local function decision(value: unknown): PermissionDecision?
    if value == "approved" then return "approved" end
    if value == "denied" then return "denied" end
    if value == "expired" then return "expired" end
    if value == "withdrawn" then return "withdrawn" end
    return nil
end
local function permission(value: unknown): (Permission?, string?)
    local object = bounds.object(value)
    if not object then return nil, "it must be an object" end
    local unknown_field = bounds.fields(object, {"lease_ref", "permission_request_id", "correlation_id", "acknowledgment_id", "tool_name", "input_digest", "prompt",
        "proposal_digest", "idempotency_key", "effect_key", "write_id", "phase", "approval_id", "decision", "response", "deadline_ms"})
    if unknown_field then return nil, unknown_field end
    local request_id, correlation_id = bounds.id(object.permission_request_id), bounds.id(object.correlation_id)
    local tool_name, input_digest = bounds.id(object.tool_name), bounds.id(object.input_digest)
    local proposal_digest, idempotency_key = bounds.id(object.proposal_digest), bounds.id(object.idempotency_key)
    local effect_key, write_id = bounds.id(object.effect_key), bounds.id(object.write_id)
    if not request_id or not correlation_id or not tool_name or not input_digest or not proposal_digest or not idempotency_key or not effect_key or not write_id then
        return nil, "its identity is malformed"
    end
    local prompt, at = bounds.text(object.prompt, M.MAX_PROMPT_BYTES), phase(object.phase)
    if not prompt then return nil, "prompt must be bounded text" end
    if not at then return nil, "phase is unknown" end
    local lease_ref, lease_error = identifier(object, "lease_ref")
    if lease_error then return nil, lease_error end
    local acknowledgment_id, acknowledgment_error = identifier(object, "acknowledgment_id")
    if acknowledgment_error then return nil, acknowledgment_error end
    local approval_id, approval_error = identifier(object, "approval_id")
    if approval_error then return nil, approval_error end
    local decided = decision(object.decision)
    if object.decision ~= nil and not decided then return nil, "decision is unknown" end
    local response = bounds.text(object.response, M.MAX_PENDING_WRITE_BYTES)
    if object.response ~= nil and not response then return nil, "response must be bounded text" end
    local deadline_ms = bounds.count(object.deadline_ms)
    if object.deadline_ms ~= nil and not deadline_ms then return nil, "deadline_ms must be a count" end
    return {lease_ref = lease_ref, permission_request_id = request_id, correlation_id = correlation_id, acknowledgment_id = acknowledgment_id, tool_name = tool_name,
        input_digest = input_digest, prompt = prompt, proposal_digest = proposal_digest, idempotency_key = idempotency_key, effect_key = effect_key, write_id = write_id,
        phase = at, approval_id = approval_id, decision = decided, response = response, deadline_ms = deadline_ms}, nil
end
local function permissions(value: unknown): ({Permission}?, string?)
    local rows, array_error = bounds.array(value, M.MAX_PERMISSIONS)
    if not rows then return nil, "permissions: " .. tostring(array_error) end
    local found: {Permission} = {}
    for index, row in ipairs(rows) do
        local item, invalid = permission(row)
        if not item then return nil, "permissions[" .. tostring(index) .. "]: " .. tostring(invalid) end
        found[index] = item
    end
    return found, nil
end
local function pending_writes(value: unknown): ({PendingWrite}?, string?)
    local rows, array_error = bounds.array(value, M.MAX_PENDING_WRITES)
    if not rows then return nil, "pending_writes: " .. tostring(array_error) end
    local found: {PendingWrite} = {}
    for index, row in ipairs(rows) do
        local where = "pending_writes[" .. tostring(index) .. "]"
        local object = bounds.object(row)
        if not object then return nil, where .. " must be an object" end
        local unknown_field = bounds.fields(object, {"write_id", "input_digest", "data", "dispatched"})
        if unknown_field then return nil, where .. ": " .. unknown_field end
        local write_id, input_digest, data = bounds.id(object.write_id), bounds.id(object.input_digest), bounds.text(object.data, M.MAX_PENDING_WRITE_BYTES)
        if not write_id or not input_digest or not data or type(object.dispatched) ~= "boolean" then return nil, where .. " is malformed" end
        found[index] = {write_id = write_id, input_digest = input_digest, data = data, dispatched = object.dispatched}
    end
    return found, nil
end
local function positions(value: unknown): ({stdout: integer, stderr: integer}?, string?)
    local object = bounds.object(value)
    local stdout, stderr = object and bounds.count(object.stdout), object and bounds.count(object.stderr)
    if not object or not stdout or not stderr or bounds.fields(object, {"stdout", "stderr"}) then return nil, "consumed must hold a count for stdout and stderr" end
    return {stdout = stdout, stderr = stderr}, nil
end
local function event_cursor(value: unknown): (EventCursor?, string?)
    if value == nil then return nil, nil end
    local object = bounds.object(value)
    local at, committed = object and bounds.count(object.envelope_index), object and bounds.count(object.events_committed)
    if not object or not at or not committed or committed < 1 or bounds.fields(object, {"envelope_index", "events_committed"}) then
        return nil, "event_cursor must name an envelope and a positive count"
    end
    return {envelope_index = at, events_committed = committed}, nil
end
local function output(value: unknown): Output?
    if value == "open" then return "open" end
    if value == "complete" then return "complete" end
    if value == "truncated" then return "truncated" end
    return nil
end
-- decode reads a stored checkpoint. A carrier acts on every field of it, so
-- one that is damaged or of another shape is refused whole.
local function decode(value: unknown): (Checkpoint?, string?)
    local object = bounds.object(value)
    if not object then return nil, "it must be an object" end
    if object.schema_revision ~= M.REVISION then return nil, "schema_revision is not " .. M.REVISION end
    local unknown_field = bounds.fields(object, {"schema_revision", "pending_writes", "permissions", "consumed", "carry", "envelope_index", "event_cursor",
        "normalizer_state", "terminal", "stream_ended", "dropping_stdout", "hint_subscription", "output", "input_closed", "gateway_binding"})
    if unknown_field then return nil, unknown_field end
    local writes, writes_error = pending_writes(object.pending_writes)
    if not writes then return nil, writes_error end
    local asked, permissions_error = permissions(object.permissions)
    if not asked then return nil, permissions_error end
    local consumed, consumed_error = positions(object.consumed)
    if not consumed then return nil, consumed_error end
    local carry, envelope_index = bounds.text(object.carry, M.MAX_CARRY_BYTES), bounds.count(object.envelope_index)
    if not carry then return nil, "carry must be bounded text" end
    if not envelope_index then return nil, "envelope_index must be a count" end
    local cursor, cursor_error = event_cursor(object.event_cursor)
    if cursor_error then return nil, cursor_error end
    local state: Object? = nil
    if object.normalizer_state ~= nil then
        local held, state_error = M.normalizer_state(object.normalizer_state)
        if not held then return nil, state_error end
        state = held
    end
    local terminal: driver_types.Terminal? = nil
    if object.terminal ~= nil then
        local ended, terminal_error = M.decode_terminal(object.terminal)
        if not ended then return nil, terminal_error end
        terminal = ended
    end
    local stream_ended, stream_error = flag(object, "stream_ended")
    if stream_error then return nil, stream_error end
    local dropping_stdout, dropping_error = flag(object, "dropping_stdout")
    if dropping_error then return nil, dropping_error end
    local input_closed, closed_error = flag(object, "input_closed")
    if closed_error then return nil, closed_error end
    local hint_subscription, hint_error = identifier(object, "hint_subscription")
    if hint_error then return nil, hint_error end
    local gateway_binding, binding_error = identifier(object, "gateway_binding")
    if binding_error then return nil, binding_error end
    local streams = output(object.output)
    if object.output ~= nil and not streams then return nil, "output must be open, complete or truncated" end
    return {schema_revision = M.REVISION, pending_writes = writes, permissions = asked, consumed = consumed, carry = carry, envelope_index = envelope_index,
        event_cursor = cursor, normalizer_state = state, terminal = terminal, stream_ended = stream_ended, dropping_stdout = dropping_stdout,
        hint_subscription = hint_subscription, output = streams, input_closed = input_closed, gateway_binding = gateway_binding}, nil
end
-- stored reads what the threads answer about an attempt and its checkpoint,
-- whether a carrier claimed it yet or not.
function M.stored(value: unknown, attempt_id: string): (Claim?, string?)
    local object = bounds.object(value)
    if not object or object.attempt_id ~= attempt_id then return nil, "the thread answered for another attempt" end
    local epoch, revision = bounds.count(object.carrier_epoch), bounds.count(object.checkpoint_revision)
    local attempt_state: AttemptState? = nil
    if object.attempt_state == "prepared" then attempt_state = "prepared"
    elseif object.attempt_state == "running" then attempt_state = "running"
    elseif object.attempt_state == "ended" then attempt_state = "ended" end
    local open_turn_id, turn_error = identifier(object, "open_turn_id")
    if not epoch or not revision or not attempt_state or turn_error then return nil, "the thread's record of the attempt is malformed" end
    local point: Checkpoint? = nil
    if revision > 0 then
        local kept, damage = decode(object.checkpoint)
        if not kept then return nil, "the saved progress of this agent is damaged or from another version of Bee: " .. tostring(damage) end
        point = kept
    end
    return {attempt_id = attempt_id, carrier_epoch = epoch, checkpoint_revision = revision, checkpoint = point, attempt_state = attempt_state, open_turn_id = open_turn_id}, nil
end
-- claimed reads the threads' answer to a claim, which gave this carrier an
-- epoch of its own.
function M.claimed(value: unknown, attempt_id: string): (Claim?, string?)
    local claim, invalid = M.stored(value, attempt_id)
    if not claim then return nil, invalid end
    if claim.carrier_epoch < 1 then return nil, "carrier claim names no epoch" end
    return claim, nil
end
-- TurnPermissions is what the permission hook of a turn keeps between its
-- answers: the plan they were asked under and how far each came.
type TurnPermissions = {plan_digest: string, permissions: {Permission}}
function M.turn_permissions(value: unknown, plan_digest: string): (TurnPermissions?, string?)
    if value == nil then return {plan_digest = plan_digest, permissions = {}}, nil end
    local object = bounds.object(value)
    local unknown_field = object and bounds.fields(object, {"plan_digest", "permissions"})
    if not object or unknown_field then return nil, "the saved permission requests of this turn are damaged: " .. (unknown_field or "they must be an object") end
    if object.plan_digest ~= plan_digest then return nil, "permission checkpoint admission changed" end
    local asked, damage = permissions(object.permissions)
    if not asked then return nil, "the saved permission requests of this turn are damaged: " .. tostring(damage) end
    return {plan_digest = plan_digest, permissions = asked}, nil
end
return M

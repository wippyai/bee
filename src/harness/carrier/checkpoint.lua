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
-- The attempt a carrier claimed: its fence, and what the last one stored.
type Claim = {attempt_id: string, carrier_epoch: integer, checkpoint_revision: integer, checkpoint: Checkpoint?,
    attempt_state: "prepared" | "running" | "ended", open_turn_id: string?}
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
-- claimed reads the threads' answer to a claim. The checkpoint in it is the
-- record a carrier of this attempt wrote.
function M.claimed(value: unknown, attempt_id: string): (Claim?, string?)
    local object = bounds.object(value)
    local epoch = object and bounds.integer(object.carrier_epoch)
    if not object or object.attempt_id ~= attempt_id or not epoch or epoch < 1 then return nil, "carrier claim names another attempt or no epoch" end
    local point = bounds.object(object.checkpoint)
    if object.checkpoint ~= nil and (not point or point.schema_revision ~= M.REVISION) then return nil, "stored checkpoint schema_revision is not " .. M.REVISION end
    return object :: Claim, nil
end
return M

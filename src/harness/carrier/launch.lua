-- MIT. The carrier's launch sequence: the claim of a recorded attempt and its
-- gateway admission, the thread operations keyed on the attempt, the failure
-- settlement of a launch that cannot start, and the session a started attempt
-- opens with.
local json = require("json")
local bounds = require("bounds")
local checkpoint = require("checkpoint")
local prestart = require("prestart")
local stream_json = require("stream_json")
local placement_types = require("placement_types")
local hints = require("hints")
local checkpoint_types = require("checkpoint_types")
local part_output = require("part_output")
local part_gateway = require("part_gateway")
type IO = part_output.IO
type Spec = part_output.Spec
type Session = part_output.Session
type OutputState = part_output.OutputState
local must = part_output.must
local step = part_output.step
local M = {}
-- Thread operations of the open sequence key on the attempt and the step,
-- so a start retried after an ambiguous failure replays the same records
-- instead of creating a second turn.
function M.thread_call(io: IO, session_spec: Spec, operation: string, fields: {[string]: unknown}, step_key: string?): (unknown, string?)
    fields.thread_id = session_spec.thread_id
    fields.idempotency_key = step_key and ("launch:" .. session_spec.attempt_id .. ":" .. step_key) or io.key()
    return must(io, hints.THREADS .. ":" .. operation, fields)
end
function M.placement_observation(io: IO, session: Session, attempt: placement_types.Attempt): (boolean, string?)
    local payload = json.encode({placement_attempt_id = attempt.attempt_id, execution_state = attempt.execution_state, cleanup_state = attempt.cleanup_state,
        exit_source = attempt.exit_source, start_failure = attempt.start_failure, evidence_count = attempt.evidence_count, capability = attempt.capability})
    local record = {source = "bee", body = {type = "extension", event_key = "placement:" .. attempt.attempt_id .. ":" .. tostring(attempt.evidence_count),
        data = {type = "extension", event_name = "bee.placement.attempt", event_revision = "1", payload_json = payload}}}
    return part_output.commit(io, session, {record})
end
function M.new_session(spec: Spec, turn_id: string, epoch: integer, revision: integer, point: checkpoint_types.Checkpoint): Session
    local decoder = stream_json.new(part_output.MAX_FRAME_BYTES)
    decoder.framer.carry = point.carry.stdout
    decoder.index = point.envelope_index
    local terminal = point.terminal
    local output: OutputState = "open"
    if point.output == "complete" then output = "complete" elseif point.output == "truncated" then output = "truncated" end
    return {spec = spec, turn_id = turn_id, turn_open = true, epoch = epoch, revision = revision, checkpoint = point, decoder = decoder, normalizer = point.normalizer_state,
        terminal = terminal, stream_ended = point.stream_ended == true, exit = nil, eof = {stdout = point.output == "complete", stderr = point.output == "complete"}, runner = nil, settled = nil, recovered = false, output = output, pending_hint = nil, placement_evidence = 0, stderr_sequence = 0,
        last_sequence = {stdout = point.consumed.stdout, stderr = point.consumed.stderr}, held_from = nil,
        dropping_stdout = point.dropping_stdout == true}
end
-- prepare is shared by structured and native-window execution: it claims the
-- recorded attempt for this carrier and admits its gateway binding. It does not
-- request a turn, attach a transport or start a child; the selected execution
-- path owns those operations. An attempt nothing claimed is ended here; the
-- caller settles one that was claimed.
type Prepared = {epoch: integer, gateway_binding: string?}
function M.prepare(io: IO, spec: Spec): (Prepared?, string?, integer?)
    local claimed, claim_error = must(io, part_output.CARRIER_OPS .. ":claim", {thread_id = spec.thread_id, idempotency_key = "launch:" .. spec.attempt_id .. ":claim", attempt_id = spec.attempt_id})
    local epoch, decode_error = nil, claim_error
    if not claim_error then epoch, decode_error = checkpoint.decode_claim(claimed) end
    if not epoch then
        local stop_target = part_output.placement_target(spec, "stop")
        if stop_target then io.call(stop_target, {attempt_id = spec.attempt_id}) end
        return nil, claim_error or "carrier claim returned an invalid epoch: " .. tostring(decode_error), nil
    end
    step(io, "claimed")
    local gateway_binding, gateway_error = part_gateway.admit(io, spec, epoch)
    if gateway_error then return nil, gateway_error, epoch end
    return {epoch = epoch, gateway_binding = gateway_binding}, nil, epoch
end
function M.settle_prestart_failure(io: IO, spec: Spec, epoch: integer, gateway_binding: string?, reason: string,
    session: Session?, turn_id: string?, outcome: prestart.Outcome?)
        local inspection = prestart.inspect(io.call, part_output.placement_target(spec, "status"), part_output.placement_target(spec, "stop"),
        spec.attempt_id, outcome or "failed", reason)
    local settled_outcome, message = inspection.outcome, inspection.reason
    part_gateway.revoke(io, gateway_binding)
    local code = settled_outcome == "uncertain" and "launch_uncertain" or "launch_failed"
    local failure = {code = code, message = message, retryable = false}
    if turn_id then
        M.thread_call(io, spec, "end_turn", {action_id = spec.action_id, attempt_id = spec.attempt_id,
            turn_id = turn_id, carrier_epoch = epoch, turn_end = {outcome = settled_outcome, answer_message_ids = {},
                evidence_refs = {}, error = failure}}, "failed:end_turn")
    end
    local point = session and session.checkpoint or checkpoint.new({binding_ref = spec.binding_ref,
        binding_digest = spec.binding_digest, profile_id = spec.profile_id,
        profile_digest = spec.profile_digest, plan_digest = spec.plan_digest,
        gateway_binding = gateway_binding}, epoch)
    point.terminal = {outcome = settled_outcome, answer = nil, error = failure}
    local stored, stored_error = must(io, part_output.CARRIER_OPS .. ":checkpoint", {thread_id = spec.thread_id, attempt_id = spec.attempt_id})
    local stored_object = bounds.object(stored)
    local revision = stored_object and bounds.integer(stored_object.checkpoint_revision)
    if not stored_error and revision and stored_object and stored_object.carrier_epoch == epoch then
        must(io, part_output.CARRIER_OPS .. ":commit", {thread_id = spec.thread_id,
            attempt_id = spec.attempt_id, idempotency_key = "launch:" .. spec.attempt_id .. ":failure:checkpoint",
            carrier_epoch = epoch, expected_revision = revision, checkpoint = point, records = {}})
    end
    M.thread_call(io, spec, "receipt", {action_id = spec.action_id, attempt_id = spec.attempt_id,
        carrier_epoch = epoch, receipt = {scope = "attempt", outcome = settled_outcome, evidence_refs = {}, error = failure}}, "failed:receipt")
end
-- Structured execution requests a turn and starts the pipe runner only after
-- shared preparation. Failures before execution retire the admitted gateway.
function M.record_started(io: IO, session: Session, attempt: placement_types.Attempt): string?
    if session.attempt_started or attempt.start_cancelled or attempt.start_failure then return nil end
    if attempt.execution_state ~= "running" and not (attempt.exit_source ~= nil and placement_types.agent_ended(attempt.execution_state, attempt.exit_source)) then return nil end
    local spec = session.spec
    local _, started_error = M.thread_call(io, spec, "start_attempt", {action_id = spec.action_id, attempt_id = spec.attempt_id,
        started = {execution_kind = "process", execution_ref = attempt.attempt_id, owner_epoch = io.now_ms()}})
    if started_error then return started_error end
    session.attempt_started = true
    step(io, "attempt_started")
    return nil
end
return M

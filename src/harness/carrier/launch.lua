-- MIT. How a carrier takes up a recorded attempt and how it lets go of one:
-- the claim, its gateway binding, first turn and checkpoint, the start of its
-- child, and the records that end it.
local stream_json = require("stream_json")
local placement_types = require("placement_types")
local checkpoint = require("checkpoint")
local records = require("records")
local part_output = require("part_output")
local part_gateway = require("part_gateway")
type Object = part_output.Object
type IO = part_output.IO
type Spec = part_output.Spec
type Session = part_output.Session
type Outcome = "succeeded" | "failed" | "cancelled" | "uncertain"
type Fault = {code: string, message: string, retryable: boolean}
local must = part_output.must
local step = part_output.step
local placed = part_output.placed
local M = {}
-- Thread operations of the open sequence key on the attempt and the step,
-- so a start retried after an ambiguous failure replays the same records
-- instead of creating a second turn.
local function thread_call(io: IO, spec: Spec, operation: string, step_key: string, fields: Object): (unknown, string?)
    fields.thread_id, fields.attempt_id = spec.thread_id, spec.attempt_id
    fields.idempotency_key = "launch:" .. spec.attempt_id .. ":" .. step_key
    return must(io, part_output.THREADS .. ":" .. operation, fields)
end
-- continued is what a carrier works with, from what the one before it stored.
local function continued(spec: Spec, claim: checkpoint.Claim): Session
    local point = claim.checkpoint or checkpoint.new()
    local decoder = stream_json.new(part_output.MAX_FRAME_BYTES)
    decoder.framer.carry = point.carry
    decoder.index = point.envelope_index
    local complete = point.output == "complete"
    return {spec = spec, turn_id = claim.open_turn_id or "turn:" .. spec.attempt_id .. ":1", turn_open = claim.open_turn_id ~= nil, epoch = claim.carrier_epoch, revision = claim.checkpoint_revision,
        checkpoint = point, decoder = decoder, normalizer = point.normalizer_state, terminal = point.terminal, stream_ended = point.stream_ended == true, exit = nil,
        eof = {stdout = complete, stderr = complete}, runner = nil, settled = nil, recovered = claim.checkpoint ~= nil, attempt_started = claim.attempt_state ~= "prepared",
        output = point.output or "open", pending_hint = nil, stderr_sequence = 0, last_sequence = {stdout = point.consumed.stdout, stderr = point.consumed.stderr}, held_from = nil,
        dropping_stdout = point.dropping_stdout == true}
end
-- take makes this process the attempt's carrier under a new epoch, which
-- fences the one before it.
function M.take(io: IO, spec: Spec, step_key: string): (Session?, checkpoint.Claim?, string?)
    local value, claim_error = thread_call(io, spec, "claim", step_key, {})
    if claim_error then return nil, nil, claim_error end
    local claim, invalid = checkpoint.claimed(value, spec.attempt_id)
    if not claim then return nil, nil, invalid end
    step(io, "claimed")
    return continued(spec, claim), claim, nil
end
-- bind gives an attempt whose child does not exist what it starts with: a
-- gateway binding under this epoch, the turn of a structured agent, a
-- checkpoint naming both, and this process as the recipient of its output.
function M.bind(io: IO, session: Session, first: {Object}): string?
    local spec = session.spec
    local binding, gateway_error = part_gateway.admit(io, spec, session.epoch)
    if gateway_error then return gateway_error end
    session.checkpoint.gateway_binding = binding
    if spec.mode ~= "window" and not session.turn_open then
        local _, turn_error = thread_call(io, spec, "request_turn", "turn", {action_id = spec.action_id, turn_id = session.turn_id, carrier_epoch = session.epoch,
            turn = {input_message_ids = {}, input = {text = spec.brief}, resume_ref = spec.conversation, delivery_ids = {}}})
        if turn_error then return turn_error end
        session.turn_open = true
        step(io, "turn_requested")
    end
    local committed, commit_error = part_output.commit(io, session, first)
    if not committed then return "initial checkpoint failed: " .. tostring(commit_error) end
    local attached, attach_error = placed(io, spec, "attach", {recipient = io.self_pid(), generation = session.epoch})
    if not attached then return "placement attach failed: " .. tostring(attach_error) end
    step(io, "attached")
    return nil
end
-- prepare claims the recorded attempt and binds it. An attempt nothing
-- claimed is ended here; the caller abandons one that was claimed, for which
-- both a session and an error come back.
function M.prepare(io: IO, spec: Spec, first: {Object}): (Session?, string?)
    local session: Session?, _, claim_error = M.take(io, spec, "claim")
    if session then return session, M.bind(io, session, first) end
    placed(io, spec, "stop")
    return nil, claim_error
end
-- ran says on the thread, once, that the child runs.
function M.ran(io: IO, session: Session): string?
    if session.attempt_started then return nil end
    local spec = session.spec
    local _, started_error = thread_call(io, spec, "start_attempt", "started", {action_id = spec.action_id,
        started = {execution_kind = "process", execution_ref = spec.attempt_id, owner_epoch = io.now_ms()}})
    if started_error then return started_error end
    session.attempt_started = true
    step(io, "attempt_started")
    return nil
end
-- started takes into the session what placement says of the child.
function M.started(io: IO, session: Session, attempt: placement_types.Attempt): string?
    session.placement_state, session.start_failure, session.start_cancelled = attempt.execution_state, attempt.start_failure, attempt.start_cancelled
    if attempt.start_cancelled or attempt.start_failure then return nil end
    if attempt.execution_state ~= "running" and not (attempt.exit_source ~= nil and placement_types.agent_ended(attempt.execution_state, attempt.exit_source)) then return nil end
    return M.ran(io, session)
end
function M.observed(io: IO, session: Session, attempt: placement_types.Attempt): (boolean, string?)
    return part_output.commit(io, session, {records.control("bee.placement.attempt", "placement:" .. attempt.attempt_id .. ":" .. tostring(attempt.evidence_count),
        {placement_attempt_id = attempt.attempt_id, execution_state = attempt.execution_state, cleanup_state = attempt.cleanup_state,
            exit_source = attempt.exit_source, start_failure = attempt.start_failure, evidence_count = attempt.evidence_count, capability = attempt.capability})})
end
-- receipt ends the attempt on its thread. An epoch ends an attempt once, so a
-- repeated one replays.
function M.receipt(session: Session, outcome: Outcome, fault: Fault?): Object
    local spec = session.spec
    return {thread_id = spec.thread_id, idempotency_key = "launch:" .. spec.attempt_id .. ":receipt:" .. tostring(session.epoch), action_id = spec.action_id,
        attempt_id = spec.attempt_id, carrier_epoch = session.epoch, receipt = {scope = "attempt", outcome = outcome, evidence_refs = {}, error = fault}}
end
-- settle ends the attempt's open turn and then the attempt.
function M.settle(io: IO, session: Session, outcome: Outcome, fault: Fault?, usage: unknown?): string?
    local spec = session.spec
    if session.turn_open then
        local _, end_error = thread_call(io, spec, "end_turn", "end_turn:" .. tostring(session.epoch), {action_id = spec.action_id, turn_id = session.turn_id, carrier_epoch = session.epoch,
            turn_end = {outcome = outcome, answer_message_ids = {}, evidence_refs = {}, usage = usage, error = fault}})
        if end_error then return end_error end
        session.turn_open = false
    end
    step(io, "turn_ended")
    local _, receipt_error = must(io, part_output.THREADS .. ":receipt", M.receipt(session, outcome, fault))
    return receipt_error
end
-- never_ran is whether an attempt ended without a child.
function M.never_ran(attempt: placement_types.Attempt): boolean
    return attempt.start_failure ~= nil or attempt.start_cancelled == true
end
-- abandon ends a claimed attempt this process will not carry, and says how it
-- ended. Its stop decides: an attempt whose child never existed failed, and
-- of any other nothing is known.
function M.abandon(io: IO, session: Session, reason: string): string
    local spec = session.spec
    local attempt, stop_error = placed(io, spec, "stop")
    local failed = attempt ~= nil and M.never_ran(attempt)
    local why = "placement stop failed: " .. tostring(stop_error)
    if attempt then
        why = attempt.start_failure and "failed start: " .. attempt.start_failure or failed and "no child was started" or "placement had reached " .. attempt.execution_state
    end
    if attempt and attempt.cleanup_state ~= "complete" and (failed or attempt.execution_state == "exited") then placed(io, spec, "cleanup") end
    part_gateway.revoke(io, session.checkpoint.gateway_binding)
    local message = reason .. "; " .. why
    local settle_error = M.settle(io, session, failed and "failed" or "uncertain", {code = failed and "launch_failed" or "launch_uncertain", message = message, retryable = false})
    return settle_error and message .. " (settlement: " .. settle_error .. ")" or message
end
return M

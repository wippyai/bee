-- MIT. The carrier machine: one structured attempt from claim to receipt over an
-- injected IO, shared by production and the test harness. It keeps only what the
-- checkpoint holds.
local checkpoint = require("checkpoint")
local records = require("records")
local settle = require("settle")
local placement_types = require("placement_types")
local placement_protocol = require("placement_protocol")
local placement_decode = require("placement_decode")
local permission_exchange = require("permission_exchange")
local part_output = require("part_output")
local part_placement = require("part_placement")
local part_planning = require("part_planning")
local part_launch = require("part_launch")
local part_gateway = require("part_gateway")
local M = {}
type Object = part_output.Object
type IO = part_output.IO
type Spec = part_output.Spec
type Session = part_output.Session
local step = part_output.step
local from_runner = part_output.from_runner
local control_record = part_output.control_record
M.THREADS = part_output.THREADS
M.MAX_RECORDS_PER_COMMIT = part_output.MAX_RECORDS_PER_COMMIT
M.MAX_FRAME_BYTES = part_output.MAX_FRAME_BYTES
M.write = part_output.write
M.load = part_placement.spec
function M.on_output(io: IO, session: Session, sender: string, message: placement_protocol.Output): (boolean, string?)
    return part_output.on_output(io, session, sender, message, M.MAX_RECORDS_PER_COMMIT)
end
local function structured(spec: Spec): string?
    if spec.mode ~= "window" and spec.protocol == "stream-json" then return nil end
    return "structured carrier requires a stream-json session or batch profile"
end
-- A start failed after intent is asked again and placement answers for it;
-- gateway readiness comes right before.
local function start(io: IO, session: Session): string?
    local binding = session.checkpoint.gateway_binding
    local unready = binding and part_gateway.ready(io, binding) or nil
    if unready then return unready end
    local attempt, start_error = part_placement.start(io, session.spec, binding)
    if not attempt then return "placement start failed: " .. tostring(start_error) end
    step(io, "placement_started")
    session.runner = attempt.runner
    local started_error = part_launch.started(io, session, attempt)
    if started_error then return "recording placement start failed: " .. started_error end
    local _, observe_error = part_launch.observed(io, session, attempt)
    return observe_error
end
function M.open(io: IO, spec: Spec): (Session?, string?)
    local unfit = structured(spec)
    if unfit then return nil, unfit end
    local session, unclaimed = part_launch.claim(io, spec)
    if not session then return nil, unclaimed end
    local problem = part_launch.bind(io, session, {}) or start(io, session)
    if problem then
        part_launch.abandon(io, session, problem)
        return nil, problem
    end
    return session, nil
end
function M.on_startup(io: IO, session: Session): (boolean, string?)
    local attempt, read_error = part_placement.status(io, session.spec)
    if not attempt then return false, "startup state: " .. tostring(read_error) end
    if attempt.attempt_id ~= session.spec.attempt_id or attempt.attachment_generation ~= session.epoch then return false, "startup state belongs to another attempt or generation" end
    local started_error = part_launch.started(io, session, attempt)
    if started_error then return false, started_error end
    return part_launch.observed(io, session, attempt)
end
-- Continues from the checkpoint under a new epoch; the runner resends
-- unacknowledged output and the claim fences a live carrier.
function M.resume(io: IO, spec: Spec): (Session?, string?)
    local unfit = structured(spec)
    if unfit then return nil, unfit end
    step(io, "resuming")
    local session, claim_error = part_launch.take(io, spec, "claim:" .. io.key())
    if not session then return nil, claim_error end
    if not session.recovered then return nil, "no checkpoint to resume from" end
    local attempt, status_error = part_placement.status(io, spec)
    if not attempt then return nil, status_error end
    if attempt.start_failure then return nil, "failed start: " .. attempt.start_failure end
    if attempt.execution_state == "intended" then
        -- The new epoch's binding supersedes the lost carrier's.
        local err = part_launch.bind(io, session, {}) or start(io, session)
        if err then
            part_gateway.revoke(io, session.checkpoint.gateway_binding)
            return nil, err
        end
        step(io, "reattached")
        return session, nil
    end
    local started_error = part_launch.started(io, session, attempt)
    if started_error then return nil, started_error end
    local ended = placement_types.agent_ended(attempt.execution_state, attempt.exit_source)
    if ended then
        local exit = attempt.exit
        session.exit = {code = exit and exit.code or nil, signal = exit and exit.signal or nil, uncertain = attempt.exit_source == nil}
    end
    -- Attach reaches a runner holding unacknowledged output while it lives. Once it
    -- is gone, settlement comes from the recorded exit after the drain. Reattaching
    -- requires placement's durable runner fence.
    local attached, attach_error = part_placement.attach(io, spec, session.epoch)
    if attached then
        session.runner = attached.runner
        started_error = part_launch.started(io, session, attached)
        if started_error then return nil, started_error end
    else
        if not ended and attempt.execution_state ~= "uncertain" then return nil, attach_error end
        -- Neither exit nor presence is provable: outcome uncertain, nothing resent.
        if not ended then session.exit = {code = nil, signal = nil, uncertain = true} end
        session.eof = {stdout = true, stderr = true}
        -- An unsettled open output becomes unobserved.
        if session.output == "open" then session.output = "unobserved" end
    end
    step(io, "reattached")
    return session, nil
end
-- Only the named runner of the current generation is honoured.
function M.on_attached(session: Session, sender: string, message: placement_protocol.Attached): boolean
    if message.generation ~= session.epoch or message.attempt_id ~= session.spec.attempt_id then return false end
    session.runner = sender
    return true
end
function M.on_exit(io: IO, session: Session, sender: string, message: placement_protocol.Exit)
    if not from_runner(session, sender, message.generation) then return end
    session.exit = {code = message.code, signal = message.signal, uncertain = message.uncertain, stopped = message.stopped == true}
end
function M.on_runner_exit(session: Session, sender: string): boolean
    if not session.runner or sender ~= session.runner then return false end
    session.runner_ended = true
    if not session.exit then session.exit = {code = nil, uncertain = true} end
    return true
end
function M.drained(session: Session): boolean
    return session.eof.stdout and session.eof.stderr
end
function M.stop_session(io: IO, session: Session): (string, string?)
    if session.exit or not session.runner then return "none", nil end
    local stopped, stop_error = part_placement.stop(io, session.spec)
    return stopped and "stopping" or "none", stop_error
end
-- nil while more may arrive.
local function decide(session: Session, drain_elapsed: boolean): settle.Settlement?
    if session.start_cancelled then return {outcome = "cancelled", reason = "explicit stop before child creation", exit_reconciled = false} end
    if session.start_failure then return {outcome = "failed", reason = session.start_failure, exit_reconciled = false} end
    local delivery_ended = session.runner == nil or session.runner_ended == true
    return settle.decide({terminal = session.terminal, stream_ended = session.stream_ended, exit = session.exit, drained = M.drained(session) or (delivery_ended and drain_elapsed),
        exit_codes_trustworthy = false})
end
-- Decidable with no write awaiting an answer.
function M.ready_to_settle(session: Session, drain_elapsed: boolean): boolean
    return not session.settled and decide(session, drain_elapsed) ~= nil and (#session.checkpoint.pending_writes == 0 or drain_elapsed)
end
-- Ends a decided turn's live child as the driver declared: stdin closure is
-- checkpointed first so a recovered carrier sees it closed, then the outcome is
-- recorded and the exit awaited within grace, with cooperative stop as fallback.
-- Returns "closed", "stopping" or "none".
function M.end_session(io: IO, session: Session, record: boolean): (string, string?)
    if session.exit or not session.runner then return "none", nil end
    local spec = session.spec
    if spec.launch.session_end ~= "stdin_close" then return M.stop_session(io, session) end
    local function note(phase: string, reason: string?): (boolean, string?)
        if not record then return true, nil end
        return part_output.commit(io, session, {records.control("bee.carrier.input", "input:" .. spec.attempt_id .. ":" .. tostring(session.epoch) .. ":" .. phase,
            {attempt_id = spec.attempt_id, attachment_generation = session.epoch, phase = phase, reason = reason})})
    end
    if record and not session.checkpoint.input_closed then
        session.checkpoint.input_closed = true
        local intended, intent_error = note("close_intended", nil)
        if not intended then return "none", intent_error end
    end
    -- A refused closure with an observed exit needs no signal; other refusals keep the
    -- stop fallback.
    local close_target = spec.placement_binding.methods.close_stdin
    if not close_target then return "none", "selected placement cannot close stdin" end
    local reply, reply_error = part_planning.reply_of(io.call(close_target, {attempt_id = spec.attempt_id}))
    if not reply then return "none", reply_error end
    local reason = not reply.ok and reply.error.code .. ": " .. reply.error.message or nil
    if reply.ok then
        local answer, answer_error = placement_decode.stdin_closure(reply.value, spec.attempt_id)
        if not answer then return "none", "placement returned malformed close_stdin data: " .. tostring(answer_error) end
        local attempt = answer.attempt
        if attempt.attachment_generation ~= session.epoch then return "none", "stdin closure belongs to another generation" end
        if answer.closed then
            local noted, note_error = note("closed", nil)
            return noted and "closed" or "none", note_error
        end
        if attempt.exit_source and placement_types.agent_ended(attempt.execution_state, attempt.exit_source) then
            local exit = attempt.exit
            session.exit = {code = exit and exit.code or nil, signal = exit and exit.signal or nil, uncertain = false}
            return "none", nil
        end
        reason = answer.reason
    end
    local noted, note_error = note("close_uncertain", reason or "stdin could not be closed")
    if not noted then return "none", note_error end
    return M.stop_session(io, session)
end
-- Ends the attempt's hooks and binding, and its child's home when the placement
-- proves scope.
function M.close(io: IO, session: Session): (placement_types.Attempt?, string?)
    local binding_id = session.checkpoint.gateway_binding
    if part_gateway.takes_hooks(session) then
        part_gateway.last_hooks(io, session)
        io.call(part_gateway.GATEWAY .. ":hook_reject", {binding_id = binding_id, carrier_epoch = session.epoch, reason = "attempt settled"})
    end
    part_gateway.revoke(io, binding_id)
    local attempt, status_error = part_placement.status(io, session.spec)
    if not attempt or attempt.execution_state ~= "exited" or attempt.cleanup_state ~= "pending" then return attempt, status_error end
    return part_placement.cleanup(io, session.spec)
end
local function pending_write(session: Session, write_id: string): checkpoint.PendingWrite?
    for _, pending in ipairs(session.checkpoint.pending_writes) do
        if pending.write_id == write_id then return pending end
    end
    return nil
end
-- One record per write and phase with deterministic content.
local function settle_write(io: IO, session: Session, write_id: string, uncertain: string?): (boolean, string?)
    part_output.forget_write(session, write_id)
    local committed, commit_error = part_output.commit(io, session, {control_record(session, write_id, uncertain and "uncertain" or "accepted", {reason = uncertain})})
    if not committed then return false, commit_error end
    step(io, "write_settled")
    return true, nil
end
local function doubt_writes(io: IO, session: Session, reason: string): (boolean, string?)
    for _, pending in ipairs(session.checkpoint.pending_writes) do
        local settled, err = settle_write(io, session, pending.write_id, reason)
        if not settled then return false, err end
    end
    return true, nil
end
function M.on_write_ack(io: IO, session: Session, sender: string, message: placement_protocol.InputAck): (boolean, string?)
    if not from_runner(session, sender, message.generation) or not pending_write(session, message.write_id) then return true, nil end
    return settle_write(io, session, message.write_id, not message.accepted and (message.reason or "the runner refused the write") or nil)
end
-- A resuming carrier asks the runner about pending writes: accepted is recorded,
-- unknown is dispatched, no answer is uncertain.
function M.reconcile_writes(io: IO, session: Session): (boolean, string?)
    local runner = session.runner
    if not runner then return doubt_writes(io, session, "no runner survived to answer") end
    for _, pending in ipairs(session.checkpoint.pending_writes) do
        io.send(runner, placement_protocol.TOPIC_CONTROL, {command = "write_status", write_id = pending.write_id})
    end
    return true, nil
end
function M.on_write_status(io: IO, session: Session, sender: string, message: placement_protocol.WriteStatus): (boolean, string?)
    if not from_runner(session, sender, message.generation) then return true, nil end
    local found = pending_write(session, message.write_id)
    if not found then return true, nil end
    if message.status == "accepted" then return settle_write(io, session, message.write_id, nil) end
    if not found.dispatched then part_output.dispatch(io, session, sender, found) end
    return true, nil
end
function M.advance_permissions(io: IO, session: Session, poll: boolean): (boolean, string?)
    return permission_exchange.advance(part_output.permission_context(io, session), poll)
end
function M.close_exchanges(io: IO, session: Session, drain_elapsed: boolean): (boolean, string?)
    if #session.checkpoint.pending_writes > 0 then
        if not drain_elapsed then return false, nil end
        local settled, err = doubt_writes(io, session, "no acknowledgment before settlement")
        if not settled then return false, err end
    end
    return permission_exchange.close(part_output.permission_context(io, session))
end
function M.settle(io: IO, session: Session, drain_elapsed: boolean): (settle.Settlement?, string?)
    if session.settled then return session.settled, nil end
    local decision = decide(session, drain_elapsed)
    if not decision then return nil, nil end
    -- Settling with open streams is incomplete output; elapsed time proves nothing.
    if session.output == "open" then session.output = "incomplete" end
    if session.output ~= "complete" then
        decision.reason = decision.reason .. "; output " .. session.output .. ", so the ended streams do not prove complete output"
    end
    local closed_all, close_error = M.close_exchanges(io, session, drain_elapsed)
    if close_error or not closed_all then return nil, close_error end
    -- Commits what the child reported before the turn ends; close rejects later hooks.
    local _, hooks_error = part_gateway.drain_hooks(io, session)
    if hooks_error then return nil, hooks_error end
    local terminal = session.terminal
    local fault: {code: string, message: string, retryable: boolean}? = nil
    if terminal and terminal.error then fault = terminal.error end
    if decision.outcome ~= "succeeded" and not fault then fault = {code = decision.outcome, message = decision.reason, retryable = false} end
    step(io, "terminal_received")
    -- Output state is recorded once per carrier generation before the turn ends:
    -- complete only when both streams ended.
    local spec = session.spec
    local state_record = records.control("bee.carrier.output", "output:" .. spec.attempt_id .. ":" .. tostring(session.epoch),
        {attempt_id = spec.attempt_id, state = session.output, attachment_generation = session.epoch})
    if session.turn_open then state_record.turn_id = session.turn_id end
    local state_committed, state_error = part_output.commit(io, session, {state_record})
    if not state_committed then return nil, state_error end
    local settle_error = part_launch.settle(io, session, decision.outcome, fault, terminal and terminal.usage or nil)
    if settle_error then return nil, settle_error end
    session.settled = decision
    return decision, nil
end
-- The placement owns the resource mode.
function M.capabilities(): Object
    return {max_frame_bytes = M.MAX_FRAME_BYTES, max_records_per_commit = M.MAX_RECORDS_PER_COMMIT, max_checkpoint_bytes = 65536,
        max_pending_writes = checkpoint.MAX_PENDING_WRITES, max_pending_write_bytes = checkpoint.MAX_PENDING_WRITE_BYTES,
        max_permissions = checkpoint.MAX_PERMISSIONS, permission_exchange = "host_policy_with_acceptance_record",
        takeover = "claim", credential_broker = false}
end
return M

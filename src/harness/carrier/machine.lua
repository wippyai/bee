-- MIT. The carrier machine: one structured attempt from its claim to its
-- receipt, expressed as steps over an injected IO so the same code runs in the
-- production process and under a test harness that stops it between steps.
-- Every durable fact lives in thread records, placement receipts and the
-- checkpoint; the machine keeps only what the checkpoint holds.
local bounds = require("bounds")
local checkpoint = require("checkpoint")
local records = require("records")
local settle = require("settle")
local placement_types = require("placement_types")
local placement_protocol = require("placement_protocol")
local placement_decode = require("placement_decode")
local permission_exchange = require("permission_exchange")
local part_output = require("part_output")
local part_planning = require("part_planning")
local part_launch = require("part_launch")
local part_gateway = require("part_gateway")
local M = {}
type Object = part_output.Object
type IO = part_output.IO
type Spec = part_output.Spec
type Session = part_output.Session
local must = part_output.must
local step = part_output.step
local placed = part_output.placed
local from_runner = part_output.from_runner
local control_record = part_output.control_record
M.THREADS = part_output.THREADS
M.MAX_RECORDS_PER_COMMIT = part_output.MAX_RECORDS_PER_COMMIT
M.MAX_FRAME_BYTES = part_output.MAX_FRAME_BYTES
M.write = part_output.write
-- load reads what the attempt runs. The attempt id is all a carrier is given.
function M.load(io: IO, attempt_id: string): (Spec?, string?)
    local value, err = must(io, "bee.placement.native.binding:spec", {attempt_id = attempt_id})
    if err then return nil, err end
    local stored = bounds.object(value)
    if not stored or stored.attempt_id ~= attempt_id then return nil, "the stored spec names another attempt" end
    return stored :: Spec, nil
end
function M.on_output(io: IO, session: Session, sender: string, message: placement_protocol.Output): (boolean, string?)
    return part_output.on_output(io, session, sender, message, M.MAX_RECORDS_PER_COMMIT)
end
local function structured(spec: Spec): string?
    if spec.mode ~= "window" and spec.protocol == "stream-json" then return nil end
    return "structured carrier requires a stream-json session or batch profile"
end
-- start asks for the child of a bound attempt. A start that failed between
-- placement intent and placement start is asked again; placement answers for
-- the one it made. Gateway readiness is taken immediately before it.
local function start(io: IO, session: Session): string?
    local binding = session.checkpoint.gateway_binding
    local unready = binding and part_gateway.ready(io, binding) or nil
    if unready then return unready end
    local attempt, start_error = placed(io, session.spec, "start", {gateway_binding = binding})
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
    local session, err = part_launch.prepare(io, spec, {})
    if not session then return nil, err end
    err = err or start(io, session)
    if err then
        part_launch.abandon(io, session, err)
        return nil, err
    end
    return session, nil
end
function M.on_startup(io: IO, session: Session): (boolean, string?)
    local attempt, read_error = placed(io, session.spec, "status")
    if not attempt then return false, "startup state: " .. tostring(read_error) end
    if attempt.attempt_id ~= session.spec.attempt_id or attempt.attachment_generation ~= session.epoch then return false, "startup state belongs to another attempt or generation" end
    local started_error = part_launch.started(io, session, attempt)
    if started_error then return false, started_error end
    return part_launch.observed(io, session, attempt)
end
-- resume: a replacement carrier continues from the stored checkpoint under
-- a new epoch; the runner resends what the old carrier never acknowledged. A
-- live carrier commits until the claim fences it, and the claim answers with
-- the checkpoint as it left it.
function M.resume(io: IO, spec: Spec): (Session?, string?)
    local unfit = structured(spec)
    if unfit then return nil, unfit end
    step(io, "resuming")
    local session, claim, claim_error = part_launch.take(io, spec, "claim:" .. io.key())
    if not session or not claim then return nil, claim_error end
    if not claim.checkpoint then return nil, "no checkpoint to resume from" end
    local attempt, status_error = placed(io, spec, "status")
    if not attempt then return nil, status_error end
    if attempt.start_failure then return nil, "failed start: " .. attempt.start_failure end
    if attempt.execution_state == "intended" then
        -- The binding is admitted anew under this epoch, which supersedes
        -- whatever the lost carrier admitted.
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
    -- A runner that still holds unacknowledged output or an unanswered
    -- write outlives the child; attach reaches it while it lives. Once it
    -- is gone nothing resends output past the checkpoint, no write can be
    -- asked about, and settlement comes from the recorded exit after the
    -- drain. A live reattachment requires placement's acknowledged, durable
    -- runner fence.
    local attached, attach_error = placed(io, spec, "attach", {recipient = io.self_pid(), generation = session.epoch})
    if attached then
        session.runner = attached.runner
        started_error = part_launch.started(io, session, attached)
        if started_error then return nil, started_error end
    else
        if not ended and attempt.execution_state ~= "uncertain" then return nil, attach_error end
        -- Placement can prove neither exit nor presence and no runner
        -- answers: the outcome is uncertain, the effect unknown, and
        -- nothing is resent or rewritten.
        if not ended then session.exit = {code = nil, signal = nil, uncertain = true} end
        session.eof = {stdout = true, stderr = true}
        -- Durable evidence stands: only an output state the checkpoint never
        -- settled becomes unobserved.
        if session.output == "open" then session.output = "unobserved" end
    end
    step(io, "reattached")
    return session, nil
end
-- attached: the runner names itself to the recipient of the current
-- generation; only that sender's traffic is honoured afterwards.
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
-- stop_session: the fallback end of a settled session, a cooperative stop
-- through placement, which keeps signal and cleanup authority.
function M.stop_session(io: IO, session: Session): (string, string?)
    if session.exit or not session.runner then return "none", nil end
    local stopped, stop_error = placed(io, session.spec, "stop", {mode = "cooperative"})
    return stopped and "stopping" or "none", stop_error
end
-- decide is how the turn ends by what was observed so far; nil while more may
-- still arrive.
local function decide(session: Session, drain_elapsed: boolean): settle.Settlement?
    if session.start_cancelled then return {outcome = "cancelled", reason = "explicit stop before child creation", exit_reconciled = false} end
    if session.start_failure then return {outcome = "failed", reason = session.start_failure, exit_reconciled = false} end
    local delivery_ended = session.runner == nil or session.runner_ended == true
    return settle.decide({terminal = session.terminal, stream_ended = session.stream_ended, exit = session.exit, drained = M.drained(session) or (delivery_ended and drain_elapsed),
        exit_codes_trustworthy = false})
end
-- ready_to_settle: the turn's outcome is decidable and no write is still
-- awaiting its answer, so a declared session end may run before the
-- settlement records end the attempt.
function M.ready_to_settle(session: Session, drain_elapsed: boolean): boolean
    return not session.settled and decide(session, drain_elapsed) ~= nil and (#session.checkpoint.pending_writes == 0 or drain_elapsed)
end
-- end_session: a turn whose outcome is decided while the child still runs
-- ends the way the driver declared. A session that ends when stdin closes
-- has the closure committed to the checkpoint first, so a recovered
-- carrier never writes to it again, then placement closes stdin and the
-- outcome is on record; the caller awaits the exit within the policy
-- grace, and the cooperative stop remains the fallback. Every exchange is
-- closed by then, so no response is owed when stdin closes. Records are
-- committed only while the attempt is still open on the thread; a resumed
-- carrier finding a settled attempt ends the session without them.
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
    -- A refused closure with an observed exit needs no signal. A successful
    -- closure remains recorded even if the child exits during the reply;
    -- other refusals retain the stop fallback.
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
-- close ends what the attempt held: its hooks, its gateway binding and, when
-- the placement can prove its scope, its child's home.
function M.close(io: IO, session: Session): (placement_types.Attempt?, string?)
    local binding_id = session.checkpoint.gateway_binding
    if part_gateway.takes_hooks(session) then
        part_gateway.last_hooks(io, session)
        io.call(part_gateway.GATEWAY .. ":hook_reject", {binding_id = binding_id, carrier_epoch = session.epoch, reason = "attempt settled"})
    end
    part_gateway.revoke(io, binding_id)
    local attempt, status_error = placed(io, session.spec, "status")
    if not attempt or attempt.execution_state ~= "exited" or attempt.cleanup_state ~= "pending" then return attempt, status_error end
    return placed(io, session.spec, "cleanup")
end
local function pending_write(session: Session, write_id: string): checkpoint.PendingWrite?
    for _, pending in ipairs(session.checkpoint.pending_writes) do
        if pending.write_id == write_id then return pending end
    end
    return nil
end
-- One record per write and phase, with deterministic content: an accepted
-- write carries no reason, an uncertain one carries why.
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
-- A resuming carrier asks the runner about every pending write; an answer
-- of accepted is recorded, an unknown write is dispatched for the first
-- time, and no answer at all leaves it uncertain.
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
    -- Settling while the streams are still open, whether the carrier's own
    -- deadline won or a terminal envelope arrived first, is incomplete
    -- output; elapsed time never implies completeness.
    if session.output == "open" then session.output = "incomplete" end
    if session.output ~= "complete" then
        decision.reason = decision.reason .. "; output " .. session.output .. ", so the ended streams do not prove complete output"
    end
    local closed_all, close_error = M.close_exchanges(io, session, drain_elapsed)
    if close_error or not closed_all then return nil, close_error end
    -- What the child reported before its end is committed before the turn
    -- ends; anything queued after this is rejected at close.
    local _, hooks_error = part_gateway.drain_hooks(io, session)
    if hooks_error then return nil, hooks_error end
    local terminal = session.terminal
    local fault: {code: string, message: string, retryable: boolean}? = nil
    if terminal and terminal.error then fault = terminal.error end
    if decision.outcome ~= "succeeded" and not fault then fault = {code = decision.outcome, message = decision.reason, retryable = false} end
    step(io, "terminal_received")
    -- The output state is recorded before the turn ends, once per carrier
    -- generation since each observed its own stretch: complete only when
    -- both streams ended on their own; anything else is not complete output.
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
-- What this carrier can promise; the resource mode is the placement's.
function M.capabilities(): Object
    return {max_frame_bytes = M.MAX_FRAME_BYTES, max_records_per_commit = M.MAX_RECORDS_PER_COMMIT, max_checkpoint_bytes = 65536,
        max_pending_writes = checkpoint.MAX_PENDING_WRITES, max_pending_write_bytes = checkpoint.MAX_PENDING_WRITE_BYTES,
        max_permissions = checkpoint.MAX_PERMISSIONS, permission_exchange = "host_policy_with_acceptance_record",
        takeover = "claim", credential_broker = false}
end
return M

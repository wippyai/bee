-- MIT. The work and turns of a session, each step inside the transaction of
-- its owner operation: queue rows are indexes of the thread's records.
local sql = require("sql")
local access = require("access")
local journal = require("journal")
local transaction = require("transaction")
local bounds = require("bounds")
local inbox = require("inbox")
local usage = require("usage")
local records = require("records")
local session_store = require("session_store")
local record_types = require("record_types")
local M = {}
type Result = transaction.Result
type Row = {[string]: unknown}
type Principal = access.Principal
type Session = journal.Session
type Route = journal.Route
type Work = journal.Work
type Turn = journal.Turn
type Evidence = {summary: string, artifacts: {string}}
type Settled = {state: "succeeded", schema: string, value: unknown, artifacts: {string}?, usage: record_types.Usage?}
    | {state: "failed" | "cancelled" | "rejected", error: {code: string, message: string}, artifacts: {string}?}
-- Origin is the session of another bee a work request came from.
type Origin = {session: string, thread_id: string}
type Queued = {receipt: unknown, session: Session?}
-- Active is a turn in flight under the current owner, with its work.
type Active = {turn: Turn, work: Work, session: Session}
-- Plan is what a session's terminal needs after a commit: nothing, an idle
-- check, a resumed agent, or a message typed into it.
type Typed = {kind: "type", turn: string, claim: string, input: unknown, sender: string?, attempt_id: string}
type Plan = Typed | {kind: "none"} | {kind: "idle"} | {kind: "resume", await_turn: boolean?} | {kind: "warn", message: string}
local failure = records.failure
local storage = transaction.statement_failure
-- The result code of a message whose agent did not start.
M.START_FAILED = "START_FAILED"
M.OUTPUT = "bee:Text@1"

-- queue records a message for a session as its next work. admit refuses a
-- session that cannot take it; an identical request replays its receipt.
function M.queue(tx: sql.Transaction, who: Principal, session_ref: string, input: unknown, key: string, origin: Origin?,
    admit: ((Session, Route) -> Result?)?): (Queued?, Result?)
    local input_json, input_error = records.encode(input, records.MAX_INPUT_BYTES)
    if not input_json then return nil, failure("INVALID_ARGUMENT", input_error or "work input is invalid") end
    local workspace = access.reach(who, session_ref, "send")
    if not workspace then return nil, failure("DENIED", "sending requires a host workspace grant") end
    local input_digest = records.digest(input_json)
    local op, stop = records.begin(tx, who, workspace, "work_send", key, {session = session_ref, input_digest = input_digest})
    if not op then
        if stop and stop.ok then return {receipt = stop.value}, nil end
        return nil, stop
    end
    local session, session_error = journal.session(tx, session_ref, workspace)
    if not session then return nil, records.missing(session_error, "session") end
    local route, route_error = journal.route(session)
    if not route then return nil, failure("INTERNAL", route_error or "session route is corrupt") end
    if session.state == "closing" or session.state == "closed" then return nil, failure("CONFLICT", "session is not accepting work") end
    local refused = admit and admit(session, route)
    if refused then return nil, refused end
    local work_ref = records.qualified("bw", op.node, workspace, records.allocate_id())
    local sender_id = origin and origin.session or who.id
    local sender = {kind = sender_id:match("^bs:") and "session" or "principal", id = sender_id}
    local _, sequence, append_failure = records.append(tx, session, op, "work.queued", work_ref, 1,
        {session = session_ref, input_digest = input_digest, output_schema = M.OUTPUT, sender = sender})
    if append_failure then return nil, append_failure end
    if origin then
        local inbox_failure = inbox.session_request(tx, session, who.id, work_ref, input, origin)
        if inbox_failure then return nil, inbox_failure end
    end
    local write_error = journal.insert_work(tx, work_ref, session_ref, workspace, sequence, input_json, input_digest,
        M.OUTPUT, sender.kind, sender.id, op.ref, op.now)
    if write_error then return nil, storage(write_error) end
    local stored = records.finish(tx, op, work_ref, {work = work_ref, session = session_ref, operation = op.ref, committed_at = op.now,
        sequence = sequence, kind = "request", state = "queued", output_schema = M.OUTPUT, sender = sender})
    if not stored.ok then return nil, stored end
    return {receipt = stored.value, session = session}, nil
end

-- reserve gives the session's oldest queued work, or the one named, its turn.
-- A session runs one turn at a time; without queued work there is no turn.
function M.reserve(tx: sql.Transaction, who: Principal, session: Session, work_ref: string?): (Active?, Result?)
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return nil, stopped end
    local work, work_error = journal.queued_work(tx, session.session_ref, work_ref)
    if work_error then return nil, storage(work_error) end
    if not work then return nil, nil end
    local op, op_failure = records.step(who, session.workspace_id, "turn_reserve")
    if not op then return nil, op_failure end
    local turn_ref, claim = records.qualified("bturn", op.node, session.workspace_id, records.allocate_id()), records.allocate_id()
    local record_id, _, refused = records.append(tx, session, op, "turn.reserved", work.work_ref, work.revision + 1,
        {turn = turn_ref, input_digest = work.input_digest, owner_epoch = epoch})
    if not record_id then return nil, refused end
    local write_error = journal.insert_turn(tx, turn_ref, session.session_ref, work.work_ref, claim, epoch, work.input_digest, record_id, op.now)
        or journal.reserve_work(tx, work.work_ref)
    if write_error then return nil, storage(write_error) end
    work.phase, work.revision = "reserved", work.revision + 1
    return {work = work, session = session, turn = {turn_ref = turn_ref, session_ref = session.session_ref, work_ref = work.work_ref,
        claim_token = claim, owner_epoch = epoch, input_digest = work.input_digest, phase = "reserved", reserve_record_id = record_id}}, nil
end

local function with_work(tx: sql.Transaction, session: Session, turn: Turn): (Active?, Result?)
    local work, work_error = journal.work(tx, turn.work_ref, session.workspace_id)
    if not work then return nil, records.missing(work_error, "turn work") end
    return {turn = turn, work = work, session = session}, nil
end

-- in_flight is the session's turn in flight. A turn an earlier owner left is
-- taken over under a new claim, which fences the holder of the old one.
function M.in_flight(tx: sql.Transaction, who: Principal, session: Session): (Active?, Result?)
    local turn, turn_error = journal.active_turn(tx, session.session_ref)
    if turn_error then return nil, storage(turn_error) end
    if not turn then return nil, nil end
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return nil, stopped end
    if turn.owner_epoch ~= epoch then
        local op, op_failure = records.step(who, session.workspace_id, "turn_recover")
        if not op then return nil, op_failure end
        local _, _, refused = records.append(tx, session, op, "turn.recovered", turn.work_ref, turn.owner_epoch + 1,
            {turn = turn.turn_ref, previous_epoch = turn.owner_epoch, owner_epoch = epoch})
        if refused then return nil, refused end
        turn.claim_token, turn.owner_epoch = records.allocate_id(), epoch
        local update_error = journal.recover_turn(tx, turn.claim_token, epoch, turn.turn_ref)
        if update_error then return nil, storage(update_error) end
    end
    return with_work(tx, session, turn)
end

-- claimed is the turn a holder names with its claim, fenced by the owner that
-- issued it.
function M.claimed(tx: sql.Transaction, who: Principal, turn_ref: string, claim: string): (Active?, Result?)
    local turn, turn_error = journal.turn(tx, turn_ref)
    if not turn then return nil, records.missing(turn_error, "turn") end
    local session, session_error = journal.session(tx, turn.session_ref, access.visible(who, turn.session_ref))
    if not session then return nil, records.missing(session_error, "turn session") end
    if turn.claim_token ~= claim then return nil, failure("DENIED", "turn claim is invalid") end
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return nil, stopped end
    if turn.owner_epoch ~= epoch then return nil, failure("STALE", "turn belongs to an earlier owner epoch") end
    return with_work(tx, session, turn)
end

-- accept starts a reserved turn: the agent took its message. A prompt a hook
-- reports starts it only for the attached attempt.
function M.accept(tx: sql.Transaction, who: Principal, active: Active, checkpoint: Row, key: string): Result
    local session, turn, work = active.session, active.turn, active.work
    local checkpoint_json, checkpoint_error = records.encode(checkpoint)
    if not checkpoint_json then return failure("INVALID_ARGUMENT", checkpoint_error or "turn checkpoint is invalid") end
    local op, stop = records.begin(tx, who, session.workspace_id, "turn_accept", key, {turn = turn.turn_ref, checkpoint = checkpoint_json})
    if not op then return assert(stop) end
    if turn.phase ~= "reserved" or work.phase ~= "reserved" then return failure("CONFLICT", "only a reserved turn can be accepted") end
    if turn.input_digest ~= work.input_digest then return failure("CONFLICT", "accepted input digest does not match the frozen work") end
    if checkpoint.hook_event ~= nil then
        local route = journal.route(session)
        if not route or session.state ~= "active" or route.native_attempt_id ~= checkpoint.attempt_id then
            return failure("STALE", "prompt belongs to an inactive native attachment")
        end
    end
    local record_id, sequence, refused = records.append(tx, session, op, "turn.accepted", work.work_ref, work.revision + 1,
        {turn = turn.turn_ref, input_digest = turn.input_digest})
    if not record_id then return assert(refused) end
    local progress = records.now_ms()
    local update_error = journal.accept_turn(tx, checkpoint_json, record_id, progress, turn.turn_ref, turn.owner_epoch)
        or journal.start_budget(tx, progress, session.session_ref) or journal.accept_work(tx, work.work_ref)
    if update_error then return storage(update_error) end
    turn.phase, turn.checkpoint_json, work.phase, work.revision = "accepted", checkpoint_json, "accepted", work.revision + 1
    return records.finish(tx, op, work.work_ref, {session = session.session_ref, work = work.work_ref, turn = turn.turn_ref, state = "accepted",
        operation = op.ref, committed_at = op.now, sequence = sequence})
end

-- settle ends an accepted turn and its work with the one result it keeps.
function M.settle(tx: sql.Transaction, who: Principal, active: Active, result: Settled, key: string): Result
    local session, turn, work = active.session, active.turn, active.work
    local result_json, result_error = records.encode(result)
    if not result_json then return failure("INVALID_ARGUMENT", result_error or "work result is invalid") end
    local op, stop = records.begin(tx, who, session.workspace_id, "work_settle", key, {turn = turn.turn_ref, result = result_json})
    if not op then return assert(stop) end
    if turn.phase ~= "accepted" or work.phase ~= "accepted" then return failure("CONFLICT", "only accepted work can be settled") end
    local used, uncounted = usage.turn(tx, session.thread_id, turn, result.state == "succeeded" and result.usage or nil)
    if not used then return assert(uncounted) end
    local record_id, sequence, refused = records.append(tx, session, op, "work.settled", work.work_ref, work.revision + 1,
        {turn = turn.turn_ref, state = result.state, result_digest = records.digest(result_json), usage = used})
    if not record_id then return assert(refused) end
    local update_error = journal.settle_turn(tx, record_id, turn.turn_ref, turn.owner_epoch)
        or journal.settle_work(tx, work.revision + 1, result_json, work.work_ref)
    if update_error then return storage(update_error) end
    turn.phase, work.phase, work.revision = "settled", "settled", work.revision + 1
    local inbox_failure = inbox.session_reply(tx, session, work.work_ref, result)
    if inbox_failure then return inbox_failure end
    return records.finish(tx, op, work.work_ref, {session = session.session_ref, work = work.work_ref, turn = turn.turn_ref, phase = "settled",
        result = result, operation = op.ref, committed_at = op.now, sequence = sequence})
end

-- doubt records that the outcome of an accepted turn cannot be proved.
function M.doubt(tx: sql.Transaction, who: Principal, active: Active, evidence: Evidence, key: string): Result
    local session, turn, work = active.session, active.turn, active.work
    local evidence_json, evidence_error = records.encode(evidence)
    if not evidence_json then return failure("INVALID_ARGUMENT", evidence_error or "uncertainty evidence is invalid") end
    local op, stop = records.begin(tx, who, session.workspace_id, "work_uncertain", key, {turn = turn.turn_ref, evidence = evidence_json})
    if not op then return assert(stop) end
    if turn.phase ~= "accepted" or work.phase ~= "accepted" then return failure("CONFLICT", "only an accepted turn can be marked uncertain") end
    local _, sequence, refused = records.append(tx, session, op, "work.uncertain", work.work_ref, work.revision + 1, evidence)
    if refused then return refused end
    local update_error = journal.mark_uncertain(tx, evidence_json, work.work_ref)
    if update_error then return storage(update_error) end
    return records.finish(tx, op, work.work_ref, {session = session.session_ref, work = work.work_ref, turn = turn.turn_ref,
        state = "uncertain", evidence = evidence, operation = op.ref, committed_at = op.now, sequence = sequence})
end

-- observe appends what an accepted turn did, with the checkpoint it reached.
function M.observe(tx: sql.Transaction, who: Principal, active: Active, observed: record_types.Observation, checkpoint: Row?, key: string): Result
    local session, turn, work = active.session, active.turn, active.work
    local observation_json, observation_error = records.encode(observed)
    if not observation_json then return failure("INVALID_ARGUMENT", observation_error or "turn observation is invalid") end
    local checkpoint_json: string? = nil
    if checkpoint then
        local encoded, checkpoint_error = records.encode(checkpoint)
        if not encoded then return failure("INVALID_ARGUMENT", checkpoint_error or "turn checkpoint is invalid") end
        checkpoint_json = encoded
    end
    local op, stop = records.begin(tx, who, session.workspace_id, "turn_observation", key,
        {turn = turn.turn_ref, observation = observation_json, checkpoint = checkpoint_json})
    if not op then return assert(stop) end
    if turn.phase ~= "accepted" or work.phase ~= "accepted" then return failure("CONFLICT", "only an accepted turn may append observations") end
    local before, uncounted = usage.turn(tx, session.thread_id, turn, nil)
    if not before then return assert(uncounted) end
    local _, sequence, refused = records.append(tx, session, op, "turn.observation", work.work_ref, work.revision,
        {turn = turn.turn_ref, observation = observed})
    if refused then return refused end
    local after, unread = usage.turn(tx, session.thread_id, turn, nil)
    if not after then return assert(unread) end
    local function tokens(used: usage.Usage): integer
        return math.floor(math.min(bounds.MAX_SAFE_INTEGER, (used.input_tokens or 0) + (used.output_tokens or 0)))
    end
    local steps = observed.data.type == "turn.signal" and observed.data.phase == "started" and 1 or 0
    local update_error = (checkpoint_json and journal.checkpoint_turn(tx, checkpoint_json, turn.turn_ref, turn.owner_epoch) or nil)
        or journal.turn_progress(tx, records.now_ms(), turn.turn_ref, turn.owner_epoch)
        or journal.session_progress(tx, op.now, steps, (after.tool_calls or 0) - (before.tool_calls or 0), tokens(after) - tokens(before), session.session_ref)
    if update_error then return storage(update_error) end
    return records.finish(tx, op, work.work_ref, {session = session.session_ref, work = work.work_ref, turn = turn.turn_ref,
        event_key = observed.event_key, operation = op.ref, committed_at = op.now, sequence = sequence})
end

-- cancel settles queued work at once and records the request on work an agent
-- has; its turn then settles once its process is proved stopped.
function M.cancel(tx: sql.Transaction, who: Principal, work_ref: string, reason: string?, key: string): Result
    local workspace = access.reach(who, work_ref, "cancel")
    if not workspace then return failure("DENIED", "cancellation requires a host workspace grant") end
    local op, stop = records.begin(tx, who, workspace, "work_cancel", key, {work = work_ref, reason = reason})
    if not op then return assert(stop) end
    local work, work_error = journal.work(tx, work_ref, workspace)
    if not work then return records.missing(work_error, "work") end
    local session, session_error = journal.session(tx, work.session_ref, workspace)
    if not session then return records.missing(session_error, "work session") end
    if work.phase == "queued" then
        local summary = reason or "work cancelled before executor activation"
        local cancelled: Settled = {state = "cancelled", error = {code = "CANCELLED", message = summary}, artifacts = {"work was cancelled before executor activation"}}
        local result_json, result_error = records.encode(cancelled)
        if not result_json then return failure("INVALID_ARGUMENT", result_error or "cancellation reason is invalid") end
        local _, _, refused = records.append(tx, session, op, "work.cancelled", work_ref, work.revision + 1, {before_activation = true, reason = summary})
        refused = refused or inbox.session_reply(tx, session, work_ref, cancelled)
        if refused then return refused end
        local update_error = journal.cancel_queued_work(tx, result_json, work_ref)
        if update_error then return storage(update_error) end
    elseif work.phase ~= "settled" then
        local _, _, refused = records.append(tx, session, op, "work.cancel_requested", work_ref, work.revision + 1, {reason = reason or ""})
        if refused then return refused end
        local update_error = journal.insert_cancellation(tx, work_ref, op.ref, reason, op.now) or journal.mark_cancelling(tx, work_ref)
        if update_error then return storage(update_error) end
    end
    return records.finish(tx, op, work_ref, {operation = op.ref, subject = work_ref, state = "requested", effect = "cancel"})
end

-- drain cancels every unsettled work of a session whose agent is proved
-- stopped; the turn in flight settles with what proved it.
function M.drain(tx: sql.Transaction, who: Principal, session: Session, attempt: string, artifacts: {string}, key: (string, string) -> string): Result?
    local works, works_error = journal.unsettled_works(tx, session.session_ref)
    if not works then return storage(works_error or "read unsettled work") end
    for _, work in ipairs(works) do
        local cancelled = M.cancel(tx, who, work.work_ref, "session closed", key("window-close-cancel", work.work_ref))
        if not cancelled.ok then return cancelled end
    end
    local active, refused = M.in_flight(tx, who, session)
    if not active then return refused end
    if active.turn.phase == "reserved" then
        local accepted = M.accept(tx, who, active, {attempt_id = attempt}, key("window-close-accept", active.turn.turn_ref))
        if not accepted.ok then return accepted end
    end
    local settled = M.settle(tx, who, active, {state = "cancelled", error = {code = "CANCELLED", message = "session closed"}, artifacts = artifacts},
        key("cancel-settle", active.turn.turn_ref))
    return not settled.ok and settled or nil
end

-- refuse fails every message that waits for an agent that did not start, with
-- why it did not: the reserved one and each queued one. A turn an agent has
-- already taken is its own.
function M.refuse(tx: sql.Transaction, who: Principal, session: Session, attempt: string, reason: string, key: (string, string) -> string): Result?
    while true do
        local active, stopped = M.in_flight(tx, who, session)
        if not active and not stopped then active, stopped = M.reserve(tx, who, session, nil) end
        if stopped then return stopped end
        if not active or active.turn.phase ~= "reserved" then return nil end
        local accepted = M.accept(tx, who, active, {attempt_id = attempt}, key("start-failed-accept", active.turn.turn_ref))
        if not accepted.ok then return accepted end
        local settled = M.settle(tx, who, active, {state = "failed", error = {code = M.START_FAILED, message = reason}},
            key("start-failed", active.turn.turn_ref))
        if not settled.ok then return settled end
    end
end

-- typed is the message of a reserved turn as its terminal takes it, naming a
-- sender other than the session the way Sessions lists it.
function M.typed(tx: sql.Transaction, who: Principal, active: Active, attempt: string): (Typed?, Result?)
    local work = active.work
    local input, input_error = records.decode_json(work.input_json)
    if input_error then return nil, failure("INTERNAL", input_error) end
    local sender: string? = nil
    if work.sender_id ~= work.session_ref then
        sender = work.sender_id
        local from = work.sender_kind == "session" and journal.session(tx, work.sender_id, access.visible(who, work.sender_id)) or nil
        local title = from and session_store.shown_title(tx, from) or nil
        if title and title ~= "" then sender = title end
    end
    return {kind = "type", turn = active.turn.turn_ref, claim = active.turn.claim_token, input = input, sender = sender, attempt_id = attempt}, nil
end

-- plan reserves the next message for a session whose terminal can take it
-- and says what its terminal needs. After a failed turn nothing is typed: the
-- queue waits until the agent takes a prompt in its terminal, or restarts.
-- Nothing is typed either while the agent reports a screen only the person
-- answers.
function M.plan(tx: sql.Transaction, who: Principal, session: Session, route: Route): (Plan?, Result?)
    if session.state == "suspended" then return {kind = "resume"}, nil end
    if session.state ~= "active" then return {kind = "none"}, nil end
    local turn, turn_error = journal.active_turn(tx, session.session_ref)
    if turn_error then return nil, storage(turn_error) end
    if turn and turn.phase == "reserved" then return {kind = "resume"}, nil end
    if turn then return {kind = "none"}, nil end
    local attempt = route.native_attempt_id
    if not attempt then return {kind = "resume"}, nil end
    local input, input_error = journal.terminal_input(tx, session.session_ref, attempt)
    if not input then return nil, storage(input_error or "read attempt turns") end
    local prompt, unread = session_store.prompt_of(tx, route, attempt)
    if unread then return nil, unread end
    if input == "unproven" and prompt ~= "ready" then return {kind = "resume", await_turn = true}, nil end
    if input == "held" or prompt == "waiting" then
        local queued, queue_error = journal.queued_work(tx, session.session_ref, nil)
        if queue_error then return nil, storage(queue_error) end
        if not queued then return {kind = "idle"}, nil end
        local why = input == "held" and "the agent's last turn failed; the message waits until the agent takes a prompt or restarts"
            or "the agent waits for the person in its window; the message waits"
        return {kind = "warn", message = why}, nil
    end
    local active, refused = M.reserve(tx, who, session, nil)
    if refused then return nil, refused end
    if not active then return {kind = "idle"}, nil end
    local marked = session_store.prompt_typed(tx, session, attempt)
    if not marked.ok then return nil, marked end
    return M.typed(tx, who, active, attempt)
end

return M

-- MIT. SQL repository for the Sessions journal in the Threads owner transaction.
-- Its typed rows are the columns the schema constrains.
local sql = require("sql")
local json = require("json")
local bounds = require("bounds")
local transaction = require("transaction")
local M = {}
type Row = {[string]: unknown}
type Session = {session_ref: string, thread_id: string, workspace_id: string, owner_actor: string, title: string, name: string?,
    state: string, revision: integer, created_at: string, updated_at: string, route_json: string}
type Work = {work_ref: string, session_ref: string, workspace_id: string, sequence: integer, revision: integer,
    phase: string, input_json: string, input_digest: string, output_schema: string, sender_kind: "session" | "principal", sender_id: string,
    result_json: string?, uncertainty_json: string?, operation_ref: string, created_at: string}
type Turn = {turn_ref: string, session_ref: string, work_ref: string, claim_token: string, owner_epoch: integer,
    input_digest: string, phase: string, checkpoint_json: string?, reserve_record_id: string, last_progress_at_ms: integer?}
type PlacementMethods = {reconcile: string?, stop: string?, activity: string?}
-- Route is what admission decided for the session and its current attempt.
type Route = {session_ref: string, thread_id: string, owner_id: string, workspace_id: string, action_id: string, delivery: string?,
    provider: string?, definition: string?, driver_binding_ref: string?, profile_id: string?, plan_digest: string?, native_attempt_id: string?,
    prompt_attempt_id: string?, prompt_epoch: integer?, prompt_state: string?,
    origin_request_id: string?, operation_key: string?, placement_methods: PlacementMethods?, authority: unknown, effective_profile: unknown,
    profile_digest: string?, saved_profile_id: string?, saved_profile_revision: integer?, trait_ceiling: unknown, overrides: unknown}

local function integer(value: unknown): integer?
    if type(value) ~= "number" or value ~= math.floor(value) or value < 0 or value > bounds.MAX_SAFE_INTEGER then return nil end
    return math.floor(value)
end

local function query_one(tx: sql.Transaction, statement: string, params: {unknown}, label: string): (Row?, string?)
    local rows, query_error = transaction.query(tx, statement, params, "read " .. label)
    if not rows then return nil, query_error end
    if #rows > 1 then return nil, label .. " rows are corrupt" end
    return rows[1], nil
end

local execute = transaction.execute

-- route reads the admission facts the session stores as JSON.
function M.route(session: Session): (Route?, string?)
    local decoded, err = json.decode(session.route_json)
    if err or type(decoded) ~= "table" then return nil, "session route is corrupt" end
    return decoded :: Route, nil
end

-- checkpoint reads where an accepted turn stands in its agent: the attempt
-- that took it, and what its carrier keeps. A turn no agent took has none.
function M.checkpoint(stored: unknown): (Row?, string?)
    if stored == nil then return nil, nil end
    local checkpoint = type(stored) == "string" and bounds.object((json.decode(stored))) or nil
    if not checkpoint or (checkpoint.attempt_id ~= nil and not bounds.id(checkpoint.attempt_id)) then return nil, "turn checkpoint is corrupt" end
    return checkpoint, nil
end

function M.session(tx: sql.Transaction, session_ref: string, workspace: string?): (Session?, string?)
    local row, err = query_one(tx, "SELECT session_ref, thread_id, workspace_id, owner_actor, title, name, state, revision, created_at, updated_at, route_json " ..
        "FROM bee_sessions WHERE session_ref = ? AND (? IS NULL OR workspace_id = ?)", {session_ref, workspace or sql.NULL, workspace or sql.NULL}, "session")
    return row and row :: Session, err
end

local WORK = "SELECT work_ref, session_ref, workspace_id, sequence, revision, phase, input_json, input_digest, " ..
    "output_schema, sender_kind, sender_id, result_json, uncertainty_json, operation_ref, created_at FROM bee_session_work "

function M.work(tx: sql.Transaction, work_ref: string, workspace: string?): (Work?, string?)
    local row, err = query_one(tx, WORK .. "WHERE work_ref = ? AND (? IS NULL OR workspace_id = ?)", {work_ref, workspace or sql.NULL, workspace or sql.NULL}, "work")
    return row and row :: Work, err
end

-- queued_work is the oldest queued work of a session, or the one named.
function M.queued_work(tx: sql.Transaction, session_ref: string, work_ref: string?): (Work?, string?)
    local row, err = query_one(tx, WORK .. "WHERE session_ref = ? AND phase = 'queued' AND (? IS NULL OR work_ref = ?) ORDER BY sequence LIMIT 1",
        {session_ref, work_ref or sql.NULL, work_ref or sql.NULL}, "queued work")
    return row and row :: Work, err
end

function M.unsettled_works(tx: sql.Transaction, session_ref: string): ({Work}?, string?)
    local rows, err = transaction.query(tx, WORK .. "WHERE session_ref = ? AND phase <> 'settled' ORDER BY sequence", {session_ref}, "read unsettled work")
    if not rows then return nil, err end
    return rows :: {Work}, nil
end

local TURN = "SELECT turn_ref, session_ref, work_ref, claim_token, owner_epoch, input_digest, phase, checkpoint_json, " ..
    "reserve_record_id, last_progress_at_ms FROM bee_session_turns "

function M.turn(tx: sql.Transaction, turn_ref: string): (Turn?, string?)
    local row, err = query_one(tx, TURN .. "WHERE turn_ref = ?", {turn_ref}, "turn")
    return row and row :: Turn, err
end

-- active_turn is the one turn a session has in flight.
function M.active_turn(tx: sql.Transaction, session_ref: string): (Turn?, string?)
    local row, err = query_one(tx, TURN .. "WHERE session_ref = ? AND phase IN ('reserved','accepted')", {session_ref}, "active turn")
    return row and row :: Turn, err
end

function M.operation_receipt(tx: sql.Transaction, workspace: string, actor: string,
    operation_key: string): (Row?, string?)
    return query_one(tx, "SELECT operation, request_digest, receipt_json FROM bee_session_operations " ..
        "WHERE workspace_id = ? AND owner_actor = ? AND operation_key = ?", {workspace, actor, operation_key}, "operation receipt")
end

function M.insert_operation(tx: sql.Transaction, workspace: string, actor: string, operation_key: string,
    operation_ref: string, operation: string, request_digest: string, target_ref: string?, receipt_json: string,
    committed_at: string): string?
    return execute(tx, "INSERT INTO bee_session_operations (workspace_id, owner_actor, operation_key, operation_ref, operation, " ..
        "request_digest, target_ref, receipt_json, committed_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", {workspace, actor, operation_key, operation_ref, operation, request_digest, target_ref or sql.NULL, receipt_json, committed_at}, "store operation receipt")
end

function M.head(tx: sql.Transaction, thread_id: string): (Row?, string?)
    return query_one(tx, "SELECT head_sequence FROM bee_thread_heads WHERE thread_id = ?", {thread_id}, "journal head")
end

function M.interactive_thread(tx: sql.Transaction, existing_thread: string): (Row?, string?)
    return query_one(tx, "SELECT owner_actor, workspace_id FROM bee_thread_heads WHERE thread_id = ?", {existing_thread}, "interactive thread")
end

function M.insert_session(tx: sql.Transaction, session_ref: string, thread_id: string, workspace: string,
    caller: string, title: string, now: string, stored_route_json: string): string?
    return execute(tx, "INSERT INTO bee_sessions (session_ref, thread_id, workspace_id, owner_actor, title, state, revision, created_at, updated_at, route_json) " ..
        "VALUES (?, ?, ?, ?, ?, 'active', 1, ?, ?, ?)", {session_ref, thread_id, workspace, caller, title, now, now, stored_route_json}, "create session")
end

function M.attach_session(tx: sql.Transaction, route_json: string, now: string, session_ref: string): string?
    return execute(tx, "UPDATE bee_sessions SET route_json = ?, state = 'active', revision = revision + 1, updated_at = ? WHERE session_ref = ?", {route_json, now, session_ref}, "attach session window")
end

-- store_prompt stores the route of a session whose prompt fact changed.
function M.store_prompt(tx: sql.Transaction, route_json: string, session_ref: string): string?
    return execute(tx, "UPDATE bee_sessions SET route_json = ? WHERE session_ref = ?", {route_json, session_ref}, "record the agent's prompt")
end

function M.consumption(tx: sql.Transaction, session: string): (Row?, string?)
    return query_one(tx, "SELECT budget_started_at_ms, provider_steps, tool_calls, tokens FROM bee_sessions WHERE session_ref = ?", {session}, "session budget consumption")
end

function M.work_counts(tx: sql.Transaction, session_ref: string): ({Row}?, string?)
    return transaction.query(tx, "SELECT phase, COUNT(*) AS count, " ..
        "SUM(CASE WHEN uncertainty_json IS NOT NULL THEN 1 ELSE 0 END) AS uncertain " ..
        "FROM bee_session_work WHERE session_ref = ? GROUP BY phase", {session_ref}, "count session work")
end

function M.unreconciled_turns(tx: sql.Transaction, session_ref: string, epoch: integer): (Row?, string?)
    return query_one(tx, "SELECT COUNT(*) AS count FROM bee_session_turns " ..
        "WHERE session_ref = ? AND phase IN ('reserved','accepted') AND owner_epoch <> ?", {session_ref, epoch}, "unreconciled session turns")
end

function M.last_result(tx: sql.Transaction, session_ref: string): ({Row}?, string?)
    return transaction.query(tx, "SELECT work_ref, result_json, created_at FROM bee_session_work WHERE session_ref = ? AND phase = 'settled' ORDER BY sequence DESC LIMIT 1",
        {session_ref}, "read last session result")
end

-- first_work is the first work the session's owner sent, or the session
-- recorded for a prompt typed into its own window.
function M.first_work(tx: sql.Transaction, session_ref: string, owner_actor: string): (Row?, string?)
    return query_one(tx, "SELECT input_json FROM bee_session_work WHERE session_ref = ? AND ((sender_kind = 'principal' AND sender_id = ?) OR (sender_kind = 'session' AND sender_id = ?)) ORDER BY sequence LIMIT 1",
        {session_ref, owner_actor, session_ref}, "first session work")
end

type TerminalInput = "ready" | "held" | "unproven"
-- terminal_input reports what a native attempt's last ended turn proves about
-- its terminal: ready to take a typed message; held after a turn that failed,
-- whose screen may ask the person something; or unproven before any turn ends,
-- when only the agent's own session start can prove its prompt.
function M.terminal_input(tx: sql.Transaction, session_ref: string, attempt_id: string): (TerminalInput?, string?)
    local rows, err = transaction.query(tx, "SELECT COALESCE(json_extract(w.result_json, '$.error.code'), '') AS code " ..
        "FROM bee_session_turns t JOIN bee_session_work w ON w.work_ref = t.work_ref JOIN bee_thread_records r ON r.record_id = t.settle_record_id " ..
        "WHERE t.session_ref = ? AND t.phase = 'settled' AND json_extract(t.checkpoint_json, '$.attempt_id') = ? " ..
        "AND COALESCE(json_extract(w.result_json, '$.error.code'), '') NOT IN ('UNDELIVERED', 'AGENT_EXITED', 'START_FAILED') ORDER BY r.sequence DESC LIMIT 1", {session_ref, attempt_id}, "read attempt turns")
    if not rows then return nil, err end
    if #rows == 0 then return "unproven", nil end
    return rows[1].code == "INTERACTIVE_FAILED" and "held" or "ready", nil
end

-- waiting_sessions lists the window sessions with a message no agent has taken
-- and no turn an agent began: what a node that stopped left to deliver.
function M.waiting_sessions(tx: sql.Transaction): ({Row}?, string?)
    return transaction.query(tx, "SELECT s.session_ref, s.workspace_id, s.owner_actor FROM bee_sessions s " ..
        "WHERE s.state IN ('active', 'suspended') AND json_extract(s.route_json, '$.delivery') = 'hook' " ..
        "AND EXISTS (SELECT 1 FROM bee_session_work w WHERE w.session_ref = s.session_ref AND w.phase IN ('queued', 'reserved')) " ..
        "AND NOT EXISTS (SELECT 1 FROM bee_session_turns t WHERE t.session_ref = s.session_ref AND t.phase = 'accepted') ORDER BY s.session_ref", {}, "read waiting sessions")
end

function M.workspaces(tx: sql.Transaction): ({Row}?, string?)
    return transaction.query(tx, "SELECT DISTINCT workspace_id FROM bee_sessions", {}, "read session workspaces")
end

function M.scan_sessions(tx: sql.Transaction, workspaces: {string}, cursor: string?, limit: integer): ({Row}?, string?)
    local parameters: {unknown} = {}
    local placeholders: {string} = {}
    for _, workspace in ipairs(workspaces) do
        parameters[#parameters + 1] = workspace
        placeholders[#placeholders + 1] = "?"
    end
    parameters[#parameters + 1] = cursor or sql.NULL
    parameters[#parameters + 1] = cursor or sql.NULL
    parameters[#parameters + 1] = limit
    return transaction.query(tx, "SELECT session_ref, workspace_id FROM bee_sessions WHERE workspace_id IN (" ..
            table.concat(placeholders, ",") .. ") AND (? IS NULL OR session_ref > ?) ORDER BY session_ref LIMIT ?", parameters, "scan sessions")
end

-- end_intervals closes what a session's traits listen to at its last record.
function M.end_intervals(tx: sql.Transaction, session_ref: string, sequence: integer): string?
    return execute(tx, "UPDATE bee_session_trait_intervals SET end_sequence = ? WHERE session_ref = ? AND end_sequence IS NULL", {sequence, session_ref}, "close session listen intervals")
end

function M.transition_session(tx: sql.Transaction, target: string, revision: integer, now: string, session_ref: string,
    expected_revision: integer): string?
    return execute(tx, "UPDATE bee_sessions SET state = ?, revision = ?, updated_at = ? WHERE session_ref = ? AND revision = ?", {target, revision, now, session_ref, expected_revision}, "update session lifecycle")
end

function M.insert_work(tx: sql.Transaction, work_ref: string, session_ref: string, workspace: string,
    sequence: integer, input_json: string, input_digest: string, output_schema: string, sender_kind: string,
    caller: string, op_ref: string, now: string): string?
    return execute(tx, "INSERT INTO bee_session_work (work_ref, session_ref, workspace_id, sequence, revision, phase, input_json, input_digest, " ..
        "output_schema, sender_kind, sender_id, result_json, operation_ref, created_at) VALUES (?, ?, ?, ?, 1, 'queued', ?, ?, ?, ?, ?, NULL, ?, ?)", {work_ref, session_ref, workspace, sequence, input_json, input_digest, output_schema, sender_kind, caller, op_ref, now}, "enqueue work")
end

function M.work_execution(tx: sql.Transaction, work_ref: string): (Row?, string?)
    return query_one(tx, "SELECT t.turn_ref, t.claim_token, t.owner_epoch, t.phase AS turn_phase, " ..
        "t.checkpoint_json, c.work_ref AS cancellation_work_ref, c.reason AS cancellation_reason " ..
        "FROM bee_session_work w LEFT JOIN bee_session_turns t ON t.work_ref = w.work_ref AND t.phase IN ('reserved','accepted') " ..
        "LEFT JOIN bee_session_work_cancellations c ON c.work_ref = w.work_ref WHERE w.work_ref = ?", {work_ref}, "work execution state")
end

function M.work_history(tx: sql.Transaction, session_ref: string, cursor: integer, limit: integer): ({Row}?, string?)
    return transaction.query(tx, "SELECT work_ref, sequence, input_json, created_at FROM bee_session_work WHERE session_ref = ? AND sequence > ? ORDER BY sequence LIMIT ?",
        {session_ref, cursor, limit}, "read session work history")
end

function M.cancel_queued_work(tx: sql.Transaction, result_json: string, work_ref: string): string?
    return execute(tx, "UPDATE bee_session_work SET phase = 'settled', revision = revision + 1, result_json = ? " ..
        "WHERE work_ref = ? AND phase = 'queued'", {result_json, work_ref}, "settle queued cancellation")
end

function M.insert_cancellation(tx: sql.Transaction, work_ref: string, op_ref: string, reason: string?,
    now: string): string?
    return execute(tx, "INSERT INTO bee_session_work_cancellations " ..
        "(work_ref, operation_ref, reason, requested_at) VALUES (?, ?, ?, ?) ON CONFLICT(work_ref) DO NOTHING", {work_ref, op_ref, reason or sql.NULL, now}, "record work cancellation")
end

function M.mark_cancelling(tx: sql.Transaction, work_ref: string): string?
    return execute(tx, "UPDATE bee_session_work SET revision = revision + 1 " ..
        "WHERE work_ref = ? AND phase IN ('reserved','accepted')", {work_ref}, "mark work cancelling")
end

-- operation reads one receipt of the principal by its reference or its key.
function M.operation(tx: sql.Transaction, workspace: string, caller: string, by: "operation_ref" | "operation_key", value: string): (Row?, string?)
    return query_one(tx, "SELECT operation_key, operation_ref, operation, target_ref, receipt_json, committed_at " ..
        "FROM bee_session_operations WHERE workspace_id = ? AND owner_actor = ? AND " .. by .. " = ?", {workspace, caller, value}, "operation")
end

function M.insert_turn(tx: sql.Transaction, turn_ref: string, session_ref: string, work_ref: string, claim: string,
    epoch: integer, input_digest: string, record_id: string, now: string): string?
    return execute(tx, "INSERT INTO bee_session_turns (turn_ref, session_ref, work_ref, claim_token, owner_epoch, input_digest, phase, " ..
        "checkpoint_json, reserve_record_id, accept_record_id, settle_record_id, created_at) " ..
        "VALUES (?, ?, ?, ?, ?, ?, 'reserved', NULL, ?, NULL, NULL, ?)", {turn_ref, session_ref, work_ref, claim, epoch, input_digest, record_id, now}, "reserve turn")
end

function M.reserve_work(tx: sql.Transaction, work_ref: string): string?
    return execute(tx, "UPDATE bee_session_work SET phase = 'reserved', revision = revision + 1 " ..
        "WHERE work_ref = ? AND phase = 'queued'", {work_ref}, "mark work reserved")
end

function M.recover_turn(tx: sql.Transaction, claim_token: string, epoch: integer, turn_ref: string): string?
    return execute(tx, "UPDATE bee_session_turns SET claim_token = ?, owner_epoch = ? WHERE turn_ref = ? AND phase IN ('reserved','accepted')", {claim_token, epoch, turn_ref}, "recover turn claim")
end

function M.mark_uncertain(tx: sql.Transaction, evidence_json: string, work_ref: string): string?
    return execute(tx, "UPDATE bee_session_work SET uncertainty_json = ?, revision = revision + 1 " ..
        "WHERE work_ref = ? AND phase = 'accepted'", {evidence_json, work_ref}, "mark work uncertain")
end

function M.accept_turn(tx: sql.Transaction, checkpoint_json: string, record_id: string, progress_at: integer,
    turn_ref: string, owner_epoch: integer): string?
    return execute(tx, "UPDATE bee_session_turns SET phase = 'accepted', checkpoint_json = ?, accept_record_id = ?, last_progress_at_ms = ? " ..
        "WHERE turn_ref = ? AND owner_epoch = ? AND phase = 'reserved'", {checkpoint_json, record_id, progress_at, turn_ref, owner_epoch}, "accept turn")
end

function M.start_budget(tx: sql.Transaction, now_ms: integer, session_ref: string): string?
    return execute(tx, "UPDATE bee_sessions SET budget_started_at_ms = CASE WHEN budget_started_at_ms = 0 THEN ? ELSE budget_started_at_ms END WHERE session_ref = ?", {now_ms, session_ref}, "start session budget clock")
end

function M.accept_work(tx: sql.Transaction, work_ref: string): string?
    return execute(tx, "UPDATE bee_session_work SET phase = 'accepted', revision = revision + 1 " ..
        "WHERE work_ref = ? AND phase = 'reserved'", {work_ref}, "mark work accepted")
end

function M.checkpoint_turn(tx: sql.Transaction, checkpoint_json: string, turn_ref: string,
    owner_epoch: integer): string?
    return execute(tx, "UPDATE bee_session_turns SET checkpoint_json = ? WHERE turn_ref = ? AND owner_epoch = ?", {checkpoint_json, turn_ref, owner_epoch}, "checkpoint turn observation")
end

function M.turn_progress(tx: sql.Transaction, now_ms: integer, turn_ref: string, owner_epoch: integer): string?
    return execute(tx, "UPDATE bee_session_turns SET last_progress_at_ms = ? " ..
        "WHERE turn_ref = ? AND owner_epoch = ? AND phase = 'accepted'", {now_ms, turn_ref, owner_epoch}, "record live turn progress")
end

function M.insert_wait(tx: sql.Transaction, wait_id: string, session_ref: string, turn_ref: string?, owner_epoch: integer,
    deadline_ms: integer): string?
    return execute(tx, "INSERT INTO bee_session_waits (wait_id, session_ref, turn_ref, owner_epoch, deadline_ms) VALUES (?, ?, ?, ?, ?)",
        {wait_id, session_ref, turn_ref or sql.NULL, owner_epoch, deadline_ms}, "record session wait")
end

function M.delete_wait(tx: sql.Transaction, wait_id: string): string?
    return execute(tx, "DELETE FROM bee_session_waits WHERE wait_id = ?", {wait_id}, "end session wait")
end

function M.delete_waits(tx: sql.Transaction, session_ref: string): string?
    return execute(tx, "DELETE FROM bee_session_waits WHERE session_ref = ?", {session_ref}, "end session waits")
end

-- delete_dead_waits removes the waits no call can still be in: those of an
-- earlier owner lifetime and those past their deadline.
function M.delete_dead_waits(tx: sql.Transaction, session_ref: string, epoch: integer, now_ms: integer): string?
    return execute(tx, "DELETE FROM bee_session_waits WHERE session_ref = ? AND (owner_epoch <> ? OR deadline_ms <= ?)",
        {session_ref, epoch, now_ms}, "remove dead session waits")
end

-- live_waits counts the calls the session's turn, or the session outside a
-- turn, is in.
function M.live_waits(tx: sql.Transaction, session_ref: string, turn_ref: string?, epoch: integer, now_ms: integer): (Row?, string?)
    return query_one(tx, "SELECT COUNT(*) AS count FROM bee_session_waits WHERE session_ref = ? AND turn_ref IS ? AND owner_epoch = ? AND deadline_ms > ?",
        {session_ref, turn_ref or sql.NULL, epoch, now_ms}, "live session waits")
end

function M.session_progress(tx: sql.Transaction, now: string, steps: integer, tools: integer, tokens: integer,
    session_ref: string): string?
    return execute(tx, "UPDATE bee_sessions SET updated_at = ?, provider_steps = MIN(9007199254740991, provider_steps + ?), tool_calls = MIN(9007199254740991, tool_calls + ?), tokens = MIN(9007199254740991, tokens + ?) WHERE session_ref = ?", {now, steps, tools, tokens, session_ref}, "record session consumption")
end

function M.settle_turn(tx: sql.Transaction, record_id: string, turn_ref: string, owner_epoch: integer): string?
    return execute(tx, "UPDATE bee_session_turns SET phase = 'settled', settle_record_id = ? " ..
        "WHERE turn_ref = ? AND owner_epoch = ? AND phase = 'accepted'", {record_id, turn_ref, owner_epoch}, "settle turn")
end

function M.settle_work(tx: sql.Transaction, next_revision: integer, checked_json: string, work_ref: string): string?
    return execute(tx, "UPDATE bee_session_work SET phase = 'settled', revision = ?, result_json = ? " ..
        "WHERE work_ref = ? AND phase = 'accepted'", {next_revision, checked_json, work_ref}, "settle work")
end

-- removal_requested reports whether a removal of the session waits for its
-- close, and whether any of its requests asked to remove the history too.
function M.removal_requested(tx: sql.Transaction, session_ref: string): (boolean?, boolean?, string?)
    local row, err = query_one(tx, "SELECT COUNT(*) AS count, COALESCE(MAX(json_extract(receipt_json, '$.history') = 1), 0) AS history " ..
        "FROM bee_session_operations WHERE operation = 'session_remove' AND target_ref = ?", {session_ref}, "session removal")
    if err or not row then return nil, nil, err or "read session removal" end
    return (integer(row.count) or 0) > 0, integer(row.history) == 1, nil
end

function M.rename_session(tx: sql.Transaction, name: string?, revision: integer, now: string, session_ref: string): string?
    return execute(tx, "UPDATE bee_sessions SET name = ?, revision = ?, updated_at = ? WHERE session_ref = ?",
        {name or sql.NULL, revision, now, session_ref}, "rename session")
end

-- thread_shared reports whether anyone besides the session and the thread's
-- owner takes part in the session's thread: another session, a member such
-- as an app instance, a peer bee or a session removed before, or another
-- thread whose messages, replies or watches point at it.
function M.thread_shared(tx: sql.Transaction, thread_id: string, session_ref: string): (boolean?, string?)
    local row, err = query_one(tx, "SELECT " ..
        "EXISTS(SELECT 1 FROM bee_sessions WHERE thread_id = ?1 AND session_ref <> ?2) " ..
        "OR EXISTS(SELECT 1 FROM bee_thread_members m JOIN bee_thread_heads h ON h.thread_id = m.thread_id " ..
        "WHERE m.thread_id = ?1 AND m.actor <> ?2 AND m.actor <> h.owner_actor) " ..
        "OR EXISTS(SELECT 1 FROM bee_thread_notices WHERE target_thread_id = ?1 AND watcher_thread_id <> ?1) " ..
        "OR EXISTS(SELECT 1 FROM bee_thread_inbox_items WHERE thread_id <> ?1 AND (sender_thread_id = ?1 OR reply_thread_id = ?1)) AS shared",
        {thread_id, session_ref}, "thread sharing")
    if err or not row then return nil, err or "read thread sharing" end
    return integer(row.shared) == 1, nil
end

-- remove_thread deletes a thread no one else takes part in, children first:
-- its deliveries, notices, inbox, work lifecycle, projections,
-- records, members and head. Its sessions are removed before.
function M.remove_thread(tx: sql.Transaction, thread_id: string): string?
    for _, statement in ipairs({
        "DELETE FROM bee_thread_subscription_pages WHERE subscription_id IN (SELECT subscription_id FROM bee_thread_subscriptions WHERE thread_id = ?1)",
        "DELETE FROM bee_thread_subscriptions WHERE thread_id = ?1",
        "DELETE FROM bee_thread_dispatches WHERE delivery_id IN (SELECT delivery_id FROM bee_thread_deliveries WHERE thread_id = ?1)",
        "DELETE FROM bee_thread_deliveries WHERE thread_id = ?1",
        "DELETE FROM bee_thread_claim_batches WHERE thread_id = ?1",
        "DELETE FROM bee_thread_obligations WHERE thread_id = ?1",
        "DELETE FROM bee_thread_carrier_events WHERE thread_id = ?1",
        "DELETE FROM bee_thread_notices WHERE watcher_thread_id = ?1 OR target_thread_id = ?1",
        "DELETE FROM bee_thread_inbox_items WHERE thread_id = ?1",
        "DELETE FROM bee_thread_inbox_epochs WHERE thread_id = ?1",
        "DELETE FROM bee_thread_settlements WHERE thread_id = ?1",
        "DELETE FROM bee_thread_turns WHERE thread_id = ?1",
        "DELETE FROM bee_attempts WHERE thread_id = ?1",
        "DELETE FROM bee_thread_actions WHERE thread_id = ?1",
        "DELETE FROM bee_thread_commands WHERE thread_id = ?1",
        "DELETE FROM bee_thread_projections WHERE thread_id = ?1",
        "DELETE FROM bee_thread_records WHERE thread_id = ?1",
        "DELETE FROM bee_thread_members WHERE thread_id = ?1",
        "DELETE FROM bee_thread_heads WHERE thread_id = ?1",
    }) do
        local err = execute(tx, statement, {thread_id}, "remove thread")
        if err then return err end
    end
    return nil
end

-- remove_session deletes the rows the journal keeps only for one closed
-- session, children first. The session's thread, its records and the
-- receipts of its removal stay.
function M.remove_session(tx: sql.Transaction, session_ref: string): string?
    for _, statement in ipairs({
        "DELETE FROM bee_session_hook_originals WHERE session_ref = ?",
        "DELETE FROM bee_session_hook_invocations WHERE session_ref = ?",
        "DELETE FROM bee_session_trait_intervals WHERE session_ref = ?",
        "DELETE FROM bee_session_traits WHERE session_ref = ?",
        "DELETE FROM bee_session_operations WHERE operation <> 'session_remove' AND (target_ref = ?1 OR target_ref IN (SELECT work_ref FROM bee_session_work WHERE session_ref = ?1) OR target_ref IN (SELECT turn_ref FROM bee_session_turns WHERE session_ref = ?1))",
        "DELETE FROM bee_session_waits WHERE session_ref = ?",
        "DELETE FROM bee_session_work_cancellations WHERE work_ref IN (SELECT work_ref FROM bee_session_work WHERE session_ref = ?)",
        "DELETE FROM bee_session_turns WHERE session_ref = ?",
        "DELETE FROM bee_session_work WHERE session_ref = ?",
        "DELETE FROM bee_attempt_texts WHERE part = 'checkpoint' AND attempt_id IN (SELECT attempt_id FROM bee_attempts WHERE session_ref = ?)",
        "DELETE FROM bee_sessions WHERE session_ref = ?",
    }) do
        local err = execute(tx, statement, {session_ref}, "remove session")
        if err then return err end
    end
    return nil
end

return M

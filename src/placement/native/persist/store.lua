-- MIT. bee_attempts: one row is one execution, from the spec it runs to the
-- proof of its end. Every change is one transaction that checks the state
-- machine and who asks, and appends to the attempt's log.
local sql = require("sql")
local json = require("json")
local uuid = require("uuid")
local process = require("process")
local security = require("security")
local time = require("time")
local env = require("env")
local node_database = require("node_database")
local types = require("types")
local placement_decode = require("placement_decode")
local transitions = require("transitions")
local spec_codec = require("spec")
local bounds = require("bounds")
local utf8_text = require("utf8_text")
local M = {}
M.MAX_EVIDENCE_PAGE = 64
-- An attempt keeps the last lines of its log; thread records tell the rest.
M.MAX_LOG = 64
M.MAX_DETAIL_BYTES = 2048
M.MAX_FAILURE_BYTES = 4096
M.MAX_PREPARER_STATE_BYTES = 65536
-- The right to run an attempt: to attach to it, start it, open its window and
-- end its input. Only the processes that carry an agent hold it; the owner
-- alone may read, stop and clean what it started.
M.RUN = "bee.placement.attempt.run"
-- The right to record what placement observed; placement's own code holds it.
M.SUPERVISE = "bee.placement.attempt.supervise"
-- The right of the owners of grants and credentials to end the attempts that
-- rest on one they take back.
M.REVOKE = "bee.placement.attempt.revoke"
-- The person's word that an agent is gone.
M.CLEAR = "bee.placement.attempt.clear"
type Row = {[string]: unknown}
-- One planned preparer of an attempt and what became of it.
type Preparer = {binding_id: string, plan: string, setup: string, cleanup: string, state: unknown,
    outcome: "planned" | "cleaned" | "retained", failure: string?, failed_at: integer?}
-- The facts a change may carry; the state machine names which of them.
type Facts = {home_key: string?, attachment_generation: integer?, recipient: unknown?, pid: integer?, pgid: integer?,
    identity_json: string?, exit_code: integer?, exit_signal: integer?, exit_source: string?, stop_mode: types.StopMode?, cleanup_error: string?, trust_json: string?}
-- Update names one change of the state machine, its facts and its log line.
type Update = {
    change: string,
    facts: Facts?,
    preparers: (({Preparer}, integer) -> string?)?,
    evidence: {kind: string, detail: string},
}
-- wrote: this call recorded the settlement it answers.
type Result = {ok: boolean, code: string?, message: string?, attempt: types.Attempt?, wrote: boolean?}
-- What a placement adds to the spec it records: what it can promise and the
-- container a Docker attempt runs in.
type Placed = {kind: "native" | "docker", capability: types.Capability, exit_observation: types.ExitObservation, host_json: string?}
function M.now(): string
    return time.now():utc():format("2006-01-02T15:04:05.000Z07:00")
end
-- The machine's current boot, as the host names it; absent where the
-- platform names none.
M.HOST_BOOT = "bee.placement.native.env:host_boot_id"
function M.host_boot(): string?
    local value = env.get(M.HOST_BOOT)
    if type(value) ~= "string" or value == "" then return nil end
    return value
end
function M.open(): (sql.DB?, string?)
    return node_database.open()
end
local integer = bounds.integer
local function text(value: unknown): string?
    if type(value) ~= "string" then return nil end
    return value
end
local function project(row: Row): (types.Attempt?, string?)
    local attempt_id, action_id, owner_id = bounds.id(row.attempt_id), bounds.id(row.action_id), bounds.id(row.owner_id)
    local request_digest = bounds.text(row.request_digest, 64)
    local execution = placement_decode.execution(row.execution_state)
    local cleanup = placement_decode.cleanup(row.cleanup_state)
    local capability = placement_decode.capability(row.capability)
    local required = placement_decode.capability(row.required_cleanup)
    local observation = placement_decode.exit_observation(row.exit_observation)
    local code, signal = integer(row.exit_code), integer(row.exit_signal)
    local owner_incarnation = bounds.count(row.owner_incarnation)
    local attachment_generation = bounds.count(row.attachment_generation)
    local evidence_count = bounds.count(row.evidence_count)
    local request_digest_valid = request_digest ~= nil and #request_digest == 64 and request_digest:match("^[0-9a-f]+$") ~= nil
    local created_at, updated_at = bounds.timestamp(row.created_at), bounds.timestamp(row.updated_at)
    local exit_source: string? = nil
    if row.exit_source ~= nil then exit_source = bounds.id(row.exit_source) end
    local session_ref: string? = nil
    if row.session_ref ~= nil then session_ref = bounds.id(row.session_ref) end
    local runner: string? = nil
    if row.runner_pid ~= nil then runner = bounds.id(row.runner_pid) end
    local home_key: string? = nil
    if row.home_key ~= nil then home_key = bounds.id(row.home_key) end
    if not attempt_id or not action_id or not owner_id or not request_digest_valid or not execution or not cleanup or not capability or not required
        or not observation or not created_at or not updated_at or (row.exit_source ~= nil and not exit_source)
        or (row.session_ref ~= nil and not session_ref) or (row.runner_pid ~= nil and not runner) or (row.home_key ~= nil and not home_key) then
        return nil, "attempt identity, state or timestamp fields are corrupt"
    end
    if owner_incarnation == nil or owner_incarnation < 1 then return nil, "attempt owner incarnation is corrupt" end
    if attachment_generation == nil then return nil, "attempt attachment generation is corrupt" end
    if evidence_count == nil then return nil, "attempt evidence count is corrupt" end
    if (row.exit_code ~= nil and code == nil) or (row.exit_signal ~= nil and signal == nil) then return nil, "attempt exit status is corrupt" end
    local exit: types.Exit? = nil
    if code ~= nil or signal ~= nil then exit = {code = code, signal = signal} end
    local home: string? = nil
    if home_key then home = "home:" .. home_key end
    local failure: string? = nil
    if row.start_failure ~= nil then
        failure = bounds.text(row.start_failure, M.MAX_FAILURE_BYTES)
        if not failure then return nil, "attempt start failure is corrupt" end
    end
    local cancelled = execution == "exited" and not failure and row.spawn == "none" and row.stop_reason ~= nil
    return {
        attempt_id = attempt_id, action_id = action_id, owner_id = owner_id,
        owner_incarnation = owner_incarnation, request_digest = text(row.request_digest) or "",
        execution_state = execution, cleanup_state = cleanup, capability = capability, required_cleanup = required,
        exit_observation = observation, exit_source = exit_source, start_failure = failure, start_cancelled = cancelled or nil,
        attachment_generation = attachment_generation, exit = exit, session_ref = text(row.session_ref),
        home_ref = home, runner = runner, evidence_count = evidence_count,
        created_at = created_at, updated_at = updated_at,
    }, nil
end
local STATE = "SELECT a.*, log.body AS log_json FROM bee_attempts a LEFT JOIN bee_attempt_texts log ON log.attempt_id = a.attempt_id AND log.part = 'log' WHERE "
local FULL = "SELECT a.*, spec.body AS spec_json, host.body AS host_json FROM bee_attempts a LEFT JOIN bee_attempt_texts spec ON spec.attempt_id = a.attempt_id AND spec.part = 'spec' "
    .. "LEFT JOIN bee_attempt_texts host ON host.attempt_id = a.attempt_id AND host.part = 'host' WHERE "
local function read(db: sql.DB | sql.Transaction, statement: string, args: {unknown}): (Row?, string?)
    local rows, err = db:query(statement, args)
    if err or not rows then return nil, "read attempt: " .. tostring(err or "query returned no rows") end
    return rows[1], nil
end
-- The row with what it runs, for the runner and the service; never returned
-- to callers.
function M.row(db: sql.DB | sql.Transaction, attempt_id: string): (Row?, string?)
    return read(db, FULL .. "a.attempt_id = ?", {attempt_id})
end
-- load is an attempt and its row, from one read.
function M.load(db: sql.DB | sql.Transaction, attempt_id: string): (types.Attempt?, Row?, string?)
    local row, err = M.row(db, attempt_id)
    if not row then return nil, nil, err end
    local attempt, invalid = project(row)
    return attempt, row, invalid
end
function M.by_key(db: sql.DB | sql.Transaction, owner_id: string, key: string): (Row?, string?)
    return read(db, FULL .. "a.owner_id = ? AND a.request_key = ?", {owner_id, key})
end
local function state(db: sql.DB | sql.Transaction, attempt_id: string): (Row?, string?)
    return read(db, STATE .. "a.attempt_id = ?", {attempt_id})
end
function M.attempt(db: sql.DB | sql.Transaction, attempt_id: string): (types.Attempt?, string?)
    local row, err = state(db, attempt_id)
    if not row then return nil, err end
    return project(row)
end
-- Immutable composition-base identity is stored outside the provider-writable
-- retained HOME. A later attempt reuses this digest instead of adopting current
-- host configuration or whatever bytes happen to occupy the retained path.
function M.session_file_digest(db: sql.DB, owner_id: string, session_ref: string, path: string): (string?, string?)
    local rows, err = db:query([[SELECT digest FROM bee_placement_session_files
        WHERE owner_id = ? AND session_ref = ? AND path = ?]], {owner_id, session_ref, path})
    if err or not rows then return nil, "read retained configuration binding" end
    if #rows == 0 then return nil, nil end
    local digest = text((rows[1]).digest)
    if not digest or not digest:match("^[0-9a-f]+$") or #digest ~= 64 then
        return nil, "retained configuration binding is invalid"
    end
    return digest, nil
end
function M.bind_session_file(db: sql.DB, owner_id: string, session_ref: string, path: string, digest: string): string?
    local existing, read_error = M.session_file_digest(db, owner_id, session_ref, path)
    if read_error then return read_error end
    if existing then
        if existing ~= digest then return "retained configuration binding changed" end
        return nil
    end
    local result, insert_error = db:execute([[INSERT INTO bee_placement_session_files
        (owner_id, session_ref, path, digest, created_at) VALUES (?, ?, ?, ?, ?)]],
        {owner_id, session_ref, path, digest, M.now()})
    if not result or insert_error then
        local raced, race_error = M.session_file_digest(db, owner_id, session_ref, path)
        if race_error then return race_error end
        if raced == digest then return nil end
        return raced and "retained configuration binding changed" or "write retained configuration binding"
    end
    return nil
end
-- session_files lists the paths recorded as materialized into one session's home.
function M.session_files(db: sql.DB, owner_id: string, session_ref: string): ({string}?, string?)
    local rows, err = db:query("SELECT path FROM bee_placement_session_files WHERE owner_id = ? AND session_ref = ? ORDER BY path",
        {owner_id, session_ref})
    if err or not rows then return nil, "read retained configuration bindings" end
    local paths: {string} = {}
    for _, row in ipairs(rows) do
        local path = text(row.path)
        if not path then return nil, "retained configuration binding is invalid" end
        paths[#paths + 1] = path
    end
    return paths, nil
end
function M.forget_session_file(db: sql.DB, owner_id: string, session_ref: string, path: string): string?
    local _, err = db:execute("DELETE FROM bee_placement_session_files WHERE owner_id = ? AND session_ref = ? AND path = ?",
        {owner_id, session_ref, path})
    if err then return "forget retained configuration binding" end
    return nil
end
-- session_held reports whether an attempt of the owner still runs, or has
-- not yet started, in the session's home.
function M.session_held(db: sql.DB, owner_id: string, session_ref: string): (boolean?, string?)
    local rows, err = db:query([[SELECT COUNT(*) AS count FROM bee_attempts
        WHERE owner_id = ? AND session_ref = ? AND execution_state NOT IN ]] .. transitions.ENDED, {owner_id, session_ref})
    if err or not rows or #rows ~= 1 then return nil, "read session holders" end
    return (tonumber(rows[1].count) or 0) > 0, nil
end
-- spec reads what the attempt runs, frozen when it was recorded.
function M.spec(row: Row): (types.Spec?, string?)
    return spec_codec.decode(row.spec_json, row)
end
-- log is an attempt's log with one more line, of which the last are kept, and
-- that line's number.
local function log(row: Row, kind: string, detail: string, at: string): (string?, integer?)
    local count = integer(row.evidence_count)
    local lines = bounds.array((json.decode(tostring(row.log_json))))
    if not count or count < 0 or not lines then return nil, nil end
    lines[#lines + 1] = {sequence = count + 1, at = at, kind = kind, detail = utf8_text.cut(detail, M.MAX_DETAIL_BYTES)}
    if #lines > M.MAX_LOG then table.remove(lines, 1) end
    return json.encode(lines), count + 1
end
local function preparers(row: Row): ({Preparer}?, string?)
    local list = bounds.array((json.decode(tostring(row.prepared_json))))
    if not list then return nil, "attempt preparers are corrupt" end
    return list :: {Preparer}, nil
end
-- intend is the only insert: the attempt exists, with everything it runs and
-- the record its thread keeps of it, before anything external does. The session home is writable state with one
-- unfinished holder, released only by a completed cleanup, so the same
-- statement refuses a second holder.
function M.intend(tx: sql.Transaction, spec: types.Spec, digest: string, placed: Placed, prepared_record_id: string): Result
    local encoded, encode_error = spec_codec.encode(spec)
    if not encoded then return {ok = false, code = "INVALID", message = encode_error} end
    local token, token_error = uuid.v4()
    if not token then return {ok = false, code = "INTERNAL", message = "runner authority: " .. tostring(token_error)} end
    local at = M.now()
    local first = log({evidence_count = 0, log_json = "[]"}, "intent.recorded", "capability " .. placed.capability .. " (" .. placed.exit_observation .. "), required " .. spec.required_cleanup .. " (" .. spec.required_exit_observation .. ")", at)
    local inserted, insert_error = tx:execute([[INSERT INTO bee_attempts (attempt_id, owner_id, owner_incarnation, thread_id, action_id, prepared_record_id, request_key,
        request_digest, placement_kind, capability, required_cleanup, exit_observation, session_ref, control_token,
        created_at, updated_at)
        SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
        WHERE ? IS NULL OR NOT EXISTS (
            SELECT 1 FROM bee_attempts
            WHERE session_ref = ? AND owner_id = ?
              AND NOT (execution_state IN ]] .. transitions.ENDED .. [[ AND cleanup_state = 'complete')
        )]],
        {spec.attempt_id, spec.owner_id, spec.owner_incarnation, spec.thread_id, spec.action_id, prepared_record_id, spec.idempotency_key, digest, placed.kind,
            placed.capability, spec.required_cleanup, placed.exit_observation, spec.session_ref, token, at, at,
            spec.session_ref, spec.session_ref, spec.owner_id})
    if inserted and not insert_error and integer(inserted.rows_affected) == 1 then
        for part, body in pairs({spec = encoded, host = placed.host_json, log = first}) do
            local _, text_error = tx:execute("INSERT INTO bee_attempt_texts (attempt_id, part, body) VALUES (?, ?, ?)", {spec.attempt_id, part, body})
            if text_error then return {ok = false, code = "STORAGE", message = "record attempt " .. part .. ": " .. tostring(text_error)} end
        end
        return {ok = true, attempt = M.attempt(tx, spec.attempt_id)}
    end
    if state(tx, spec.attempt_id) then return {ok = false, code = "CONFLICT", message = "attempt " .. spec.attempt_id .. " is already recorded; a new run needs a new request identity"} end
    if insert_error then return {ok = false, code = "STORAGE", message = "record attempt: " .. tostring(insert_error)} end
    return {ok = false, code = "CONFLICT", message = "retained session is still held until predecessor cleanup is complete"}
end
-- holds is whether the caller has one of the roles that may make a change.
local function holds(row: Row, roles: {transitions.Role}?): boolean
    if not roles then return true end
    local id, pid = tostring(row.attempt_id), process.pid()
    local actor = security.actor()
    local owner = actor ~= nil and actor:id() == row.owner_id
    local held: {[transitions.Role]: boolean} = {owner = owner, carrier = owner and security.can(M.RUN, id), runner = row.runner_pid == pid,
        supervision = security.can(M.SUPERVISE, "placement"), person = security.can(M.CLEAR, id), grantor = security.can(M.REVOKE, id)}
    for _, role in ipairs(roles) do if held[role] then return true end end
    return false
end
-- change makes one named change in the caller's transaction: the state
-- machine decides whether this caller may make it and what it writes,
-- and the row is written only as it was read.
function M.change(tx: sql.Transaction | sql.DB, attempt_id: string, update: Update): Result
    local function refuse(code: string, message: string): Result return {ok = false, code = code, message = message} end
    local row, read_err = state(tx, attempt_id)
    if read_err then return refuse("STORAGE", read_err) end
    if not row then return refuse("NOT_FOUND", "attempt is not recorded") end
    local execution = placement_decode.execution(row.execution_state)
    local cleanup = placement_decode.cleanup(row.cleanup_state)
    local spawn = row.spawn
    if not execution or not cleanup or (spawn ~= "none" and spawn ~= "intended" and spawn ~= "seen") then return refuse("STORAGE", "attempt state is corrupt") end
    local fields: {[string]: unknown} = {}
    for name, value in pairs(update.facts or {}) do fields[name] = value end
    if update.preparers then
        local list, list_error = preparers(row)
        local change_error = list and update.preparers(list, (integer(row.evidence_count) or 0) + 1) or list_error
        if not list or change_error then return refuse("STORAGE", change_error or "attempt preparers are corrupt") end
        fields.prepared_json = json.encode(list)
    end
    local plan, plan_error = transitions.plan(update.change, execution, cleanup, spawn, fields)
    if not plan then return refuse("CONFLICT", plan_error or "the attempt does not allow this change") end
    if not holds(row, plan.by) then return refuse("CONFLICT", "this caller may not " .. update.change .. " the attempt; it belongs to another " .. table.concat(plan.by or {}, " or ")) end
    -- A forced stop stays forced, whoever asks again.
    if fields.stop_mode and row.stop_mode == "forced" then fields.stop_mode = "forced" end
    for name, value in pairs(plan.sets or {}) do fields[name] = value end
    for _, name in ipairs(plan.clears or {}) do fields[name] = sql.NULL end
    if plan.own then fields[plan.own] = process.pid() end
    if plan.reason and row.stop_reason == nil then fields.stop_reason = utf8_text.cut(update.evidence.kind .. ": " .. update.evidence.detail, M.MAX_DETAIL_BYTES) end
    local after, cleaned = plan.to or execution, plan.cleanup or cleanup
    -- The claim of a native attempt names the boot it starts in, before any
    -- child exists: a later boot then proves that whatever ran has ended.
    if after == "starting" and execution == "intended" and row.placement_kind ~= "docker" then fields.boot_id = M.host_boot() or sql.NULL end
    if after == "start_failed" and execution ~= after then fields.start_failure = utf8_text.cut(update.evidence.detail, M.MAX_FAILURE_BYTES) end
    local at = M.now()
    local lines, sequence = log(row, update.evidence.kind, update.evidence.detail, at)
    if not lines or not sequence then return refuse("STORAGE", "attempt log is corrupt") end
    fields.execution_state, fields.cleanup_state, fields.spawn, fields.evidence_count = after, cleaned, plan.spawn or spawn, sequence
    fields.updated_at = at
    local assignments: {string} = {}
    local values: {unknown} = {}
    for name, value in pairs(fields) do
        assignments[#assignments + 1] = name .. " = ?"
        values[#values + 1] = value
    end
    for _, value in ipairs({attempt_id, execution, cleanup, spawn, sequence - 1}) do values[#values + 1] = value end
    local written, update_err = tx:execute("UPDATE bee_attempts SET " .. table.concat(assignments, ", ")
        .. " WHERE attempt_id = ? AND execution_state = ? AND cleanup_state = ? AND spawn = ? AND evidence_count = ?", values)
    if update_err or not written then return refuse("STORAGE", "update attempt: " .. tostring(update_err)) end
    if integer(written.rows_affected) ~= 1 then return refuse("CONFLICT", "the attempt changed meanwhile") end
    local _, log_error = tx:execute("UPDATE bee_attempt_texts SET body = ? WHERE attempt_id = ? AND part = 'log'", {lines, attempt_id})
    if log_error then return refuse("STORAGE", "append log: " .. tostring(log_error)) end
    local attempt, attempt_error = M.attempt(tx, attempt_id)
    if not attempt then return refuse("STORAGE", attempt_error or "read changed attempt") end
    return {ok = true, attempt = attempt}
end
-- commit keeps what changes made in one transaction only when they succeeded.
local function commit(db: sql.DB, changes: (sql.Transaction) -> Result): Result
    local tx = db:begin()
    if not tx then return {ok = false, code = "STORAGE", message = "begin transition"} end
    local changed = changes(tx)
    if not changed.ok then tx:rollback(); return changed end
    local committed, commit_err = tx:commit()
    if commit_err or committed ~= true then tx:rollback(); return {ok = false, code = "STORAGE", message = "commit transition"} end
    return changed
end
-- transition commits one named change by itself.
function M.transition(db: sql.DB, attempt_id: string, update: Update): Result
    return commit(db, function(tx: sql.Transaction): Result return M.change(tx, attempt_id, update) end)
end
-- claim commits one claiming change and answers the claimed row, read in the
-- same transaction.
function M.claim(db: sql.DB, attempt_id: string, update: Update): (Result, Row?)
    local claimed: Row? = nil
    local result = commit(db, function(tx: sql.Transaction): Result
        local changed = M.change(tx, attempt_id, update)
        if not changed.ok then return changed end
        local row, row_error = M.row(tx, attempt_id)
        if not row then return {ok = false, code = "STORAGE", message = row_error or "read claimed attempt"} end
        claimed = row
        return changed
    end)
    return result, claimed
end
-- lose_unended records that the end of a child is unproven. An attempt whose
-- end another recorded meanwhile is answered as it stands.
function M.lose_unended(db: sql.DB, attempt_id: string, evidence: {kind: string, detail: string}): Result
    return commit(db, function(tx: sql.Transaction): Result
        local row, row_error = state(tx, attempt_id)
        if not row then return {ok = false, code = "STORAGE", message = row_error or "attempt is not recorded"} end
        local execution = placement_decode.execution(row.execution_state)
        if execution and types.ended(execution) then
            local attempt, invalid = project(row)
            if not attempt then return {ok = false, code = "STORAGE", message = invalid} end
            return {ok = true, attempt = attempt}
        end
        return M.change(tx, attempt_id, {change = "lose", evidence = evidence})
    end)
end
local function failed_start(tx: sql.Transaction, attempt_id: string, row: Row, reason: string): Result
    local execution = placement_decode.execution(row.execution_state)
    if row.placement_kind ~= "docker" and row.spawn ~= "none" then
        return M.change(tx, attempt_id, {change = "lose", evidence = {kind = "child.unproven", detail = reason .. "; a child may exist"}})
    end
    if execution == "stopping" then return M.change(tx, attempt_id, {change = "not_started", evidence = {kind = "child.not_started", detail = reason}}) end
    if row.placement_kind ~= "docker" then
        local absent = M.change(tx, attempt_id, {change = "note", evidence = {kind = "child.not_started", detail = reason}})
        if not absent.ok then return absent end
    end
    return M.change(tx, attempt_id, {change = "fail_start", evidence = {kind = "child.start_failed", detail = reason}})
end
-- record_start records a failed start and, with released, releases its runner
-- in the same transaction. An attempt that already ended is answered as it
-- stands.
local function record_start(db: sql.DB, attempt_id: string, reason: string, released: {kind: string, detail: string}?): Result
    local wrote = false
    local settled = commit(db, function(tx: sql.Transaction): Result
        local row, row_error = state(tx, attempt_id)
        if not row then return {ok = false, code = "STORAGE", message = row_error or "attempt is not recorded"} end
        local execution = placement_decode.execution(row.execution_state)
        if execution and types.ended(execution) then
            local attempt, invalid = project(row)
            if not attempt then return {ok = false, code = "STORAGE", message = invalid} end
            return {ok = true, attempt = attempt}
        end
        local changed = failed_start(tx, attempt_id, row, reason)
        if changed.ok and released and changed.attempt and changed.attempt.runner then
            changed = M.change(tx, attempt_id, {change = "release", evidence = released})
        end
        wrote = changed.ok
        return changed
    end)
    settled.wrote = settled.ok and wrote
    return settled
end
-- fail_start ends a start that made no child. One that asked for a child
-- without a definite refusal may have one, so only a later proof ends it. The
-- inventory of a container runtime is such a proof.
function M.fail_start(db: sql.DB, attempt_id: string, reason: string): Result
    return record_start(db, attempt_id, reason, nil)
end
-- end_start records the failed start of a runner that ended and releases it,
-- so no caller sees the one without the other.
function M.end_start(db: sql.DB, attempt_id: string, reason: string, released: {kind: string, detail: string}): Result
    return record_start(db, attempt_id, reason, released)
end
-- The preparers one attempt planned, in order.
function M.preparers(db: sql.DB, attempt_id: string): ({Preparer}?, string?)
    local row, err = state(db, attempt_id)
    if not row then return nil, err or "attempt is not recorded" end
    return preparers(row)
end
function M.evidence(db: sql.DB, attempt_id: string, after: integer, limit: integer): (types.EvidencePage?, string?)
    local page = math.floor(limit)
    if page < 1 or page > M.MAX_EVIDENCE_PAGE then page = M.MAX_EVIDENCE_PAGE end
    local row, err = state(db, attempt_id)
    local lines = row and bounds.array((json.decode(tostring(row.log_json))))
    if not lines then return nil, err or "attempt log is corrupt" end
    local list: {types.Evidence} = {}
    for _, item in ipairs(lines) do
        local line = bounds.object(item)
        local sequence, at = line and integer(line.sequence), line and text(line.at)
        local kind, detail = line and text(line.kind), line and text(line.detail)
        if not sequence or not at or not kind or not detail then return nil, "attempt log is corrupt" end
        if sequence > after then
            if #list == page then return {attempt_id = attempt_id, evidence = list, next_after = list[page].sequence}, nil end
            list[#list + 1] = {sequence = sequence, at = at, kind = kind, detail = detail}
        end
    end
    return {attempt_id = attempt_id, evidence = list, next_after = nil}, nil
end
return M

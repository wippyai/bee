-- MIT. What a carrier commits: its runner's output framed and normalized,
-- the writes it sends back, and the records of both, through one commit.
local bounds = require("bounds")
local canonical = require("canonical")
local checkpoint = require("checkpoint")
local records = require("records")
local stream_json = require("stream_json")
local driver_types = require("driver_types")
local placement_protocol = require("placement_protocol")
local placement_decode = require("placement_decode")
local record_types = require("record_types")
local observation_decode = require("observation_decode")
local carrier_types = require("carrier_types")
local placement_types = require("placement_types")
local permission_exchange = require("permission_exchange")
local part_planning = require("part_planning")
local resolution = require("resolution")
local catalog = require("catalog")
local M = {}
type Object = {[string]: unknown}
type IO = carrier_types.IO
type Spec = placement_types.Spec
type Session = carrier_types.Session
local must = part_planning.must
local digest_of = canonical.digest
M.THREADS = "bee.threads.binding"
M.PROVENANCE_REVISION = "bee.carrier.provenance@1"
M.MAX_RECORDS_PER_COMMIT = 64
-- A frame may be as large as the chunks the runner holds unacknowledged; a
-- checkpoint carries only a partial frame up to checkpoint.MAX_CARRY_BYTES.
M.MAX_FRAME_BYTES = placement_protocol.MAX_OUTSTANDING_CHUNKS * placement_protocol.MAX_CHUNK_BYTES
M.APPROVALS = "bee.approvals.binding"
local function step(io: IO, name: string): ()
    if io.after then io.after(name) end
end
-- save sends one commit. Without an answer nobody knows whether it stands, so
-- the session keeps the request to send again exactly as it was.
local function save(io: IO, session: Session, request: Object): (boolean, string?, string?)
    local value, err, code = must(io, M.THREADS .. ":commit", request)
    session.unanswered = err and not code and request or nil
    if err then return false, err, code end
    local committed = bounds.object(value)
    if not committed or committed.attempt_id ~= session.spec.attempt_id or committed.carrier_epoch ~= session.epoch or committed.checkpoint_revision ~= session.revision + 1 then
        return false, "carrier commit returned an invalid revision", nil
    end
    session.revision = session.revision + 1
    return true, nil, nil
end
-- commit: records and the current checkpoint in one thread transaction. The
-- third value is the owner's code of a refusal, absent without an answer.
function M.commit(io: IO, session: Session, list: {Object}): (boolean, string?, string?)
    local unanswered = session.unanswered
    if unanswered then
        local settled, err, code = save(io, session, unanswered)
        if not settled then return false, err, code end
    end
    return save(io, session, {thread_id = session.spec.thread_id, idempotency_key = io.key(), attempt_id = session.spec.attempt_id,
        carrier_epoch = session.epoch, expected_revision = session.revision, checkpoint = session.checkpoint, records = list})
end
-- placed asks the placement the attempt was recorded with about it, and
-- answers with the attempt.
function M.placed(io: IO, spec: Spec, method: string, fields: Object?): (placement_types.Attempt?, string?)
    local target = spec.placement_binding.methods[method]
    if not target then return nil, "selected placement binds no " .. method end
    local request: Object = {attempt_id = spec.attempt_id}
    for name, value in pairs(fields or {}) do request[name] = value end
    local value, err = must(io, target, request)
    if err then return nil, err end
    if method == "status" then
        local status, status_error = placement_decode.status(value)
        return status and status.attempt, status_error
    end
    return placement_decode.attempt(value)
end
-- The durable states travel in the checkpoint so a replacement keeps what
-- was observed; unobserved and incomplete are conclusions, never stored
-- over an observation.
local function stream_ended(session: Session, message: placement_protocol.Output)
    session.eof[message.stream] = true
    if message.truncated then session.output, session.checkpoint.output = "truncated", "truncated"
    elseif session.eof.stdout and session.eof.stderr and session.output == "open" then session.output, session.checkpoint.output = "complete", "complete" end
end
-- A provider may echo an entire tool input or result in one JSONL status
-- frame. Keep a bounded prefix, record one omission, then drain through the
-- newline. A checkpoint records the drain state for carrier replacement.
type FrameProblem = {index: integer, message: string, sample: string}
type FrameEnvelope = {index: integer, value: Object}
local OVERSIZED = "oversized frame omitted after the bounded runner window"
local function feed_stdout(session: Session, chunk: string, exhausted: boolean): ({FrameEnvelope}, {FrameProblem}, string?)
    local data = chunk
    if session.dropping_stdout then
        local newline = data:find("\n", 1, true)
        if not newline then return {}, {}, nil end
        data = data:sub(newline + 1)
        session.dropping_stdout = false
    end
    local decoder = session.decoder
    local newline = data:find("\n", 1, true)
    local first_length = #decoder.framer.carry + (newline or (#data + 1)) - 1
    if first_length <= M.MAX_FRAME_BYTES and not (exhausted and not newline and first_length > checkpoint.MAX_CARRY_BYTES) then
        local envelopes, problems, feed_error = stream_json.feed(decoder, data)
        return envelopes, problems, feed_error
    end
    decoder.framer.carry = ""
    decoder.index = decoder.index + 1
    local problem: FrameProblem = {index = decoder.index, message = OVERSIZED, sample = ""}
    if not newline then
        session.dropping_stdout = true
        return {}, {problem}, nil
    end
    local envelopes, rest, feed_error = stream_json.feed(decoder, data:sub(newline + 1))
    table.insert(rest, 1, problem)
    return envelopes, rest, feed_error
end
type Normalized = {state: Object, observations: {record_types.Observation}, terminal: driver_types.Terminal?, writes: {string}}
-- A driver's answer is the one value here that Bee did not write.
local function decode_normalized(value: unknown): (Normalized?, string?)
    local object = bounds.object(value)
    if not object then return nil, "reply must be an object" end
    local unknown_field = bounds.fields(object, {"ok", "error", "state", "observations", "terminal", "writes"})
    if unknown_field then return nil, "reply: " .. unknown_field end
    if object.ok == false then
        if object.state ~= nil or object.observations ~= nil or object.terminal ~= nil or object.writes ~= nil then return nil, "failed reply carries successful result fields" end
        local message = bounds.text(object.error, 4096)
        return nil, message and message ~= "" and message or "failure has no bounded error"
    end
    if object.ok ~= true or object.error ~= nil then return nil, "reply status is invalid" end
    if object.state == nil then return nil, "successful reply has no normalizer state" end
    local state, state_error = checkpoint.normalizer_state(object.state)
    if not state then return nil, "normalizer state: " .. tostring(state_error) end
    local raw_observations, array_error = bounds.array(object.observations, bounds.MAX_ARRAY_ITEMS)
    if not raw_observations then return nil, "normalizer observations must be a bounded dense list: " .. tostring(array_error) end
    local observations: {record_types.Observation} = {}
    for index, raw in ipairs(raw_observations) do
        local item, observation_error = observation_decode.decode(raw)
        if not item then return nil, "normalizer observations[" .. tostring(index) .. "]: " .. tostring(observation_error) end
        observations[index] = item
    end
    local terminal: driver_types.Terminal? = nil
    if object.terminal ~= nil then
        terminal, state_error = checkpoint.decode_terminal(object.terminal)
        if not terminal then return nil, "normalizer terminal: " .. tostring(state_error) end
    end
    local raw_writes, writes_error = bounds.array(object.writes or {}, checkpoint.MAX_PENDING_WRITES)
    if not raw_writes then return nil, "normalizer writes: " .. tostring(writes_error) end
    local writes: {string} = {}
    for _, raw_write in ipairs(raw_writes) do
        local line = bounds.text(raw_write, checkpoint.MAX_PENDING_WRITE_BYTES)
        if not line or line == "" then return nil, "normalizer write is not bounded text" end
        writes[#writes + 1] = line
    end
    if terminal and #writes > 0 then return nil, "terminal normalizer result carries writes" end
    return {state = state, observations = observations, terminal = terminal, writes = writes}, nil
end
local function normalize(io: IO, session: Session, index: integer, envelope: Object?): (Normalized?, string?)
    local spec = session.spec
    local input: Object = {descriptor_ref = spec.descriptor_ref, state = session.normalizer, index = index, envelope = envelope, eof = envelope == nil, resumed = false}
    if spec.exchange and spec.exchange.transport == "stdio" then
        input.context = {permission_exchange = true, brief = spec.brief, resume_ref = spec.conversation, options = spec.prepare_options}
    end
    local reply, err = io.call(spec.normalize_target, input)
    local result, decode_error = nil, err
    if not err then result, decode_error = decode_normalized(reply) end
    if not result then return nil, "driver normalize: " .. tostring(decode_error) end
    session.normalizer = result.state
    return result, nil
end
local function from_runner(session: Session, sender: string, generation: integer): boolean
    return session.runner ~= nil and sender == session.runner and generation == session.epoch
end
-- The runner may forget every chunk through this sequence: all of it is
-- committed, and no partial frame beyond the checkpoint's carry needs it.
local function acknowledged_through(session: Session, sequence: integer): integer
    local held = session.held_from
    if held and held - 1 < sequence then return held - 1 end
    return sequence
end
-- control_record is one phase of one write; what a write asked for is
-- recorded once, whichever carrier commits it.
local function control_record(session: Session, write_id: string, phase: string, extra: Object): Object
    local payload: Object = {write_id = write_id, attempt_id = session.spec.attempt_id, turn_id = session.turn_id, attachment_generation = session.epoch, phase = phase}
    for key, value in pairs(extra) do payload[key] = value end
    return records.control("bee.carrier.write", "write:" .. write_id .. ":" .. phase, payload)
end
local function dispatch(io: IO, session: Session, runner: string, pending: checkpoint.PendingWrite)
    io.send(runner, placement_protocol.TOPIC_INPUT, {write_id = pending.write_id, generation = session.epoch, data = pending.data})
    pending.dispatched = true
end
-- Permission exchange. Every key is derived once from owner, attempt and
-- the request's event key and kept in the checkpoint; the thread carries
-- one control record per phase under a deterministic key.
local function revalidate_permission(io: IO, session: Session): string?
    local exchange = session.spec.exchange
    if not exchange then return "permission exchange no longer enabled" end
    if session.terminal or session.settled or not session.runner then return "attempt no longer waiting" end
    -- The carrier answers under the exchange it was admitted with. The host
    -- must still admit the same choice: a removed driver, policy or
    -- permission transport refuses, while changed measurements of them apply
    -- when the carrier next starts.
    local pinned, pin_error = catalog.pin()
    if not pinned then return pin_error or "pin the registry" end
    local fresh, fault = resolution.choose(pinned, session.spec.selection)
    if not fresh then return "This session's launch plan is no longer admitted: " .. tostring(fault and fault.message) .. "; restart this session." end
    if not fresh.exchange then return "permission exchange no longer enabled" end
    local _, exchange_refusal, measure_error = part_planning.measure_executable(io, fresh, session.spec.launch.executable)
    if exchange_refusal or measure_error then return exchange_refusal or measure_error end
    local changed = permission_exchange.changed(M.permission_context(io, session))
    if changed then return changed end
    local attempt, reconcile_error = M.placed(io, session.spec, "reconcile")
    if not attempt then return "placement reconcile: " .. tostring(reconcile_error) end
    if attempt.execution_state ~= "running" then return "placement is " .. tostring(attempt.execution_state) .. " under its grants and projections" end
    return nil
end
local function permission_context(io: IO, session: Session): permission_exchange.Context
    return {state = {binding_id = session.checkpoint.gateway_binding, request = {owner_id = session.spec.owner_id, attempt_id = session.spec.attempt_id, action_id = session.spec.action_id,
                thread_id = session.spec.thread_id, workspace_id = session.spec.workspace_id, session_ref = session.spec.session_ref,
                preferences = session.spec.selection.preferences}, plan_digest = session.spec.plan_digest, exchange = session.spec.exchange,
            permissions = session.checkpoint.permissions, epoch = session.epoch, turn_id = session.turn_open and session.turn_id or nil},
        now_ms = io.now_ms, approvals = M.APPROVALS,
        commit = function(list: {Object}): (boolean, string?) return M.commit(io, session, list) end,
        call = io.call, digest_of = digest_of,
        step = function(name: string) step(io, name) end,
        write = function(write_id: string, line: string): (boolean, string?)
            if session.spec.exchange and session.spec.exchange.transport == "hook_http" then
                return M.commit(io, session, {records.hook_write(write_id)})
            end
            return M.write(io, session, write_id, line)
        end,
        revalidate = function(): string? return revalidate_permission(io, session) end,
        recovered = session.recovered,
        waiting = function(): boolean return not session.terminal and not session.eof.stdout and session.runner ~= nil end,
        settled = function(): boolean return session.settled ~= nil or session.terminal ~= nil end}
end
-- on_output commits one chunk of the runner's output: framed, normalized,
-- in bounded batches, and acknowledged after. A chunk the carrier cannot
-- checkpoint is never acknowledged; an error ends this carrier, and the next
-- one starts from the stored checkpoint.
function M.on_output(io: IO, session: Session, sender: string, message: placement_protocol.Output, max_records_per_commit: integer): (boolean, string?)
    if not from_runner(session, sender, message.generation) then return true, nil end
    local spec, point, decoder, stream = session.spec, session.checkpoint, session.decoder, message.stream
    local function acknowledge()
        io.send(sender, placement_protocol.TOPIC_ACK, {generation = session.epoch, consumed_through = acknowledged_through(session, message.sequence)})
    end
    if message.sequence <= session.last_sequence[stream] then
        if message.eof and not session.eof[stream] then
            stream_ended(session, message)
            local committed, commit_error = M.commit(io, session, {})
            if not committed then return false, commit_error end
            step(io, stream .. "_ended")
        end
        acknowledge()
        return true, nil
    end
    local list: {Object} = {}
    local writes: {checkpoint.PendingWrite} = {}
    local intents: {Object} = {}
    local was_held = session.held_from ~= nil
    local before = {carry = decoder.framer.carry, index = decoder.index, state = session.normalizer, dropping = session.dropping_stdout}
    local function add(source: string, envelope: integer, event: integer, body: unknown, first: integer?, last: integer?)
        list[#list + 1] = {source = "stream", body = body, provenance = {schema_revision = M.PROVENANCE_REVISION, stream_id = source,
            source_first_sequence = first or message.sequence, source_last_sequence = last or message.sequence, envelope_index = envelope, event_index = event}}
    end
    local function notice(level: string, code: string, text: string): Object
        return {type = "notice", event_key = "ignored", data = {type = "notice", level = level, code = code, content = {text = text}}}
    end
    -- take normalizes one envelope, or the end of the stream without one.
    local function take(index: integer, envelope: Object?): string?
        local result, err = normalize(io, session, index, envelope)
        if not result then return err end
        for event, item in ipairs(result.observations) do add("stdout", index, event - 1, item) end
        if result.terminal and not session.terminal then
            session.terminal, session.stream_ended = result.terminal, envelope == nil
        end
        for number, line in ipairs(envelope and result.writes or {}) do
            if not spec.exchange or spec.exchange.transport ~= "stdio" or spec.launch.stdin_eof == true then return "normalizer writes require an admitted duplex channel" end
            local write_id = "protocol:" .. tostring(index) .. ":" .. tostring(number)
            local digest = assert(digest_of(line))
            local existing: checkpoint.PendingWrite? = nil
            for _, item in ipairs(point.pending_writes) do if item.write_id == write_id then existing = item end end
            if existing and (existing.input_digest ~= digest or existing.data ~= line) then return "protocol write identity changed on replay" end
            if not existing then
                if #point.pending_writes + #writes >= checkpoint.MAX_PENDING_WRITES then return "too many protocol writes await acknowledgment" end
                writes[#writes + 1] = {write_id = write_id, input_digest = digest, data = line, dispatched = false}
            end
            intents[#intents + 1] = records.control("bee.carrier.write", "write:" .. write_id .. ":intended", {write_id = write_id, input_digest = digest, phase = "intended"})
        end
        return nil
    end
    -- The runner stops sending once its unacknowledged window is full. Count
    -- from the last durable acknowledgment, not from the chunk where the
    -- partial frame first exceeded the checkpoint carry: the runner cannot
    -- send another chunk until all unacknowledged ones move.
    local consumed = acknowledged_through(session, math.max(point.consumed.stdout, point.consumed.stderr))
    local exhausted = message.sequence - consumed >= placement_protocol.MAX_OUTSTANDING_CHUNKS
    if stream ~= "stdout" and exhausted and #decoder.framer.carry > checkpoint.MAX_CARRY_BYTES then
        local _, problems = feed_stdout(session, "", true)
        for _, problem in ipairs(problems) do
            add("stdout", problem.index, 0, notice("warning", "oversized_frame", problem.message), point.consumed.stdout + 1, session.last_sequence.stdout)
        end
    end
    if message.eof then
        stream_ended(session, message)
        if message.truncated then
            list[#list + 1] = records.control("bee.carrier.output", "output:" .. spec.attempt_id .. ":" .. stream .. ":truncated",
                {attempt_id = spec.attempt_id, stream = stream, state = "truncated", attachment_generation = session.epoch})
        end
        local err = stream == "stdout" and take(decoder.index + 1, nil) or nil
        if err then return false, err end
    elseif stream == "stdout" then
        local envelopes, problems, framing_error = feed_stdout(session, message.data or "", exhausted)
        if framing_error then
            session.terminal = {outcome = "uncertain", answer = nil, resume_ref = nil, usage = nil, error = {code = "framing", message = framing_error, retryable = false}}
            add("stdout", decoder.index + 1, 0, notice("error", "framing", framing_error))
        else
            for _, problem in ipairs(problems) do
                add("stdout", problem.index, 0, notice("warning", problem.message == OVERSIZED and "oversized_frame" or "undecodable_frame", problem.message))
            end
            for _, envelope in ipairs(envelopes) do
                local err = take(envelope.index, envelope.value)
                if err then return false, err end
            end
        end
    else
        add("stderr", message.sequence, 0, notice("info", "stderr", message.data or ""))
    end
    if session.turn_open then
        for _, record in ipairs(list) do record.turn_id = session.turn_id end
    end
    -- Only a boundary whose partial frame fits the checkpoint moves the
    -- stdout position; records committed beyond it replay idempotently from
    -- the chunks the runner still holds.
    if #decoder.framer.carry <= checkpoint.MAX_CARRY_BYTES then session.held_from = nil
    elseif stream == "stdout" then session.held_from = session.held_from or message.sequence end
    local at_boundary = session.held_from == nil
    if #writes > 0 and not at_boundary then return false, "protocol input requires a complete checkpoint boundary" end
    local context = permission_context(io, session)
    local detected, detect_error = permission_exchange.detect(context, list)
    if detect_error then return false, detect_error end
    permission_exchange.acknowledge(context, list)
    local total, offset, final = #list, 0, false
    while not final do
        local batch: {Object} = {}
        for index = offset + 1, math.min(offset + max_records_per_commit - #intents, total) do batch[#batch + 1] = list[index] end
        local taken = #batch
        final = offset + taken >= total
        if final then
            for _, record in ipairs(intents) do batch[#batch + 1] = record end
            for _, pending in ipairs(writes) do point.pending_writes[#point.pending_writes + 1] = pending end
        end
        if final and at_boundary then
            point.consumed[stream] = message.sequence
            point.carry, point.envelope_index, point.normalizer_state = decoder.framer.carry, decoder.index, session.normalizer
            point.dropping_stdout, point.event_cursor = session.dropping_stdout, nil
            point.terminal, point.stream_ended = session.terminal, session.stream_ended
        elseif final and stream == "stderr" then
            point.consumed.stderr = message.sequence
        elseif not final and not was_held and at_boundary then
            point.carry, point.envelope_index, point.normalizer_state, point.dropping_stdout = before.carry, before.index, before.state, before.dropping
            point.event_cursor = {envelope_index = before.index + 1, events_committed = offset + taken}
        end
        local committed, commit_error = M.commit(io, session, batch)
        if not committed then return false, commit_error end
        offset = offset + taken
        if not final then step(io, "partial_commit") end
    end
    if #writes > 0 then step(io, "protocol_prepared") end
    for _, pending in ipairs(writes) do dispatch(io, session, sender, pending) end
    session.last_sequence[stream] = message.sequence
    step(io, "committed")
    if message.eof then step(io, stream .. "_ended") end
    if detected > 0 then step(io, "permission_intended") end
    acknowledge()
    step(io, "acknowledged")
    return true, nil
end
local function forget_write(session: Session, write_id: string)
    local kept: {checkpoint.PendingWrite} = {}
    for _, pending in ipairs(session.checkpoint.pending_writes) do
        if pending.write_id ~= write_id then kept[#kept + 1] = pending end
    end
    session.checkpoint.pending_writes = kept
end
-- write: intent is committed with the write held in the checkpoint before
-- any dispatch; acceptance or uncertainty is committed after. A write is
-- refused once the runner is not bound or the intent cannot be committed,
-- so a fenced carrier never dispatches.
function M.write(io: IO, session: Session, write_id: string, data: string): (boolean, string?)
    local runner, point = session.runner, session.checkpoint
    if not runner then return false, "no runner is bound" end
    local digest, digest_error = digest_of(data)
    if not digest then return false, digest_error end
    -- A write after stdin closed is refused on record rather than
    -- dispatched or dropped silently.
    local closed = session.spec.launch.stdin_eof == true and "stdin closed after the initial input" or point.input_closed and "stdin closed after settlement" or nil
    if closed then return M.commit(io, session, {control_record(session, write_id, "refused", {input_digest = digest, reason = closed})}) end
    if #data > checkpoint.MAX_PENDING_WRITE_BYTES then return false, "write exceeds " .. tostring(checkpoint.MAX_PENDING_WRITE_BYTES) .. " bytes" end
    if #point.pending_writes >= checkpoint.MAX_PENDING_WRITES then return false, "too many writes await acknowledgment" end
    local pending: checkpoint.PendingWrite = {write_id = write_id, input_digest = digest, data = data, dispatched = false}
    point.pending_writes[#point.pending_writes + 1] = pending
    local intended, intended_error = M.commit(io, session, {control_record(session, write_id, "intended", {input_digest = digest})})
    if not intended then
        forget_write(session, write_id)
        return false, intended_error
    end
    step(io, "write_intended")
    dispatch(io, session, runner, pending)
    step(io, "write_dispatched")
    return true, nil
end
M.must = must
M.ask = part_planning.ask
M.step = step
M.from_runner = from_runner
M.permission_context = permission_context
M.control_record = control_record
M.forget_write = forget_write
M.dispatch = dispatch
return M

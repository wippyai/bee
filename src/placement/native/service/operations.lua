-- MIT. The operations of the placement contract on a recorded attempt. Each
-- authenticates the owner, reads the attempt and changes it only through a
-- transition with evidence; the run does the external work.
local process = require("process")
local seam = require("seam")
local reasons = require("reasons")
local channel = require("channel")
local sql = require("sql")
local attempt_feed = require("attempt_feed")
local uuid = require("uuid")
local bounds = require("bounds")
local transitions = require("transitions")
local store = require("store")
local executable = require("executable")
local homes = require("homes")
local accounts = require("accounts")
local resources = require("resources")
local protocol = require("protocol")
local part_preparation = require("part_preparation")
type Reply = part_preparation.Reply
local fail = part_preparation.fail
local succeed = part_preparation.succeed
local actor = part_preparation.actor
local transition = part_preparation.transition
local service = require("service")
local load = service.load
local named = service.named
local recorded_row = service.recorded_row
local M = {}
-- spec is what the attempt runs, for the process that carries it.
function M.spec(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied, row = load(id, store.RUN)
    if not attempt or not row then return assert(denied) end
    local spec, spec_error = store.spec(row)
    if not spec then return fail("STORAGE", spec_error or "attempt spec unreadable") end
    return succeed(spec)
end
-- outcome is how an attempt stands, with the conversation its agent reported,
-- for its owner to follow it with another.
function M.outcome(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied, row = load(id)
    if not attempt or not row then return assert(denied) end
    return succeed({attempt = attempt, conversation = row.conversation, conversation_conflict = row.conversation_conflict == 1})
end
function M.activity(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied = load(id)
    if not attempt then return assert(denied) end
    return fail("UNSUPPORTED_CAPABILITY", "runtime exposes no native descendant activity measurement")
end
-- forget_session removes the files a removed session's home holds under a
-- retained digest, which are the admitted login initializers, and their
-- records. Everything else stays: the login and its marker, the agent's own
-- files, and the configuration placement publishes without a digest, among
-- them the composed trust file.
function M.forget_session(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"session", "thread_id", "owner_id", "history"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local owner_id, session_ref = bounds.id(object.owner_id), bounds.id(object.session)
    if not owner_id or not session_ref then return fail("INVALID", "owner_id and session must be identifiers") end
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    if caller ~= owner_id then return fail("FORBIDDEN", "the session belongs to another owner") end
    local session_key, key_error = homes.session_key(owner_id, session_ref)
    if not session_key then return fail("INTERNAL", key_error or "derive session home") end
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local held, held_error = store.session_held(db, owner_id, session_ref)
    if held == nil then db:release(); return fail("STORAGE", held_error or "read session holders") end
    if held then db:release(); return fail("CONFLICT", "an unfinished attempt still holds the session home") end
    local paths, paths_error = store.session_files(db, owner_id, session_ref)
    if not paths then db:release(); return fail("STORAGE", paths_error or "read session files") end
    for _, path in ipairs(paths) do
        local remove_error = homes.remove_session_file(session_key, path)
        if remove_error then db:release(); return fail("STORAGE", remove_error) end
        local forget_error = store.forget_session_file(db, owner_id, session_ref, path)
        if forget_error then db:release(); return fail("STORAGE", forget_error) end
    end
    local session_home_os = homes.os_path("/" .. homes.SESSIONS .. "/" .. session_key .. "/home")
    local executor = resources.executor()
    if session_home_os and executor then
        accounts.detach(session_home_os, executor)
    end
    db:release()
    return succeed({session = session_ref, files = #paths})
end
-- measure_executable: a read-only measurement of one host path, for the
-- plan and the acceptance record; the runner repeats it before exec.
function M.measure_executable(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "measure_executable request must be an object") end
    local unknown_field = bounds.fields(object, {"path"})
    if unknown_field then return fail("INVALID", unknown_field) end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    local measured, err = executable.measure(object.path)
    if not measured then return fail("UNAVAILABLE", err or "measurement failed") end
    return succeed(measured)
end
-- close_stdin: the owner ends a settled session whose harness reads stdin
-- until end of file; the runner closes it and answers, and its evidence
-- records closure apart from input acceptance and exit. Signalling and
-- cleanup stay with stop and cleanup.
function M.close_stdin(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "close_stdin request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local attempt, denied, row = load(object.attempt_id, store.RUN)
    if not attempt or not row then return assert(denied) end
    if attempt.execution_state == "exited" then
        return succeed({attempt = attempt, closed = false, reason = "the child has exited"})
    end
    if not transitions.live(attempt.execution_state) then return fail("CONFLICT", "the attempt is not live") end
    local answer: protocol.StdinReply? = nil
    local failure = service.ask_runner(row, attempt, "close_stdin", protocol.TOPIC_STDIN, function(sender: string, reply: unknown, expected: protocol.StatusProbe): boolean
        answer = protocol.stdin_reply_accepted(sender, reply, expected)
        return answer ~= nil
    end)
    if not answer then return fail("CONFLICT", "stdin is not known to be closed: " .. tostring(failure)) end
    local current, current_error = load(attempt.attempt_id)
    if not current then return assert(current_error) end
    return succeed({attempt = current, closed = answer.closed, reason = answer.reason})
end
function M.evidence(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "evidence request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id", "after", "limit"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local attempt, denied = load(object.attempt_id)
    if not attempt then return assert(denied) end
    local after = bounds.integer(object.after == nil and 0 or object.after)
    if not after or after < 0 then return fail("INVALID", "after must be a nonnegative integer") end
    local limit = bounds.integer(object.limit == nil and store.MAX_EVIDENCE_PAGE or object.limit)
    if not limit then return fail("INVALID", "limit must be an integer") end
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local page, page_error = store.evidence(db, attempt.attempt_id, after, limit)
    db:release()
    if not page then return fail("STORAGE", page_error or "read evidence") end
    return succeed(page)
end
-- attach: bind the recipient under a generation the owner supplies (its
-- carrier epoch); a generation at or below the current one is a stale
-- carrier and is refused. The runner resends what the previous recipient
-- never acknowledged.
function M.attach(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "attach request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id", "recipient", "generation"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local recipient = bounds.text(object.recipient, 256)
    if not recipient or recipient == "" then return fail("INVALID", "recipient must be a process address") end
    local generation = bounds.integer(object.generation)
    if not generation or generation < 1 then return fail("INVALID", "generation must be a positive integer") end
    local attempt, denied, row = load(object.attempt_id, store.RUN)
    if not attempt or not row then return assert(denied) end
    -- A runner outlives an exited child while it holds unacknowledged
    -- output or an unanswered write, so an exited attempt is attachable
    -- exactly as long as its runner still answers the fence.
    local exited = attempt.execution_state == "exited"
    if not transitions.live(attempt.execution_state) and attempt.execution_state ~= "intended" and not exited then return fail("CONFLICT", "the attempt is not live") end
    if generation <= attempt.attachment_generation then return fail("CONFLICT", "generation " .. tostring(generation) .. " is not newer than " .. tostring(attempt.attachment_generation)) end
    local runner = row.runner_pid
    local previous_recipient: unknown = sql.NULL
    if type(row.recipient) == "string" then previous_recipient = row.recipient end
    if exited and (type(runner) ~= "string" or runner == "") then return fail("CONFLICT", "the attempt has exited and its runner is gone") end
    if type(runner) == "string" and runner ~= "" then
        -- Startup is supervised and unbounded. The fence protocol begins
        -- only once the runner can receive controls after materialization.
        local feed = attempt_feed.open()
        local events = assert(process.events())
        local monitored, monitor_error = process.monitor(runner)
        if not monitored then feed.close(); return fail("CONFLICT", "attachment cannot monitor runner: " .. tostring(monitor_error)) end
        local current, current_error = load(attempt.attempt_id)
        local awaiting_start = current ~= nil and current.execution_state == "starting"
        local failure: string? = nil
        if awaiting_start then seam.call("bee.placement.native.service.service.attach_startup", {attempt_id = attempt.attempt_id}) end
        while awaiting_start do
            local selected = channel.select({feed.updates:case_receive(), events:case_receive()})
            if not selected.ok then failure = "attachment startup observation closed"; break
            elseif selected.channel == feed.updates then
                -- The attempt is read again below.
            elseif selected.value.kind == process.event.EXIT and tostring(selected.value.from) == runner then
                failure = "runner exited before attachment startup completed"
                break
            elseif selected.value.kind == process.event.CANCEL then
                failure = "attachment startup observer cancelled"
                break
            end
            current, current_error = load(attempt.attempt_id)
            awaiting_start = current ~= nil and current.execution_state == "starting"
        end
        process.unmonitor(runner)
        feed.close()
        if failure then return fail("CONFLICT", failure) end
        if not current then return assert(current_error) end
        if not transitions.live(current.execution_state) and current.execution_state ~= "exited" then
            return fail("CONFLICT", "the attempt is not live after startup")
        end
        if generation <= current.attachment_generation then return fail("CONFLICT", "attachment generation changed during startup") end
        attempt = current
    end
    local result = transition(attempt.attempt_id, {change = "attach", facts = {attachment_generation = generation, recipient = recipient}, evidence = {kind = "attach", detail = "generation " .. tostring(generation)}})
    if not result.ok then return result end
    if type(runner) == "string" and runner ~= "" then
        -- Success requires the runner's fence reply after its installation
        -- evidence commits. A deadline records uncertainty and refuses attach;
        -- it cannot acknowledge replacement of the execution-channel recipient.
        local fences = assert(process.listen(protocol.TOPIC_FENCED, {message = true}))
        process.send(runner, protocol.TOPIC_CONTROL, {command = "attach", control_token = row.control_token, recipient = recipient, generation = generation})
        local timer = seam.after("bee.placement.native.service.service.fence_timer", tostring(protocol.FENCE_TIMEOUT_MS) .. "ms", {attempt_id = attempt.attempt_id})
        local fenced = false
        local answered = false
        local refused = false
        local refusal_reason: string? = nil
        while not answered do
            local selected = channel.select({fences:case_receive(), timer:case_receive()})
            if not selected.ok or selected.channel == timer then
                answered = true
            else
                local message = selected.value
                local data: unknown = message:payload():data()
                if tostring(message:from()) == runner and type(data) == "table" and data.attempt_id == attempt.attempt_id and data.generation == generation then
                    answered = true
                    fenced = data.fenced == true
                    refused = data.refused == true
                    if type(data.reason) == "string" then refusal_reason = data.reason end
                end
            end
        end
        process.unlisten(fences)
        if refused then
            local restored = transition(attempt.attempt_id, {change = "attach", facts = {attachment_generation = attempt.attachment_generation, recipient = previous_recipient},
                evidence = {kind = "attach.refused", detail = "runner refused generation " .. tostring(generation) .. ": " .. (refusal_reason or "recipient is not monitorable")}})
            if not restored.ok then return restored end
            return fail("CONFLICT", "runner refused attachment: " .. (refusal_reason or "recipient is not monitorable"))
        end
        if not fenced then
            if exited then
                transition(attempt.attempt_id, {change = "note", evidence = {kind = "attach.unanswered", detail = "runner gone after exit; generation " .. tostring(generation) .. " has nothing to attach to"}})
                return fail("CONFLICT", "the attempt has exited and its runner is gone")
            end
            local uncertain = transition(attempt.attempt_id, {change = "lose", evidence = {kind = "attach.unfenced", detail = "runner did not acknowledge generation " .. tostring(generation) .. " within " .. tostring(protocol.FENCE_TIMEOUT_MS) .. " ms"}})
            if not uncertain.ok then return uncertain end
            return fail("UNAVAILABLE", "runner did not acknowledge attachment generation " .. tostring(generation))
        end
        local attached, read_error = load(attempt.attempt_id)
        if not attached then return assert(read_error) end
        return succeed(attached)
    end
    return result
end
-- A start answers once its runner claimed the attempt, before any child runs.
function M.start_local(value: unknown, runner_ref: string?): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "start request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id", "gateway_binding"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local gateway_binding: string? = nil
    if object.gateway_binding ~= nil then
        gateway_binding = bounds.id(object.gateway_binding)
        if not gateway_binding then return fail("INVALID", "gateway_binding is not an identifier") end
    end
    local attempt, denied, row = load(object.attempt_id, store.RUN)
    if not attempt or not row then return assert(denied) end
    if attempt.execution_state ~= "intended" then return succeed(attempt) end
    local host, host_error = resources.runner_host()
    if not host then return fail("STORAGE", host_error or "runner host") end
    local spec, spec_error = store.spec(row)
    if not spec then return fail("STORAGE", spec_error or "attempt spec unreadable") end
    local materialization_key, authorization_denied = service.authorize_materialization(attempt, row, spec, gateway_binding)
    if authorization_denied then return authorization_denied end
    local reply_topic = "bee.placement.start." .. (uuid.v7() or attempt.attempt_id)
    local replies = assert(process.listen(reply_topic, {message = true}))
    local events = assert(process.events())
    -- A runner of a container placement is another entry with more rights.
    local runner, spawn_error = process.spawn_monitored(runner_ref or (row.placement_kind == "docker" and resources.DOCKER_RUNNER or resources.RUNNER), host,
        attempt.attempt_id, process.pid(), reply_topic, gateway_binding, materialization_key)
    if not runner then
        process.unlisten(replies)
        return fail("UNAVAILABLE", "spawn runner: " .. tostring(spawn_error))
    end
    local outcome: Reply? = nil
    while not outcome do
        local selected = channel.select({replies:case_receive(), events:case_receive()})
        if not selected.ok then
            outcome = fail("UNAVAILABLE", "start interrupted")
        elseif selected.channel == replies then
            if tostring(selected.value:from()) == tostring(runner) then
                local decoded, decode_error = service_reply.decode(selected.value:payload():data())
                outcome = not decoded and fail("UNAVAILABLE", "runner reply: " .. tostring(decode_error))
                    or decoded.ok and succeed(decoded.value) or fail(decoded.error.code, decoded.error.message)
            end
        elseif selected.value.kind == process.event.EXIT and tostring(selected.value.from) == tostring(runner) then
            outcome = fail("UNAVAILABLE", "the runner ended before it claimed the attempt: "
                .. reasons.recorded(attempt.attempt_id, "process_end", selected.value.result))
        elseif selected.value.kind == process.event.CANCEL then
            local current, load_error = load(attempt.attempt_id)
            local stopped = current and service.stop_attempt(current, "cooperative") or assert(load_error)
            outcome = stopped.ok and fail("UNAVAILABLE", "start cancelled") or stopped
        end
    end
    process.unlisten(replies)
    process.unmonitor(runner)
    -- Another start of the same attempt may have won the claim.
    if not outcome.ok and outcome.error and outcome.error.code == "CONFLICT" then
        local current = load(attempt.attempt_id)
        if current and current.execution_state ~= "intended" then return succeed(current) end
    end
    return outcome
end
function M.start(value: unknown): Reply
    return M.start_local(value, nil)
end
function M.stop(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "stop request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id", "mode"})
    if unknown_field then return fail("INVALID", unknown_field) end
    if object.mode ~= nil and not bounds.member(object.mode, types.STOP_MODES) then return fail("INVALID", "mode must be cooperative or forced") end
    local mode: types.StopMode = object.mode == "forced" and "forced" or "cooperative"
    local attempt, denied = load(object.attempt_id)
    if not attempt then return assert(denied) end
    return service.stop_attempt(attempt, mode)
end
-- status is an attempt as it stands. No event tells when a group empties, so
-- one that waits for that is settled by whoever reads it.
function M.status(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied, row = load(id)
    if not attempt then return assert(denied) end
    if service.leftovers(row) then
        local settled = service.reconcile_attempt(attempt)
        if not settled.ok then return settled end
        attempt, denied, row = load(id)
        if not attempt then return assert(denied) end
    end
    local liveness: types.Liveness = {observed = false, at = store.now(), detail = "runtime owner unavailable"}
    if attempt.execution_state == "exited" then
        liveness = {observed = true, alive = false, at = store.now(), detail = "recorded runtime exit"}
        if row and row.exit_source == "person" then liveness = {observed = false, at = store.now(), detail = "the person released it; what it started may still run"} end
    elseif service.leftovers(row) then
        liveness = {observed = true, alive = true, at = store.now(), detail = "the agent ended; processes it started still run"}
    elseif (attempt.execution_state == "running" or attempt.execution_state == "stopping") and row and row.runner_pid then
        liveness = {observed = true, alive = true, at = tostring(row.updated_at), detail = "last published runtime child state"}
    end
    return succeed({attempt = attempt, liveness = liveness})
end
-- clear ends an attempt on the word of the person who looked: one whose agent
-- ended and left processes, by ending those; one whose end nobody can prove,
-- because the person says its agent is gone. The second is refused while a
-- runner answers or the recorded process group still has members. Where Bee
-- could not end what an agent left, only the person's explicit leave gives the
-- session back; the attempt keeps saying that those processes may still run.
function M.clear(value: unknown): Reply
    local object = bounds.object(value)
    local id = object and bounds.id(object.attempt_id)
    if not object or not id or bounds.fields(object, {"attempt_id", "leave"}) or (object.leave ~= nil and type(object.leave) ~= "boolean") then
        return fail("INVALID", "clear names an attempt_id, and whether what still runs is left alone")
    end
    local attempt, denied = load(id)
    if not attempt then return assert(denied) end
    local owned = recorded_row(id)
    if not owned or owned.placement_kind == "docker" then return fail("INVALID", "only a native agent is cleared by the person") end
    if not security.can(store.CLEAR, id) then return fail("FORBIDDEN", "only the person clears an agent whose end is unproven") end
    if service.leftovers(owned) then
        local ended, problem = service.settle_leftovers(attempt, owned, "forced")
        if not problem then return ended end
        if object.leave ~= true then return fail("CONFLICT", "Bee could not end the processes this agent left; they may keep running: " .. problem) end
        return transition(id, {change = "leave_running", evidence = {kind = "person.left_running",
            detail = tostring(service.actor()) .. " gives the session back although processes of group " .. tostring(owned.pgid) .. " may still run"}})
    end
    local settled = service.reconcile_attempt(attempt)
    local current = settled.ok and load(id) or nil
    if not current then return settled end
    if current.execution_state ~= "uncertain" then
        if transitions.live(current.execution_state) then return fail("CONFLICT", "the agent still runs; stop it first") end
        return succeed(current)
    end
    local row = recorded_row(id)
    local pgid = row and bounds.integer(row.pgid) or nil
    if pgid and hostprocess.group_present(pgid) == true then return fail("CONFLICT", "process group " .. tostring(pgid) .. " of this agent still has members; end it first") end
    service.retire_gateway(current, "cleared by the person")
    return transition(id, {change = "clear", evidence = {kind = "person.cleared", detail = tostring(service.actor()) .. " says the agent no longer runs"}})
end
function M.reconcile(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied = load(id)
    if not attempt then return assert(denied) end
    return service.reconcile_attempt(attempt)
end
-- Cleanup follows the runtime owner's completion record.
function M.cleanup(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied = load(id)
    if not attempt then return assert(denied) end
    return service.cleanup_attempt(attempt)
end
-- What this placement is: its measured capability, its interim authority
-- limits and its bounds. Roots are host policy, grants are correlation
-- data, and no credential broker exists yet.
function M.capabilities(): Reply
    local measured = capability.measure()
    local measurement = executable.capabilities()
    return succeed({capability = measured.capability, exit_observation = measured.exit_observation, stdin_close = measured.stdin_close, detail = measured.detail,
        executable_measurement = {streaming = measurement.streaming, read_only_volume = measurement.read_only_volume, detail = measurement.detail},
        revocation_enforcement = {mode = "stop_on_reconcile", reconcile_timeout_ms = service.RECONCILE_TIMEOUT_MS, stop_grace_ms = "per attempt", sweep_bound = service.SWEEP_BOUND},
        credential_broker = true, max_chunk_bytes = protocol.MAX_CHUNK_BYTES,
        gateway = {materialization = "placement_authorized_key", token_projection = "environment", takeover_grace_ms = protocol.TAKEOVER_GRACE_MS, seal_on = {"child_exit"}, revocation_on = {"refused_start", "carrier_loss_without_takeover", "reconcile_end", "carrier_close"},
            hook_events = {"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "Stop"}, shutdown_events_not_admitted = {"SessionEnd", "StopFailure"}},
        max_write_bytes = protocol.MAX_WRITE_BYTES, max_outstanding_chunks = protocol.MAX_OUTSTANDING_CHUNKS, max_spool_bytes = protocol.MAX_SPOOL_BYTES,
        max_evidence_page = store.MAX_EVIDENCE_PAGE, canonical = canonical.encode({capability = measured.capability})})
end
return M

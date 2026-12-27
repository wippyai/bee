-- MIT. The native placement operations. Every operation authenticates the
-- owner, reads the recorded attempt, and changes it only through a
-- transition with evidence. The runner does the external work.
local process = require("process")
local logger = require("logger")
local funcs = require("funcs")
local channel = require("channel")
local sql = require("sql")
local uuid = require("uuid")
local bounds = require("bounds")
local trust_lifetime = require("trust_lifetime")
local canonical = require("canonical")
local types = require("types")
local transitions = require("transitions")
local store = require("store")
local executable = require("executable")
local resources = require("resources")
local capability = require("capability")
local homes = require("homes")
local protocol = require("protocol")
local service_reply = require("service_reply")
local workdir_preparers = require("workdir_preparers")
local supervision = require("supervision")
local demand = require("demand")
local hostprocess = require("hostprocess")
local launch_environment = require("launch_environment")
local exec = require("exec")
local quote = require("quote")
local security = require("security")
local part_preparation = require("part_preparation")
local M = {}
local attempt_access = require("attempt_access")
local load = attempt_access.load
local named = attempt_access.named
local recorded_row = attempt_access.recorded_row
type Reply = part_preparation.Reply
local fail = part_preparation.fail
local succeed = part_preparation.succeed
local decode_reply = part_preparation.decode_reply
local transition = part_preparation.transition
M.actor = part_preparation.actor
M.transition = transition
M.configured_home = part_preparation.configured_home
M.check_grants = part_preparation.check_grants
M.authorize_materialization = part_preparation.authorize_materialization
M.record = part_preparation.record
M.RECONCILE_TIMEOUT_MS = 5000
M.SWEEP_BOUND = 64
M.host_boot = store.host_boot
-- No process outlives its boot: a child recorded under an earlier boot ended
-- when the machine restarted, whether or not its runtime owner saw the exit.
function M.host_restart(row: store.Row?): string?
    local recorded = row and bounds.id(row.boot_id) or nil
    local current = M.host_boot()
    if not recorded or not current or recorded == current then return nil end
    return "the machine restarted after the child started; boot " .. recorded .. " is now " .. current
end
-- A process group id stays allocated while any process belongs to the group,
-- so the recorded group of a child that led it, with no member left, proves
-- the recorded child tree ended, whichever boot it ran in. A present group,
-- or a group recorded without the child that led it, proves nothing.
function M.group_ended(row: store.Row?): (string?, string?)
    local pgid = row and bounds.integer(row.pgid) or nil
    local pid = row and bounds.integer(row.pid) or nil
    if not pgid or pid ~= pgid then return nil, nil end
    local present, probe_error = hostprocess.group_present(pgid)
    if probe_error then return nil, "process group " .. tostring(pgid) .. " is not observable: " .. tostring(probe_error) end
    if present ~= false then return nil, nil end
    return "recorded process group " .. tostring(pgid) .. " has no members", nil
end
-- The proof that a recorded child is gone when its runtime owner did not
-- observe the exit: the machine restarted, or its process group is empty.
-- The evidence kind names which one; an unobservable group is reported.
function M.exit_proof(row: store.Row?): (string?, string?, string?)
    local restarted = M.host_restart(row)
    if restarted then return "host.restarted", restarted, nil end
    local ended, unobservable = M.group_ended(row)
    if ended then return "group.ended", ended, nil end
    return nil, nil, unobservable
end
-- leftovers is whether the agent of an attempt ended and left processes in the
-- group it led.
local function leftovers(row: store.Row?): boolean
    return row ~= nil and row.execution_state == "stopping" and row.exit_source ~= nil
end
-- end_group ends what is left in a recorded group and answers once it is
-- empty. While it has members, its number names no other group.
local function end_group(pgid: integer, mode: types.StopMode): string?
    local executor_ref, executor_error = resources.executor()
    local executor = executor_ref and exec.get(executor_ref)
    if not executor then return executor_error or "placement executor unavailable" end
    local proc, command_error = executor:exec(quote.line({"sh", "-c", [[kill -s "$1" -- "-$2" || exit 0
n=0
while kill -s 0 -- "-$2" 2>/dev/null; do n=$((n+1)); [ $n -lt 200 ] || { echo "its processes ignore the signal" >&2; exit 1; }; sleep 0.02; done]], "bee-group", mode == "forced" and "KILL" or "TERM", tostring(pgid)}))
    local started, start_error = nil, command_error
    if proc then started, start_error = proc:start() end
    local code, wait_error = nil, start_error
    if proc and started then code, wait_error = proc:wait() end
    executor:release()
    return code ~= 0 and "process group " .. tostring(pgid) .. " still has members: " .. tostring(wait_error or "they ignore the signal") or nil
end
-- ask_child says that a child is asked for, in the folders the spec
-- records. It runs directly before the executor starts it.
function M.ask_child(db: sql.DB, attempt_id: string, request: types.Spec, detail: string): string?
    local replaced = launch_environment.folders_changed(request)
    if replaced then return replaced end
    local asked = store.transition(db, attempt_id, {change = "ask_child", evidence = {kind = "child.creating", detail = detail}})
    return not asked.ok and (asked.message or "attempt stopped before start") or nil
end
-- end_binding revokes or seals the gateway binding a runner or a window was
-- given, and says on the attempt what came of it.
function M.end_binding(db: sql.DB, attempt_id: string, how: "revoke" | "seal", binding: string, why: string)
    local target = how == "seal" and resources.GATEWAY_SEAL or resources.GATEWAY_REVOKE
    local raw, call_error = funcs.call(target, {binding_id = binding})
    local reply = bounds.object(raw)
    local done = not call_error and reply ~= nil and reply.ok == true
    store.transition(db, attempt_id, {change = "note", evidence = {kind = "gateway." .. (done and (how == "seal" and "sealed" or "revoked") or how .. "_failed"),
        detail = why .. (done and "; binding " .. binding or ": " .. tostring(call_error or "gateway refused"))}})
end
-- finish_child records the end of the child a runner or a window watched. When
-- the attempt answers for its whole group, what is left of it ends with an
-- agent Bee stopped, and keeps the attempt open after one that ended itself.
function M.finish_child(db: sql.DB, attempt_id: string, facts: store.Facts, detail: string, stopped: boolean): store.Result
    local row = store.row(db, attempt_id)
    local pgid = facts.pgid or (row and bounds.integer(row.pgid)) or nil
    local pid = facts.pid or (row and bounds.integer(row.pid)) or nil
    local present = pgid ~= nil and pid == pgid and row ~= nil and row.placement_kind ~= "docker" and row.required_cleanup ~= "direct_process" and hostprocess.group_present(pgid) == true
    if present and pgid and row and (stopped or row.execution_state == "stopping") then present = end_group(pgid, "forced") ~= nil end
    if not present then return store.transition(db, attempt_id, {change = "finish", facts = facts, evidence = {kind = "child.exited", detail = detail}}) end
    return store.transition(db, attempt_id, {change = "leave", facts = facts, evidence = {kind = "child.left_group", detail = detail .. "; processes it started still run in group " .. tostring(pgid)}})
end
-- The identity a native child is recorded under: its pid, and its group when
-- it leads one. Its claim recorded the boot.
function M.child_identity(pid: integer, group: boolean): store.Facts
    return {pid = pid, pgid = group and pid or nil}
end
local function proven_exit(attempt: types.Attempt, kind: string, detail: string): Reply
    M.retire_gateway(attempt, detail)
    local proven = transition(attempt.attempt_id, {change = "prove", evidence = {kind = kind, detail = detail}})
    if proven.ok then return proven end
    -- Supervision may have settled the attempt meanwhile; its row says so.
    local current = load(attempt.attempt_id)
    return current and current.execution_state == "exited" and succeed(current) or proven
end
-- settle_leftovers ends an attempt once the group its ended agent led is
-- empty. A mode asks what is left of that group to end first; what does not
-- end keeps the attempt open, and its log says why.
local function settle_leftovers(attempt: types.Attempt, row: store.Row, mode: types.StopMode?): (Reply, string?)
    local proof, detail = M.exit_proof(row)
    if not proof and mode then
        local pgid = bounds.integer(row.pgid)
        local problem = not pgid and "no process group is recorded" or end_group(assert(pgid), mode)
        if problem then return transition(attempt.attempt_id, {change = "note", evidence = {kind = "stop.unproven", detail = problem}}), problem end
        proof, detail = M.exit_proof(row)
    end
    return proof and detail and proven_exit(attempt, proof, detail) or succeed(attempt)
end
local function unproven_detail(detail: string, unobservable: string?): string
    if unobservable then return detail .. "; " .. unobservable end
    return detail
end
-- Retires the gateway bindings an attempt holds at or below its attached
-- carrier epoch; the placement supervision owns this independently of any
-- carrier, and the epoch fence keeps a later carrier's binding alive.
function M.retire_gateway(attempt: types.Attempt, why: string)
    local db = store.open()
    if not db then return end
    local row = store.row(db, attempt.attempt_id)
    local request = row and store.spec(row) or nil
    db:release()
    if not request or not request.gateway or attempt.attachment_generation < 1 then return end
    local raw, call_error = funcs.call(resources.GATEWAY_REVOKE_ATTEMPT, {attempt_id = attempt.attempt_id, carrier_epoch = attempt.attachment_generation})
    local detail = why .. "; bindings through carrier epoch " .. tostring(attempt.attachment_generation)
    local reply = not call_error and decode_reply(raw) or nil
    if call_error or not reply or not reply.ok then
        local refused = reply and not reply.ok and reply.error.code or nil
        detail = detail .. " not revoked: " .. tostring(call_error or refused or "invalid reply")
        transition(attempt.attempt_id, {change = "note", evidence = {kind = "gateway.revoke_failed", detail = detail}})
        return
    end
    transition(attempt.attempt_id, {change = "note", evidence = {kind = "gateway.revoked", detail = detail}})
end
-- Start admission ends when a durable attempt is monitored, before execution.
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
    local attempt, denied, row = attempt_access.load(object.attempt_id, store.RUN)
    if not attempt or not row then return assert(denied) end
    if attempt.execution_state ~= "intended" then return succeed(attempt) end
    local host, host_error = resources.runner_host()
    if not host then return fail("STORAGE", host_error or "runner host") end
    local spec, spec_error = store.spec(row)
    if not spec then return fail("STORAGE", spec_error or "attempt spec unreadable") end
    local materialization_key, authorization_denied = M.authorize_materialization(attempt, row, spec, gateway_binding)
    if authorization_denied then return authorization_denied end
    local reply_topic = "bee.placement.start." .. (uuid.v7() or attempt.attempt_id)
    local replies = assert(process.listen(reply_topic, {message = true}))
    local events = assert(process.events())
    local supervisor, spawn_error = process.spawn_monitored("bee.placement.native.service:startup", host,
        attempt.attempt_id, process.pid(), reply_topic, runner_ref or resources.RUNNER, host,
        gateway_binding, materialization_key, attempt.attachment_generation)
    if not supervisor then
        process.unlisten(replies)
        return fail("UNAVAILABLE", "spawn startup supervisor: " .. tostring(spawn_error))
    end
    local outcome: Reply? = nil
    while not outcome do
        local selected = channel.select({replies:case_receive(), events:case_receive()})
        if not selected.ok then
            outcome = fail("UNAVAILABLE", "start interrupted")
        elseif selected.channel == replies then
            local message = selected.value
            if tostring(message:from()) == tostring(supervisor) then
                local decoded, decode_error = service_reply.decode(message:payload():data())
                if not decoded then outcome = fail("UNAVAILABLE", "startup admission reply: " .. tostring(decode_error))
                elseif not decoded.ok then outcome = fail(assert(decoded.error.code, "startup rejection omitted code"), assert(decoded.error.message, "startup rejection omitted cause"))
                else outcome = succeed(decoded.value) end
            end
        elseif selected.channel == events then
            local event = selected.value
            if event.kind == process.event.EXIT and tostring(event.from) == tostring(supervisor) then
                local result = bounds.object(event.result)
                outcome = fail("UNAVAILABLE", "startup supervisor exited: " .. tostring(result and result.error or event.kind))
            elseif event.kind == process.event.CANCEL then
                local current, load_error = load(attempt.attempt_id)
                if not current then outcome = assert(load_error)
                else
                    local stopped = M.stop_attempt(current, "cooperative")
                    outcome = stopped.ok and fail("UNAVAILABLE", "start cancelled") or stopped
                end
            end
        end
    end
    process.unlisten(replies)
    process.unmonitor(supervisor)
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
    return M.stop_attempt(attempt, mode)
end
-- stop_attempt is the owner-independent core shared with supervision.
function M.stop_attempt(attempt: types.Attempt, mode: types.StopMode): Reply
    if attempt.execution_state == "intended" then
        -- Both runners must claim starting before materializing files or
        -- creating a child. Winning that same claim proves there is nothing
        -- to signal or remove and releases the retained session atomically.
        local stopped = transition(attempt.attempt_id, {change = "withdraw", evidence = {
                kind = "stop.before_start", detail = "stopped before runner claim; no child or attempt home was created"}})
        if stopped.ok or not stopped.error or stopped.error.code ~= "CONFLICT" then return stopped end
        -- Startup may have won. Use its recorded identity and normal stop
        -- path; never infer that the starting child is absent.
        local current, denied = load(attempt.attempt_id)
        if not current then return assert(denied) end
        attempt = current
    end
    if not transitions.live(attempt.execution_state) then return succeed(attempt) end
    local row = recorded_row(attempt.attempt_id)
    if row and leftovers(row) then return (settle_leftovers(attempt, row, mode)) end
    local runner = row and row.runner_pid or nil
    local request = row and store.spec(row) or nil
    local grace = request and request.timeouts.stop_grace_ms or types.DEFAULT_STOP_GRACE_MS
    if attempt.execution_state == "starting" and (not row or row.pid == nil) and (runner == nil or runner == "") then
        -- The supervisor may still be installing its child monitor. Record
        -- stop intent; the runner checks it before materialization is released.
        return transition(attempt.attempt_id, {change = "stop", facts = {stop_mode = mode},
            evidence = {kind = "stop.requested", detail = mode .. " before runner monitor installation"}})
    end
    if row and type(runner) == "string" and runner ~= "" then
        -- The intent is recorded before the runner acts on it: a runner that
        -- observes the exit at once records exited next, and stopping is the
        -- only state that exit follows from here.
        local requested = transition(attempt.attempt_id, {change = "stop", facts = {stop_mode = mode}, evidence = {kind = "stop.requested", detail = mode .. " through the runner, grace " .. tostring(grace) .. " ms"}})
        if not requested.ok then
            local current = load(attempt.attempt_id)
            if current and not transitions.live(current.execution_state) then return succeed(current) end
            return requested
        end
        local sent, send_error = process.send(runner, protocol.TOPIC_CONTROL, {command = "stop", control_token = row.control_token, mode = mode, grace_ms = grace})
        if sent then return requested end
        if attempt.execution_state == "starting" and (not row or row.pid == nil) then
            -- The durable stop is also checked by the runner before launch.
            return transition(attempt.attempt_id, {change = "note", evidence = {kind = "stop.delivery_failed", detail = tostring(send_error) .. "; durable stop remains requested during startup"}})
        end
    end
    local proof, detail, unobservable = M.exit_proof(row)
    if proof and detail then return proven_exit(attempt, proof, detail) end
    return transition(attempt.attempt_id, {change = "lose", evidence = {kind = "stop.unproven",
        detail = unproven_detail("runtime process owner unavailable; no recoverable native handle", unobservable)}})

end
-- A runner that answers a typed status request for this attempt is
-- supervising it: that proves supervision and reports what the runner
-- observes, never that the child runs or that its scope is gone.
local function runner_status(row: store.Row?, attempt: types.Attempt): (string?, string?)
    local runner = row and row.runner_pid or nil
    if not row or type(runner) ~= "string" or runner == "" then return nil, nil end
    local probe, probe_error = uuid.v4()
    if probe_error or not probe then return nil, nil end
    local expected: protocol.StatusProbe = {runner = runner, attempt_id = attempt.attempt_id, generation = attempt.attachment_generation, probe = probe}
    local replies = assert(process.listen(protocol.TOPIC_STATUS, {message = true}))
    local events = assert(process.events())
    local monitored = process.monitor(runner)
    if not monitored then process.unlisten(replies); return nil, "runtime owner is absent" end
    local sent = process.send(runner, protocol.TOPIC_CONTROL, {command = "status", control_token = row.control_token, attempt_id = attempt.attempt_id, probe = probe})
    if not sent then process.unmonitor(runner); process.unlisten(replies); return nil, "runtime owner is absent" end
    local detail: string? = nil
    local execution: string? = nil
    while true do
        local selected = channel.select({replies:case_receive(), events:case_receive()})
        if not selected.ok then break end
        if selected.channel == events then
            if selected.value.kind == process.event.CANCEL
                or (selected.value.kind == process.event.EXIT and tostring(selected.value.from) == runner) then break end
            goto next_status
        end
        local message = selected.value
        local status = protocol.status_reply_accepted(tostring(message:from()), message:payload():data(), expected)
        if status then
            execution = status.execution
            detail = "runner reports " .. status.execution .. ", generation " .. tostring(status.generation) .. ", eof " .. tostring(status.eof_seen) .. ", pending outputs " .. tostring(status.pending_outputs) .. ", remembered writes " .. tostring(status.remembered_writes)
            break
        end
        ::next_status::
    end
    process.unmonitor(runner)
    process.unlisten(replies)
    return execution, detail
end
-- alive is whether a process the attempt names still exists; nil says it
-- cannot be told.
local function alive(value: unknown): (boolean?, string?)
    local pid = bounds.id(value)
    if not pid then return false, nil end
    local monitored, problem = process.monitor(pid)
    if monitored then process.unmonitor(pid); return true, nil end
    if problem and problem:kind() == errors.NOT_FOUND then return false, nil end
    if problem and problem:kind() == errors.ALREADY_EXISTS then return true, nil end
    return nil, tostring(problem or "runtime monitor unavailable")
end
function M.runner_present(row: store.Row): (boolean?, string?) return alive(row.runner_pid) end
-- await_starter watches the process that is to start an attempt from here on,
-- and ends the attempt when that process is gone.
function M.await_starter(attempt: types.Attempt, row: store.Row): Reply
    local starter = bounds.id(row.starter_pid)
    local monitored, problem = false, nil
    if starter then monitored, problem = process.monitor(starter) end
    if monitored or (problem and problem:kind() ~= errors.NOT_FOUND) then return succeed(attempt) end
    return transition(attempt.attempt_id, {change = "abandon", evidence = {kind = "stop.before_start", detail = "the window that was to start it closed; no child was created"}})
end
function M.reconcile_attempt(attempt: types.Attempt): Reply
    if attempt.execution_state == "uncertain" then
        local proof, detail = M.exit_proof(recorded_row(attempt.attempt_id))
        if proof and detail then return proven_exit(attempt, proof, detail) end
    end
    if not transitions.live(attempt.execution_state) then return succeed(attempt) end
    local row = recorded_row(attempt.attempt_id)
    -- What an ended agent left runs on until somebody asked it to stop, a
    -- grant it rested on ended, or it ends by itself.
    if row and leftovers(row) then return (settle_leftovers(attempt, row, row.stop_reason ~= nil and "forced" or nil)) end
    if attempt.execution_state == "starting" and row then
        -- The startup supervisor or the window that claimed the attempt owns
        -- its outcome while it lives. Once neither does and no child was asked
        -- for, nothing started.
        local present = alive(row.supervisor_pid)
        if present == false then present = M.runner_present(row) end
        if present == false and row.spawn == "none" then
            M.retire_gateway(attempt, "runtime owner ended before child creation")
            return transition(attempt.attempt_id, {change = "prove", evidence = {kind = "child.not_started", detail = "runtime monitor reports owner absent; no child was asked for"}})
        end
        if present then
            local enforcement = M.supervise_grants(attempt)
            if enforcement then return enforcement end
            return transition(attempt.attempt_id, {change = "note", evidence = {kind = "reconcile.supervised", detail = "startup outcome belongs to the runtime runner monitor"}})
        end
    end
    local execution, detail = runner_status(row, attempt)
    if execution then
        local enforcement = M.supervise_grants(attempt)
        if enforcement then return enforcement end
        return transition(attempt.attempt_id, {change = "note", evidence = {kind = "reconcile.supervised", detail = detail or "runtime owner responds"}})
    end
    local proof, proven, unobservable = M.exit_proof(row)
    if proof and proven then return proven_exit(attempt, proof, proven) end
    M.retire_gateway(attempt, "runtime owner unavailable")
    return transition(attempt.attempt_id, {change = "lose", evidence = {kind = "reconcile.unobserved",
        detail = unproven_detail("runtime owner unavailable; native handle recovery is unsupported", unobservable)}})
end
-- status is an attempt as it stands. No event tells when a group empties, so
-- one that waits for that is settled by whoever reads it.
function M.status(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied, row = load(id)
    if not attempt then return assert(denied) end
    if leftovers(row) then
        local settled = M.reconcile_attempt(attempt)
        if not settled.ok then return settled end
        attempt, denied, row = load(id)
        if not attempt then return assert(denied) end
    end
    local liveness: types.Liveness = {observed = false, at = store.now(), detail = "runtime owner unavailable"}
    if attempt.execution_state == "exited" then
        liveness = {observed = true, alive = false, at = store.now(), detail = "recorded runtime exit"}
        if row and row.exit_source == "person" then liveness = {observed = false, at = store.now(), detail = "the person released it; what it started may still run"} end
    elseif leftovers(row) then
        liveness = {observed = true, alive = true, at = store.now(), detail = "the agent ended; processes it started still run"}
    elseif (attempt.execution_state == "running" or attempt.execution_state == "stopping") and row and row.runner_pid then
        liveness = {observed = true, alive = true, at = tostring(row.updated_at), detail = "last published runtime child state"}
    end
    local private_home: boolean? = nil
    if attempt.session_ref then
        if not row then return fail("STORAGE", "retained placement row is unavailable") end
        local selected, selection_error = store.private_home(row)
        if selected == nil then return fail("STORAGE", selection_error or "read retained placement HOME selection") end
        private_home = selected
    end
    return succeed({attempt = attempt, liveness = liveness, private_home = private_home})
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
    if owned and leftovers(owned) then
        local ended, problem = settle_leftovers(attempt, owned, "forced")
        if not problem then return ended end
        if object.leave ~= true then return fail("CONFLICT", "Bee could not end the processes this agent left; they may keep running: " .. problem) end
        return transition(id, {change = "leave_running", evidence = {kind = "person.left_running",
            detail = tostring(M.actor()) .. " gives the session back although processes of group " .. tostring(owned.pgid) .. " may still run"}})
    end
    local settled = M.reconcile_attempt(attempt)
    local current = settled.ok and load(id) or nil
    if not current then return settled end
    if current.execution_state ~= "uncertain" then
        if transitions.live(current.execution_state) then return fail("CONFLICT", "the agent still runs; stop it first") end
        return succeed(current)
    end
    local row = recorded_row(id)
    local pgid = row and bounds.integer(row.pgid) or nil
    if pgid and hostprocess.group_present(pgid) == true then return fail("CONFLICT", "process group " .. tostring(pgid) .. " of this agent still has members; end it first") end
    M.retire_gateway(current, "cleared by the person")
    return transition(id, {change = "clear", evidence = {kind = "person.cleared", detail = tostring(M.actor()) .. " says the agent no longer runs"}})
end
function M.reconcile(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied = load(id)
    if not attempt then return assert(denied) end
    return M.reconcile_attempt(attempt)
end
-- sweep: placement's own supervision reconciles every live attempt, which
-- bounds how long revoked authority stays in use.
-- wake_supervision asks the attempt's supervision owner to run. The Docker
-- owner is a permanent service woken directly; the native sweeper is woken
-- through the Hive supervisor. The attempt's state is durable and each owner
-- reads its backlog when it starts, so a wake it cannot take is recorded on the
-- attempt and served by that start.
function M.wake_supervision(db: sql.DB, attempt_id: string, kind: unknown): boolean
    local owner = kind == "docker" and resources.DOCKER_OWNER or resources.SWEEPER
    local woke, problem = false, nil
    if kind == "docker" then
        local pid = process.registry.lookup(resources.DOCKER_OWNER, process.registry.LOCAL)
        if pid then
            local sent, send_error = process.send(tostring(pid), resources.DOCKER_WAKE, {})
            woke, problem = sent == true, send_error and tostring(send_error) or nil
        else problem = "Docker owner is not running" end
    else
        woke, problem = demand.wake(owner)
    end
    if not woke then
        store.transition(db, attempt_id, {change = "note", evidence = {kind = "supervision.wake_deferred",
            detail = owner .. " wake deferred to its startup backlog read: " .. tostring(problem)}})
    end
    return woke
end
function M.pending(): boolean
    local db, problem = store.open()
    if not db then error(problem or "open placement backlog") end
    local called, pending = pcall(function(): boolean
        return supervision.pending(db, "native")
    end)
    db:release()
    if not called then error(tostring(pending)) end
    return pending == true
end

function M.acknowledge_window_exit(attempt_id: string): Reply
    return transition(attempt_id, {change = "report_exit", evidence = {kind = "session.exit_reported", detail = "reported managed window exit to Sessions"}})
end

-- A sweep can outlive the terminal owner or find its exit already recorded.
-- Acknowledge delivery in the placement ledger after Sessions commits it.
local function report_window_exit(attempt: types.Attempt, session: string): Reply
    local workspace = session:match("^bs:[^:]+:([^:]+):[^:]+$")
    if not workspace then return fail("STORAGE", "managed window session identity is invalid") end
    local actor, actor_error = security.new_actor(attempt.owner_id, {workspace_id = workspace})
    if not actor then return fail("UNAVAILABLE", tostring(actor_error)) end
    local raw, call_error = funcs.new():with_actor(actor):call("bee.threads.sessions.binding:detach", {
        session = session, attempt_id = attempt.attempt_id, operation_key = "placement-window-exit"})
    local reply = not call_error and decode_reply(raw) or nil
    if not reply then return fail("UNAVAILABLE", tostring(call_error or "Sessions returned no exit receipt")) end
    if not reply.ok and reply.error.code ~= "STALE" and reply.error.code ~= "NOT_FOUND" then
        return fail(reply.error.code, reply.error.message)
    end
    return M.acknowledge_window_exit(attempt.attempt_id)
end

function M.sweep(): Reply
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local rows, err = supervision.rows(db, "native", M.SWEEP_BOUND)
    if err or not rows then
        db:release()
        return fail("STORAGE", "read live attempts")
    end
    local live: {types.Attempt} = {}
    -- A managed window owns its child directly; no runner supervisor watches
    -- that owner, so supervision proves the child's outcome once the owner
    -- is gone and reports the live owners it watches.
    local window_owners: {[string]: string} = {}
    local window_sessions: {[string]: string} = {}
    for _, row in ipairs(rows) do
        local attempt_id = bounds.id(row.attempt_id)
        if not attempt_id then
            db:release()
            return fail("STORAGE", "live attempt identifier is corrupt")
        end
        local attempt, row, attempt_error = store.load(db, attempt_id)
        if not attempt or not row then
            db:release()
            return fail("STORAGE", attempt_error or "live attempt row is corrupt")
        end
        live[#live + 1] = attempt
        if attempt.execution_state == "intended" then window_owners[attempt_id] = bounds.id(row.starter_pid)
        elseif row.is_window == 1 then
            local owner, session = bounds.id(row.runner_pid), attempt.session_ref
            if owner then window_owners[attempt_id] = owner end
            if row.exit_reported == 0 and session and session:match("^bs:") then window_sessions[attempt_id] = session end
        end
    end
    db:release()
    local outcomes: {{attempt_id: string, ok: boolean, code: string?}} = {}
    local watched: {string} = {}
    for index, attempt in ipairs(live) do
        local result: Reply
        local owner = window_owners[attempt.attempt_id]
        local session = window_sessions[attempt.attempt_id]
        local present: boolean? = owner ~= nil
        if owner and attempt.execution_state ~= "intended" and (attempt.execution_state ~= "exited" or session) then
            local row = recorded_row(attempt.attempt_id)
            if row then present = alive(row.runner_pid) else present = false end
        end
        if attempt.execution_state == "intended" then
            result = M.await_starter(attempt, {starter_pid = owner})
        elseif attempt.execution_state == "exited" or attempt.execution_state == "start_failed" then
            if owner and present then watched[#watched + 1] = owner end
            result = session and attempt.exit_source and present == false and report_window_exit(attempt, session) or succeed(attempt)
            local cleanup = M.cleanup_attempt(attempt, true)
            if result.ok then result = cleanup end
        elseif present == false or attempt.exit_source then
            result = M.reconcile_attempt(attempt)
            local reconciled = result.ok and bounds.object(result.value) or nil
            if reconciled and reconciled.execution_state == "exited" then
                local db_after = store.open()
                local settled = db_after and store.attempt(db_after, attempt.attempt_id) or nil
                if db_after then db_after:release() end
                if settled then
                    if session and present == false then result = report_window_exit(settled, session) end
                    if owner and present then watched[#watched + 1] = owner end
                    local cleanup = M.cleanup_attempt(settled, true)
                    if result.ok then result = cleanup end
                end
            end
        else
            local enforcement = M.supervise_grants(attempt)
            if enforcement and enforcement.error and enforcement.error.code == "STORAGE" then return enforcement end
            result = enforcement or transition(attempt.attempt_id, {change = "note",
                evidence = {kind = "reconcile.supervised", detail = "resource grants checked; child lifecycle belongs to its runtime owner"}})
            if owner then watched[#watched + 1] = owner end
        end
        outcomes[index] = {attempt_id = attempt.attempt_id, ok = result.ok, code = result.error and result.error.code or nil}
    end
    return succeed({reconciled = #live, outcomes = outcomes, window_owners = watched})
end

local function completion_observed(attempt: types.Attempt, row: store.Row): (boolean, string)
    if attempt.exit_source == "runner" or attempt.exit_source == "terminal" then
        return true, "exit observed by the runtime handle"
    end
    if attempt.exit_source == "person" then return true, "the person cleared it" end
    local proof, detail, unobservable = M.exit_proof(row)
    if proof and detail then return true, detail end
    return false, unproven_detail("runtime exit not observed", unobservable)
end
-- deliver_stop repeats a recorded stop to the runner as it was asked for; the
-- runner acts on it once.
function M.deliver_stop(attempt: types.Attempt, row: store.Row)
    local runner = bounds.id(row.runner_pid)
    if not runner then return end
    local request = store.spec(row)
    process.send(runner, protocol.TOPIC_CONTROL, {command = "stop", control_token = row.control_token, mode = row.stop_mode == "forced" and "forced" or "cooperative",
        grace_ms = request and request.timeouts.stop_grace_ms or types.DEFAULT_STOP_GRACE_MS})
end
-- A live attempt whose grant does not resolve, or whose recorded request
-- cannot be decoded so its grants cannot be verified, is stopped; enforcement
-- stays pending until the exit is proven.
function M.supervise_grants(attempt: types.Attempt): Reply?
    local db, open_error = store.open()
    if not db then return fail("STORAGE", open_error or "open placement store") end
    local row = store.row(db, attempt.attempt_id)
    db:release()
    if not row then return fail("STORAGE", "live attempt " .. attempt.attempt_id .. " has no recorded row") end
    -- A stop was already recorded, by whoever asked or by a revoked grant:
    -- what remains is to tell the process that owns the child.
    if attempt.execution_state == "stopping" then M.deliver_stop(attempt, row); return nil end
    local kind, detail: string? = "request.unreadable", nil
    local request, request_error = store.spec(row)
    if request then
        local refused, subject = M.check_grants(row, request)
        if not refused then return nil end
        kind, detail = tostring(subject) .. ".revoked", tostring(refused.error and refused.error.code) .. ": " .. tostring(refused.error and refused.error.message) .. "; stopping, enforcement pending"
    else
        logger:error("Placement attempt request is unreadable; stopping the attempt", {attempt_id = attempt.attempt_id, cause = tostring(request_error)})
        detail = tostring(request_error) .. "; grants cannot be verified, stopping"
    end
    local noted = transition(attempt.attempt_id, {change = "note", evidence = {kind = kind, detail = detail}})
    if not noted.ok then return noted end
    return M.stop_attempt(attempt, "cooperative")
end
-- Cleanup follows the runtime owner's completion record.
function M.cleanup(value: unknown): Reply
    local id, invalid = named(value)
    if not id then return invalid end
    local attempt, denied = load(id)
    if not attempt then return assert(denied) end
    return M.cleanup_attempt(attempt)
end
function M.cleanup_attempt(attempt: types.Attempt, preparers_only: boolean?): Reply
    if attempt.cleanup_state == "complete" then return succeed(attempt) end
    if attempt.execution_state ~= "start_failed" and not transitions.may_clean(attempt.execution_state) then return fail("CONFLICT", "cleanup needs a proven exit; execution is " .. attempt.execution_state) end
    local row, row_error = recorded_row(attempt.attempt_id)
    if row_error then return fail("STORAGE", row_error) end
    if not row then return fail("STORAGE", "attempt is not recorded") end
    local proven, why = completion_observed(attempt, row)
    -- A start that ended before any child was asked for left nothing running.
    if not proven and row.spawn == "none" and row.pid == nil and row.pgid == nil then
        proven, why = true, "no child was created"
    end
    if not proven then
        -- A refusal is durable evidence: a continuation that waits on this
        -- cleanup reads its reason from the previous attempt's ledger.
        local message = "cleanup requires runtime completion: " .. why
        local noted = transition(attempt.attempt_id, {change = "note", evidence = {kind = "cleanup.refused", detail = message}})
        if not noted.ok then return noted end
        return fail("CONFLICT", message)
    end
    if row.trust_json ~= nil then
        local db, open_error = store.open()
        if not db then return fail("STORAGE", open_error or "open placement store") end
        local trust_error = trust_lifetime.clear(db, attempt.attempt_id)
        db:release()
        if trust_error then return fail("UNAVAILABLE", "folder trust not removed: " .. trust_error) end
    end
    local preparers_ok, preparers_err = workdir_preparers.cleanup(attempt)
    if preparers_only then
        if not preparers_ok then return fail("UNAVAILABLE", preparers_err or "workdir cleanup failed") end
        return transition(attempt.attempt_id, {change = "note", evidence = {kind = "workdir_preparers.settled", detail = "all planned preparers cleaned or retained"}})
    end
    local home_key = row.home_key
    local remove_error: string? = nil
    if type(home_key) == "string" and home_key ~= "" then remove_error = homes.remove_attempt(home_key) end
    if not preparers_ok or remove_error then
        local message = preparers_err and remove_error and (preparers_err .. "; " .. remove_error) or preparers_err or remove_error or "workdir cleanup failed"
        local noted = transition(attempt.attempt_id, {change = "doubt_cleanup", evidence = {kind = "cleanup.failed", detail = message}})
        if not noted.ok then return noted end
        return fail("UNAVAILABLE", message)
    end
    return transition(attempt.attempt_id, {change = "clean", evidence = {kind = "cleanup.complete", detail = (home_key and "attempt home removed" or "no attempt home was created") .. "; " .. why}})
end
-- What this placement is: its measured capability, its interim authority
-- limits and its bounds. Roots are host policy, grants are correlation
-- data, and no credential broker exists yet.
function M.capabilities(): Reply
    local measured = capability.measure()
    local measurement = executable.capabilities()
    return succeed({capability = measured.capability, exit_observation = measured.exit_observation, stdin_close = measured.stdin_close, detail = measured.detail,
        executable_measurement = {streaming = measurement.streaming, read_only_volume = measurement.read_only_volume, detail = measurement.detail},
        revocation_enforcement = {mode = "stop_on_reconcile", reconcile_timeout_ms = M.RECONCILE_TIMEOUT_MS, stop_grace_ms = "per attempt", sweep_bound = M.SWEEP_BOUND},
        credential_broker = true, max_chunk_bytes = protocol.MAX_CHUNK_BYTES,
        gateway = {materialization = "placement_authorized_key", token_projection = "environment", takeover_grace_ms = protocol.TAKEOVER_GRACE_MS, seal_on = {"child_exit"}, revocation_on = {"refused_start", "carrier_loss_without_takeover", "reconcile_end", "carrier_close"},
            hook_events = {"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure", "Stop"}, shutdown_events_not_admitted = {"SessionEnd", "StopFailure"}},
        max_write_bytes = protocol.MAX_WRITE_BYTES, max_outstanding_chunks = protocol.MAX_OUTSTANDING_CHUNKS, max_spool_bytes = protocol.MAX_SPOOL_BYTES,
        max_evidence_page = store.MAX_EVIDENCE_PAGE, canonical = canonical.encode({capability = measured.capability})})
end
return M

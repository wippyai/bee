-- MIT. Supervision of native attempts, and what every placement does with one:
-- reading its row for its owner, proving and recording its end, stopping it,
-- and cleaning up after it. Every change is a transition with evidence.
local process = require("process")
local logger = require("logger")
local funcs = require("funcs")
local channel = require("channel")
local sql = require("sql")
local uuid = require("uuid")
local bounds = require("bounds")
local trust_lifetime = require("trust_lifetime")
local types = require("types")
local transitions = require("transitions")
local store = require("store")
local resources = require("resources")
local reasons = require("reasons")
local homes = require("homes")
local protocol = require("protocol")
local workdir_preparers = require("workdir_preparers")
local supervision = require("supervision")
local demand = require("demand")
local hostprocess = require("hostprocess")
local launch_environment = require("launch_environment")
local exec = require("exec")
local quote = require("quote")
local security = require("security")
local part_preparation = require("part_preparation")
local seam = require("seam")
local M = {}
type Reply = part_preparation.Reply
local fail = part_preparation.fail
local succeed = part_preparation.succeed
local decode_reply = part_preparation.decode_reply
local transition = part_preparation.transition
local actor = part_preparation.actor
M.actor = part_preparation.actor
M.transition = transition
M.configured_home = part_preparation.configured_home
M.check_grants = part_preparation.check_grants
M.authorize_materialization = part_preparation.authorize_materialization
M.record = part_preparation.record
M.RECONCILE_TIMEOUT_MS = 5000
M.SWEEP_BOUND = 64
-- How a start failure names a runner that ended before its child ran.
M.UNSTARTED = "the runner ended before it started the agent"
M.host_boot = store.host_boot
local function owned(attempt: types.Attempt): Reply?
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    if caller ~= attempt.owner_id then return fail("FORBIDDEN", "the attempt belongs to another owner") end
    return nil
end
local function load(attempt_id: unknown, right: string?): (types.Attempt?, Reply?, store.Row?)
    local id = bounds.id(attempt_id)
    if not id then return nil, fail("INVALID", "attempt_id is not an identifier") end
    local db, open_error = store.open()
    if not db then return nil, fail("STORAGE", open_error or "open placement store") end
    local attempt, row, read_error = store.load(db, id)
    db:release()
    if read_error then return nil, fail("STORAGE", read_error) end
    if not attempt then return nil, fail("NOT_FOUND", "attempt is not recorded") end
    local denied = owned(attempt)
    if denied then return nil, denied end
    if right and not security.can(right, id) then return nil, fail("FORBIDDEN", "only the process that carries an agent may do this") end
    return attempt, nil, row
end
-- Requests that name only an attempt: {attempt_id}.
local function named(value: unknown): (string?, Reply?)
    local object = bounds.object(value)
    if not object then return nil, fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id"})
    if unknown_field then return nil, fail("INVALID", unknown_field) end
    local id = bounds.id(object.attempt_id)
    if not id then return nil, fail("INVALID", "attempt_id is not an identifier") end
    return id, nil
end
-- A read that fails says nothing about the attempt: whoever asked answers with
-- the failure.
local function recorded_row(attempt_id: string): (store.Row?, string?)
    local fault = seam.call("bee.placement.native.service.service.attempt_read", {attempt_id = attempt_id})
    if fault then return nil, tostring(fault) end
    local db, open_error = store.open()
    if not db then return nil, open_error end
    local row, row_error = store.row(db, attempt_id)
    db:release()
    return row, row_error
end
M.load = load
M.named = named
M.recorded_row = recorded_row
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
function M.leftovers(row: store.Row?): boolean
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
-- ask_gateway ends connections and says on the attempt what came of it.
local function ask_gateway(attempt_id: string, target: string, input: unknown, done: string, failed: string, why: string)
    local raw, call_error = funcs.call(target, input)
    local reply = not call_error and decode_reply(raw) or nil
    local ended = reply ~= nil and reply.ok
    local refused = reply and not reply.ok and reply.error.code or nil
    transition(attempt_id, {change = "note", evidence = {kind = "gateway." .. (ended and done or failed),
        detail = why .. (ended and "" or ": " .. tostring(call_error or refused or "invalid reply"))}})
end
-- end_binding revokes or seals the gateway binding a run was given.
function M.end_binding(attempt_id: string, how: "revoke" | "seal", binding: string, why: string)
    ask_gateway(attempt_id, how == "seal" and resources.GATEWAY_SEAL or resources.GATEWAY_REVOKE, {binding_id = binding},
        how == "seal" and "sealed" or "revoked", how .. "_failed", why .. "; binding " .. binding)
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
function M.settle_leftovers(attempt: types.Attempt, row: store.Row, mode: types.StopMode?): (Reply, string?)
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
    ask_gateway(attempt.attempt_id, resources.GATEWAY_REVOKE_ATTEMPT, {attempt_id = attempt.attempt_id, carrier_epoch = attempt.attachment_generation},
        "revoked", "revoke_failed", why .. "; bindings through carrier epoch " .. tostring(attempt.attachment_generation))
end
-- stop_attempt is the owner-independent core shared with supervision.
function M.stop_attempt(attempt: types.Attempt, mode: types.StopMode): Reply
    if attempt.execution_state == "intended" then
        -- A run claims the attempt before it writes a file or creates a
        -- child. Winning against that claim proves there is nothing to signal
        -- or remove and releases the retained session atomically.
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
    local row, row_error = recorded_row(attempt.attempt_id)
    if not row then return fail("STORAGE", row_error or "attempt is not recorded") end
    if M.leftovers(row) then return (M.settle_leftovers(attempt, row, mode)) end
    local runner = row.runner_pid
    local request = store.spec(row)
    local grace = request and request.timeouts.stop_grace_ms or types.DEFAULT_STOP_GRACE_MS
    if type(runner) == "string" and runner ~= "" then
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
        if attempt.execution_state == "starting" and row.pid == nil then
            -- The durable stop is also checked by the runner before launch.
            return transition(attempt.attempt_id, {change = "note", evidence = {kind = "stop.delivery_failed", detail = tostring(send_error) .. "; durable stop remains requested during startup"}})
        end
    end
    local proof, detail, unobservable = M.exit_proof(row)
    if proof and detail then return proven_exit(attempt, proof, detail) end
    return transition(attempt.attempt_id, {change = "lose", evidence = {kind = "stop.unproven",
        detail = unproven_detail("runtime process owner unavailable; no recoverable native handle", unobservable)}})

end
-- ask_runner puts one probed question to the attempt's runner and waits until
-- answered accepts a reply, or says why none came. A runner that ended may
-- have answered before it did.
function M.ask_runner(row: store.Row, attempt: types.Attempt, command: string, topic: string, answered: (string, unknown, protocol.StatusProbe) -> boolean): string?
    local runner = bounds.id(row.runner_pid)
    local probe = uuid.v4()
    if not runner or not probe then return "no runner supervises the attempt" end
    local expected: protocol.StatusProbe = {runner = runner, attempt_id = attempt.attempt_id, generation = attempt.attachment_generation, probe = probe}
    local replies = assert(process.listen(topic, {message = true}))
    local events = assert(process.events())
    local failure: string? = nil
    local ended: string? = nil
    local monitored, monitor_error = process.monitor(runner)
    if not monitored then failure = "its runner is gone: " .. tostring(monitor_error)
    elseif not process.send(runner, protocol.TOPIC_CONTROL, {command = command, control_token = row.control_token, attempt_id = attempt.attempt_id, probe = probe}) then
        failure = "its runner is gone"
    end
    while not failure do
        local selected
        if ended then selected = channel.select({replies:case_receive(), default = true})
        else selected = channel.select({replies:case_receive(), events:case_receive()}) end
        if selected.default or not selected.ok then failure = ended or "the question was interrupted"
        elseif selected.channel == replies then
            if answered(tostring(selected.value:from()), selected.value:payload():data(), expected) then break end
        elseif selected.value.kind == process.event.CANCEL then failure = "the question was cancelled"
        elseif selected.value.kind == process.event.EXIT and tostring(selected.value.from) == runner then
            ended = "its runner ended before it answered: " .. reasons.recorded(attempt.attempt_id, "process_end", selected.value.result)
        end
    end
    if monitored then process.unmonitor(runner) end
    process.unlisten(replies)
    return failure
end
-- A runner that answers a status request for this attempt is supervising it:
-- that proves supervision and reports what the runner observes, never that the
-- child runs or that its scope is gone.
local function runner_status(row: store.Row, attempt: types.Attempt): string?
    local detail: string? = nil
    M.ask_runner(row, attempt, "status", protocol.TOPIC_STATUS, function(sender: string, reply: unknown, expected: protocol.StatusProbe): boolean
        local status = protocol.status_reply_accepted(sender, reply, expected)
        if status then
            detail = "runner reports " .. status.execution .. ", generation " .. tostring(status.generation) .. ", eof " .. tostring(status.eof_seen) .. ", pending outputs " .. tostring(status.pending_outputs) .. ", remembered writes " .. tostring(status.remembered_writes)
        end
        return status ~= nil
    end)
    return detail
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
-- tell_carrier hints to the attempt's recipient that its state changed; the
-- recipient reads the row.
function M.tell_carrier(attempt_id: string)
    local row = recorded_row(attempt_id)
    local recipient = row and bounds.id(row.recipient)
    if row and recipient then process.send(recipient, protocol.TOPIC_STARTED, {attempt_id = attempt_id, generation = bounds.count(row.attachment_generation)}) end
end
-- wake_supervision asks the attempt's supervision owner to run. The Docker
-- owner is a permanent service woken directly; the native sweeper is woken
-- through the Hive supervisor. The attempt's state is durable and each owner
-- reads its backlog when it starts, so a wake it cannot take is recorded on the
-- attempt and served by that start.
function M.wake_supervision(db: sql.DB, attempt_id: string, kind: unknown): boolean
    seam.call("bee.placement.native.service.service.supervision_woken", {attempt_id = attempt_id})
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
-- settle_ended_start settles the start of a runner that ended while its
-- attempt was starting and asked for no child. Reconcile and the runner
-- service may both see that end; what belongs to the settlement is done by the
-- one that records it. ending is what that one saw of the runner's end.
local function settle_ended_start(attempt_id: string, kind: unknown, ending: string): store.Result
    seam.hold("bee.placement.native.service.service.unstarted_settling", {attempt_id = attempt_id})
    local db, open_error = store.open()
    if not db then return {ok = false, code = "STORAGE", message = open_error or "open placement store"} end
    local settled = store.end_start(db, attempt_id, M.UNSTARTED, {kind = "runner.exited", detail = ending})
    if settled.wrote then
        M.wake_supervision(db, attempt_id, kind)
        M.tell_carrier(attempt_id)
    end
    db:release()
    return settled
end
-- settle_unobserved settles an attempt nobody is left to report on: it proves
-- what ended, or records that nothing does. It asks no process anything, which
-- is what lets the sweep call it.
function M.settle_unobserved(attempt: types.Attempt): Reply
    if attempt.execution_state == "uncertain" then
        local proof, detail = M.exit_proof(recorded_row(attempt.attempt_id))
        if proof and detail then return proven_exit(attempt, proof, detail) end
    end
    if not transitions.live(attempt.execution_state) then return succeed(attempt) end
    local row, row_error = recorded_row(attempt.attempt_id)
    if not row then return fail("STORAGE", row_error or "attempt is not recorded") end
    -- What an ended agent left runs on until somebody asked it to stop, a
    -- grant it rested on ended, or it ends by itself.
    if M.leftovers(row) then return (M.settle_leftovers(attempt, row, row.stop_reason ~= nil and "forced" or nil)) end
    -- The process that claimed the attempt owns its outcome while it lives.
    -- Once it does not and no child was asked for, nothing started, whether or
    -- not the start was asked to stop meanwhile.
    local stopped = attempt.execution_state == "stopping"
    if (stopped or attempt.execution_state == "starting") and row.spawn == "none" and M.runner_present(row) == false then
        M.retire_gateway(attempt, "runtime owner ended before child creation")
        -- A stopped start ends as stopped and a runner's start fails. A
        -- window, and a start that names no runner, end with proof that
        -- nothing ran.
        if stopped or (row.is_window ~= 1 and bounds.id(row.runner_pid)) then
            local settled = settle_ended_start(attempt.attempt_id, row.placement_kind, "the runtime reports the runner gone")
            if not settled.ok then return fail(settled.code or "STORAGE", settled.message or "record failed start") end
            local db, open_error = store.open()
            if not db then return fail("STORAGE", open_error or "open placement store") end
            local current, read_error = store.attempt(db, attempt.attempt_id)
            db:release()
            return current and succeed(current) or fail("STORAGE", read_error or "attempt is not recorded")
        end
        return transition(attempt.attempt_id, {change = "prove", evidence = {kind = "child.not_started", detail = "runtime monitor reports owner absent; no child was asked for"}})
    end
    local proof, proven, unobservable = M.exit_proof(row)
    if proof and proven then return proven_exit(attempt, proof, proven) end
    M.retire_gateway(attempt, "runtime owner unavailable")
    return transition(attempt.attempt_id, {change = "lose", evidence = {kind = "reconcile.unobserved",
        detail = unproven_detail("runtime owner unavailable; native handle recovery is unsupported", unobservable)}})
end
-- reconcile_attempt is the owner's own question: it asks a live runner what it
-- observes, and waits for the answer or the runner's end.
function M.reconcile_attempt(attempt: types.Attempt): Reply
    if transitions.live(attempt.execution_state) then
        local row, row_error = recorded_row(attempt.attempt_id)
        if not row then return fail("STORAGE", row_error or "attempt is not recorded") end
        if not M.leftovers(row) then
            local detail: string? = nil
            -- A starting runner answers once its child runs; its presence
            -- supervises the start.
            if attempt.execution_state == "starting" and M.runner_present(row) then detail = "the start belongs to its runner"
            else detail = runner_status(row, attempt) end
            if detail then
                local enforcement = M.supervise_grants(attempt)
                if enforcement then return enforcement end
                return transition(attempt.attempt_id, {change = "note", evidence = {kind = "reconcile.supervised", detail = detail}})
            end
        end
    end
    return M.settle_unobserved(attempt)
end
-- runners names the attempts that run under a runner of their own.
function M.runners(): {[string]: string}
    local db, problem = store.open()
    if not db then error(problem or "open placement store") end
    local rows, read_error = db:query("SELECT attempt_id, runner_pid FROM bee_attempts WHERE runner_pid IS NOT NULL AND is_window = 0 AND execution_state NOT IN " .. transitions.ENDED)
    db:release()
    if not rows then error("read runners: " .. tostring(read_error)) end
    local found: {[string]: string} = {}
    for _, row in ipairs(rows) do found[tostring(row.runner_pid)] = tostring(row.attempt_id) end
    return found
end
-- runner_ended settles what a runner that ended still held: a start that asked
-- for no child failed; a child it left is lost until something proves its end.
-- ended is the runner's EXIT result, of which the record keeps the kind.
function M.runner_ended(attempt_id: string, runner: string, ended: unknown, cancelled: boolean?)
    local cause = reasons.recorded(attempt_id, "process_end", ended, cancelled)
    local db, open_error = store.open()
    if not db then logger:error("A runner's end was not recorded", {attempt_id = attempt_id, cause = tostring(open_error)}); return end
    local row = store.row(db, attempt_id)
    if row and row.runner_pid == runner then
        local state, asked = row.execution_state, row.spawn ~= "none"
        if state == "starting" and not asked then
            db:release()
            local unstarted = settle_ended_start(attempt_id, row.placement_kind, cause)
            if not unstarted.ok then
                logger:error("A runner's end was not recorded", {attempt_id = attempt_id, cause = tostring(unstarted.message)})
                local woken, open_failure = store.open()
                if not woken then logger:error("Supervision was not woken", {attempt_id = attempt_id, cause = tostring(open_failure)}); return end
                M.wake_supervision(woken, attempt_id, row.placement_kind)
                woken:release()
            end
            return
        end
        seam.hold("bee.placement.native.service.service.lost_settling", {attempt_id = attempt_id})
        local settled: store.Result? = nil
        if state == "starting" or (state == "stopping" and not asked) then
            -- A native child that was asked for may exist, so this start is
            -- not recorded as one that ran none.
            local reason = asked and row.placement_kind ~= "docker" and "the runner ended" or M.UNSTARTED
            settled = store.fail_start(db, attempt_id, reason .. ": " .. cause)
        elseif (state == "running" or state == "stopping") and not M.leftovers(row) then
            settled = store.lose_unended(db, attempt_id, {kind = "runner.exited", detail = "the runner ended without its child's result: " .. cause})
        end
        -- The attempt names its runner until what it held is recorded; a
        -- settlement that ends a stopped start names it no more.
        if settled and not settled.ok then
            logger:error("A runner's end was not recorded", {attempt_id = attempt_id, cause = tostring(settled.message)})
        elseif not settled or (settled.attempt and settled.attempt.runner) then
            local released = store.transition(db, attempt_id, {change = "release", evidence = {kind = "runner.exited", detail = cause}})
            if not released.ok then logger:error("A runner was not released", {attempt_id = attempt_id, cause = tostring(released.message)}) end
        end
        M.wake_supervision(db, attempt_id, row.placement_kind)
    end
    db:release()
    -- Whoever records a failed start tells the carrier then.
    if not (row and row.execution_state == "start_failed") then M.tell_carrier(attempt_id) end
end
-- sweep: placement's own supervision reconciles every live attempt, which
-- bounds how long revoked authority stays in use.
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
    -- An attempt's runner, window or starter owns its outcome while it lives.
    -- The pass asks a live owner nothing, so one that cannot answer holds up
    -- no other attempt: it enforces grants, reports the owners it watches and
    -- proves the outcome once an owner is gone.
    local owners: {[string]: string} = {}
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
        if attempt.execution_state == "intended" then owners[attempt_id] = bounds.id(row.starter_pid)
        else
            owners[attempt_id] = bounds.id(row.runner_pid)
            local session = attempt.session_ref
            if row.is_window == 1 and row.exit_reported == 0 and session and session:match("^bs:") then window_sessions[attempt_id] = session end
        end
    end
    db:release()
    local outcomes: {{attempt_id: string, ok: boolean, code: string?}} = {}
    local unread: string? = nil
    local watched: {string} = {}
    for index, attempt in ipairs(live) do
        local result: Reply
        local owner = owners[attempt.attempt_id]
        local session = window_sessions[attempt.attempt_id]
        local present: boolean? = owner ~= nil
        local read_failure: string? = nil
        if owner and attempt.execution_state ~= "intended" and (attempt.execution_state ~= "exited" or session) then
            local row, row_error = recorded_row(attempt.attempt_id)
            if row_error then read_failure = row_error
            elseif row then present = alive(row.runner_pid) else present = false end
        end
        if read_failure then
            result = fail("STORAGE", read_failure)
        elseif attempt.execution_state == "intended" then
            result = M.await_starter(attempt, {starter_pid = owner})
        elseif types.ended(attempt.execution_state) then
            if owner and present then watched[#watched + 1] = owner end
            result = session and attempt.exit_source and present == false and report_window_exit(attempt, session) or succeed(attempt)
            local cleanup = M.cleanup_attempt(attempt, true)
            if result.ok then result = cleanup end
        elseif present == false or attempt.exit_source then
            result = M.settle_unobserved(attempt)
            local reconciled = result.ok and bounds.object(result.value) or nil
            if reconciled and (reconciled.execution_state == "exited" or reconciled.execution_state == "start_failed") then
                local db_after = store.open()
                local settled = db_after and store.attempt(db_after, attempt.attempt_id) or nil
                if db_after then db_after:release() end
                if settled then
                    if session and present == false and settled.execution_state == "exited" then result = report_window_exit(settled, session) end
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
        if result.error and result.error.code == "STORAGE" then unread = result.error.message end
        outcomes[index] = {attempt_id = attempt.attempt_id, ok = result.ok, code = result.error and result.error.code or nil}
    end
    -- The pass served every attempt it could read; the worker runs it again
    -- for the rest.
    if unread then return fail("STORAGE", unread) end
    return succeed({reconciled = #live, outcomes = outcomes, owners = watched})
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
-- clean removes what a proven end leaves: the folder trust it wrote, its
-- preparers and, unless only those are asked for, its own home.
function M.clean(attempt: types.Attempt, row: store.Row, why: string, preparers_only: boolean): Reply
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
    return M.clean(attempt, row, why, preparers_only == true)
end
return M

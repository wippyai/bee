-- MIT. Test support: a hosted runner process claims an intended attempt and
-- materializes its configuration, so placement supervision observes a present
-- runner exactly as it does for a production runner. The test process keeps
-- the store assertions; the runner only owns the claim and prepare.
local process = require("process")
local channel = require("channel")
local security = require("security")
local time = require("time")
local store = require("store")
local materialization = require("materialization")
local observe = require("observe")
local types = require("types")
local bounds = require("bounds")
local service = require("service")
local M = {}
local CLAIMED = "bee.test.runner.claimed"
local PREPARED = "bee.test.runner.prepared"
local GO = "bee.test.runner.go"
local TIMEOUT = "30s"

type Job = {attempt_id: string, generation: integer, request: types.Spec, reply_to: string,
    claim_as: string?, inject_binding_failure: string?}
type Runner = {pid: string, attempt_id: string}
-- The prepared configuration the runner reports, decoded at the boundary.
type Prepared = {environment: {[string]: string}, working_directory: string, arguments: {string}, home_path: string}
type Outcome = {prepared: Prepared?, error: string?, observed: {[string]: unknown}}

local function stay(events: Channel<process.Event>)
    while true do
        local event = events:receive()
        if not event or event.kind == process.event.CANCEL then return end
    end
end

-- Process entry: claim, wait for the test's go, prepare, then stay present
-- until the test releases the runner.
function M.main(job: Job)
    local events = assert(process.events())
    local go = assert(process.listen(GO, {message = true}))
    local db = assert(store.open())
    local claimed = store.transition(db, job.attempt_id, {by = "supervision", expected_execution = "intended", execution = "starting",
        fields = {runner_pid = job.claim_as or process.pid()}, evidence = {kind = "test.claimed", detail = "hosted materialization runner"}})
    process.send(job.reply_to, CLAIMED, {attempt_id = job.attempt_id, ok = claimed.ok, message = claimed.message})
    if not claimed.ok then db:release(); stay(events); return end
    local selected = channel.select({go:case_receive(), events:case_receive()})
    process.unlisten(go)
    if selected.channel ~= go then db:release(); return end
    local failure = job.inject_binding_failure
    if failure then
        store.bind_session_file = function(_db: unknown, _owner: string, _session: string, _path: string, _digest: string): string?
            return failure
        end
    end
    local prepared, prepare_error = materialization.prepare(db, job.request, job.attempt_id, job.generation)
    db:release()
    process.send(job.reply_to, PREPARED, {attempt_id = job.attempt_id, prepared = prepared, error = prepare_error, observed = observe.snapshot()})
    stay(events)
end

local function await(replies: Channel<process.Message>, topic: string, attempt_id: string): {[string]: unknown}
    local deadline = time.after(TIMEOUT)
    local found: {[string]: unknown}? = nil
    while not found do
        local selected = channel.select({replies:case_receive(), deadline:case_receive()})
        if selected.channel == deadline then process.unlisten(replies); error("materialization runner did not answer " .. topic) end
        local data = selected.value:payload():data()
        local object = bounds.object(data)
        if object and object.attempt_id == attempt_id then found = object end
    end
    process.unlisten(replies)
    return assert(found)
end

-- Spawns the runner entry under the caller's scope and returns once the
-- attempt is claimed. claim_as records another runner identity instead.
function M.claim(entry: string, request: types.Spec, generation: integer, claim_as: string?, inject_binding_failure: string?): Runner
    local replies = assert(process.listen(CLAIMED, {message = true}))
    local pid, spawn_error = process.with_options({}):with_scope(assert(security.scope())):spawn(entry, "bee:workers",
        {attempt_id = request.attempt_id, generation = generation, request = request, reply_to = tostring(process.pid()),
            claim_as = claim_as, inject_binding_failure = inject_binding_failure})
    if not pid then process.unlisten(replies); error("spawn materialization runner: " .. tostring(spawn_error)) end
    local claimed = await(replies, CLAIMED, request.attempt_id)
    if claimed.ok ~= true then error("runner claim refused: " .. tostring(claimed.message)) end
    return {pid = tostring(pid), attempt_id = request.attempt_id}
end

local function decode_prepared(raw: unknown): Prepared?
    local object = bounds.object(raw)
    local environment_raw = object and bounds.object(object.environment)
    local arguments_raw = object and bounds.array(object.arguments, 256)
    if not object or not environment_raw or not arguments_raw then return nil end
    local working_directory, home_path = object.working_directory, object.home_path
    if type(working_directory) ~= "string" or type(home_path) ~= "string" then return nil end
    local environment: {[string]: string} = {}
    for name, value in pairs(environment_raw) do
        if type(value) ~= "string" then return nil end
        environment[name] = value
    end
    local arguments: {string} = {}
    for index, value in ipairs(arguments_raw) do
        if type(value) ~= "string" then return nil end
        arguments[index] = value
    end
    return {environment = environment, working_directory = working_directory, arguments = arguments, home_path = home_path}
end

-- Runs the claimed runner's prepare and returns its outcome.
function M.prepare(runner: Runner): Outcome
    local replies = assert(process.listen(PREPARED, {message = true}))
    assert(process.send(runner.pid, GO, {attempt_id = runner.attempt_id}))
    local reply = await(replies, PREPARED, runner.attempt_id)
    local prepared = reply.prepared
    local failure = reply.error
    local observed = reply.observed
    return {prepared = decode_prepared(prepared), error = type(failure) == "string" and failure or nil,
        observed = bounds.object(observed) or {}}
end

function M.release(runner: Runner)
    local exits = assert(process.events())
    assert(process.monitor(runner.pid))
    assert(process.terminate(runner.pid))
    while true do
        local event = assert((exits:receive()))
        if event.kind == process.event.EXIT and tostring(event.from) == runner.pid then break end
    end
    process.unmonitor(runner.pid)
    local db = assert(store.open())
    local attempt = assert(store.attempt(db, runner.attempt_id))
    local reconciled = service.reconcile_attempt(attempt)
    assert(reconciled.ok, reconciled.error and reconciled.error.message)
    service.wake_supervision(db, runner.attempt_id, "native")
    db:release()
end

return M

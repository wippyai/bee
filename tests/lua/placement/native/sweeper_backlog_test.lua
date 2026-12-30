-- SPDX-License-Identifier: MIT
-- The sweeper follows its backlog through what is committed: each case changes an
-- attempt's row and wakes nobody itself.
local test = require("test")
local process = require("process")
local time = require("time")
local store = require("store")
local arrange = require("arrange")
local demand = require("demand")
local resources = require("resources")
local spec_codec = require("spec")
local spec_fixture = require("spec_fixture")
local await = require("await")
local launch_environment = require("launch_environment")
local owner_observer = require("owner_observer")
local SERVICE = "bee.placement.native.service:sweeper_service"
local OWNER = "bee.test.sweeper-backlog"
local counter = 0

local function intend(): string
    counter = counter + 1
    local id = "backlog-" .. tostring(time.now():unix_nano()) .. "-" .. tostring(counter)
    local launch = spec_fixture.spec({idempotency_key = id, owner_id = OWNER, owner_incarnation = 1,
        action_id = id, attempt_id = id, binding_ref = "bee.tests.placement.native:fixture_agent_binding",
        policy_ref = "bee.tests.placement.native:test_launch_policy_without_provider", profile_id = "batch",
        binding_digest = string.rep("a", 64), profile_digest = string.rep("a", 64),
        launch = {executable = "sh", argv = {"-c"}, environment = {}, working_directory_ref = "project", readiness = "none"},
        resources = {{name = "project", root_ref = "bee.env:workspace_root", subpath = "placement-project", access = "write", purpose = "project"}},
        environment = {}, required_cleanup = "direct_process", required_exit_observation = "eof_gated"})
    launch.delivery = {arguments = {}, files = {}}
    assert(not launch_environment.record_folders(launch))
    local db = assert(store.open())
    assert(arrange.intend(db, launch, assert(spec_codec.digest(launch)),
        {kind = "native", capability = "direct_process", exit_observation = "eof_gated"}).ok)
    db:release()
    return id
end

local function put(id: string, state: arrange.State)
    local db = assert(store.open())
    local changed = arrange.put(db, id, state)
    db:release()
    assert(changed.ok, changed.message)
end

local function retire(id: string)
    put(id, {execution = "exited", cleanup = "complete", fields = {exit_reported = 1},
        evidence = {kind = "test.retired", detail = "the case ends its own attempt"}})
end

local function recorded(id: string, kind: string): boolean
    local db = assert(store.open())
    local page = assert(store.evidence(db, id, 0, 64))
    db:release()
    for _, line in ipairs(page.evidence) do
        if line.kind == kind then return true end
    end
    return false
end

-- An attempt with a live runner, which the woken sweeper supervises and watches.
local function supervised(): (string, string)
    local id = intend()
    local ready = assert(process.listen("bee.test.outcome.claimed", {message = true}))
    local runner = tostring(assert(process.spawn_monitored("bee.tests.placement.native:claimed_runner", "bee:workers", id, process.pid())))
    assert((ready:receive()))
    process.unlisten(ready)
    put(id, {execution = "running", evidence = {kind = "child.started", detail = "the case runs it"}})
    assert(demand.wake(resources.SWEEPER))
    test.is_true(await.until_changed({"bee_attempts"}, function() return recorded(id, "reconcile.supervised") end, 10000),
        "the sweeper does not supervise the attempt")
    return id, runner
end

local function stop(runner: string)
    local events = assert(process.events())
    assert(process.terminate(runner))
    while true do
        local event = assert((events:receive()))
        assert(event.kind ~= process.event.CANCEL, "case cancelled")
        if event.kind == process.event.EXIT and tostring(event.from) == runner then return end
    end
end

-- Returns once the sweeper has finished a pass and waits for its next event.
local function idle()
    local observed = assert(process.listen("bee.test.worker.observed", {message = true}))
    assert(process.registry.register("bee.test.worker.observer." .. resources.SWEEPER))
    assert(demand.wake(resources.SWEEPER))
    local passing = false
    while true do
        local message = assert((observed:receive()))
        local value = message:payload():data() :: {event: string}
        if value.event == "pass" then passing = true elseif passing then break end
    end
    process.registry.unregister("bee.test.worker.observer." .. resources.SWEEPER)
    process.unlisten(observed)
end

local function define_tests()
    test.describe("The sweeper follows the commits to its backlog", function()
        test.it("goes quiet when the attempt it watches leaves the backlog", function()
            local id, runner = supervised()
            idle()
            retire(id)
            owner_observer.stopped(SERVICE, resources.SWEEPER)
            stop(runner)
        end)
    end)
end
return {run = test.run_cases(define_tests)}

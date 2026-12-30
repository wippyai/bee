-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local channel = require("channel")
local time = require("time")
local funcs = require("funcs")
local security = require("security")
local store = require("store")
local service = require("service")
local arrange = require("arrange")
local spec_codec = require("spec")
local spec_fixture = require("spec_fixture")
local principals = require("principals")
local decode = require("decode")
local protocol = require("protocol")
local bounds = require("bounds")
local await = require("await")
local sweeper_hold = require("sweeper_hold")
local shared_authority = require("shared_authority")
local registry = require("registry")
local events = require("events")
local json = require("json")
local sentinels = require("sentinels")
local agents = require("agents")
local launch_environment = require("launch_environment")
local logger = require("logger")
local sql = require("sql")
local reasons = require("reasons")
local person = require("person")
local ring_file = require("ring_file")
local OWNER = "bee.test.start-outcome"
local RUNNERS = "bee.placement.runners"
local SWEEPER = "bee.placement.sweeper"
local ENDED_UNSTARTED = "the runner ended before it started the agent"
local RAISED = ENDED_UNSTARTED .. ": it raised an unexpected error"
local FAILED_END = "it ended with an error"
local CANCELLED_END = "it was cancelled"
local COMMAND_UNSTARTED = "the executor could not start the command"
local TERMINAL_UNSTARTED = "the executor could not start the terminal"
local RAISED_ERROR = "it raised an unexpected error"
local UNKEPT_LOG = "Unexpected error text was not kept"
local CRASH = "fixture executor crashed while it prepared"
local counter = 0
local function intend(gateway: boolean?, environment: {[string]: string}?, title: string?): string
    counter = counter + 1
    local id = "outcome-" .. tostring(time.now():unix_nano()) .. "-" .. tostring(counter)
    local launch = spec_fixture.spec({idempotency_key = id, owner_id = OWNER, owner_incarnation = 1,
        action_id = id, attempt_id = id, binding_ref = "bee.tests.placement.native:fixture_agent_binding",
        policy_ref = "bee.tests.placement.native:test_launch_policy_without_provider", profile_id = "batch",
        binding_digest = string.rep("a", 64), profile_digest = string.rep("a", 64),
        launch = {executable = "sh", argv = {"-c"}, environment = {}, working_directory_ref = "project", readiness = "none"},
        resources = {{name = "project", root_ref = "bee.env:workspace_root", subpath = "placement-project", access = "write", purpose = "project"}},
        environment = {}, required_cleanup = "direct_process", required_exit_observation = "eof_gated"})
    launch.delivery = {arguments = {}, files = {}}
    launch.title = title or launch.title
    for name, value in pairs(environment or {}) do launch.environment[name] = value end
    if gateway then launch.gateway = {endpoint = "127.0.0.1:1", tools = {"thread_read"}, destination = "BEE_MCP_TOKEN", hooks = {}} end
    assert(not launch_environment.record_folders(launch))
    local db = assert(store.open())
    assert(arrange.intend(db, launch, assert(spec_codec.digest(launch)),
        {kind = "native", capability = "direct_process", exit_observation = "eof_gated"}).ok)
    assert(arrange.put(db, id, {fields = {recipient = process.pid(), attachment_generation = 1}, evidence = {kind = "test.attached", detail = "the case is the carrier"}}).ok)
    db:release()
    return id
end
local function read(id: string)
    local db = assert(store.open())
    local attempt = assert(store.attempt(db, id))
    local row = assert(store.row(db, id))
    local page = assert(store.evidence(db, id, 0, 64))
    db:release()
    local kinds: {[string]: integer} = {}
    for _, line in ipairs(page.evidence) do kinds[line.kind] = (kinds[line.kind] or 0) + 1 end
    return attempt, row, kinds
end
type Ending = {[string]: unknown}
local function await_exit(events: channel.Channel<process.Event>, pid: string): Ending
    while true do
        local event = assert((events:receive()))
        assert(event.kind ~= process.event.CANCEL, "case cancelled")
        if event.kind == process.event.EXIT and tostring(event.from) == pid then
            return bounds.object(event.result) or {}
        end
    end
    error("unreachable")
end
local function await_hint(told, id: string)
    local events = assert(process.events())
    while true do
        local selected = channel.select({told:case_receive(), events:case_receive()})
        assert(selected.ok, "the start hint channel closed")
        if selected.channel == events then
            assert(selected.value.kind ~= process.event.CANCEL, "case cancelled")
        else
            local hint = assert(bounds.object(selected.value:payload():data()))
            if hint.attempt_id == id then return end
        end
    end
    error("unreachable")
end
local function claimed(gateway: boolean?, environment: {[string]: string}?, title: string?): (string, string)
    local id = intend(gateway, environment, title)
    local ready = assert(process.listen("bee.test.outcome.claimed", {message = true}))
    local runner = tostring(assert(process.spawn_monitored("bee.tests.placement.native:claimed_runner", "bee:workers", id, process.pid())))
    assert((ready:receive()))
    process.unlisten(ready)
    return id, runner
end
local function raise(runner: string, cause: string): Ending
    local events = assert(process.events())
    assert(process.send(runner, "bee.test.outcome.raise", cause))
    return await_exit(events, runner)
end
local function kill(runner: string): Ending
    local events = assert(process.events())
    assert(process.terminate(runner))
    return await_exit(events, runner)
end
local function reconcile(id: string)
    local attempt = read(id)
    local reply = service.reconcile_attempt(attempt)
    test.is_true(reply.ok, reply.error and reply.error.message)
end
local function retire(id: string)
    local db = assert(store.open())
    assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
    db:release()
end
local function failed_once(id: string): string
    local attempt, _, kinds = read(id)
    test.eq(attempt.execution_state, "start_failed")
    test.eq(kinds["child.not_started"], 1)
    test.eq(kinds["child.start_failed"], 1)
    return assert(attempt.start_failure)
end
local function logged(logs, message: string, attempt_id: string): {[string]: unknown}?
    local marker = "start outcome log barrier " .. tostring(time.now():unix_nano())
    logger:info(marker)
    local found: {[string]: unknown}? = nil
    while true do
        local event = assert(bounds.object((logs:channel():receive())))
        local data = assert(bounds.object(event.data))
        local entry = assert(bounds.object(data.entry))
        if entry.message == marker then return found end
        if entry.message == message and assert(json.encode(data)):find(attempt_id, 1, true) then found = data end
    end
    error("unreachable")
end
local function carried(logs): integer
    local marker = "start outcome log barrier " .. tostring(time.now():unix_nano())
    logger:info(marker)
    local count = 0
    while true do
        local event = assert(bounds.object((logs:channel():receive())))
        if assert(bounds.object(assert(bounds.object(event.data)).entry)).message == marker then return count end
        if assert(json.encode(event.data)):find(sentinels.CREDENTIAL, 1, true) then count = count + 1 end
    end
    error("unreachable")
end
local WORKSPACE = string.rep("d", 32)
local ADMITTER = {"bee.tests.harness:carrier_client_policy", "bee.tests.harness:gateway_client_policy", "bee.harness.security:carrier_policy",
    "bee.threads.security:create", "bee.threads.security:observe", "bee.tests.support:gateway_manage_policy", "bee.tests.support:gateway_admit_policy"}
local function gateway_reply(target: string, request: unknown)
    local raw, problem = funcs.new():with_actor(principals.actor(OWNER, WORKSPACE)):with_scope(shared_authority.scope(ADMITTER)):call(target, request)
    assert(not problem, tostring(problem))
    return principals.reply(raw)
end
local function gateway_call(target: string, request: unknown): {[string]: unknown}
    local reply = gateway_reply(target, request)
    assert(reply.ok, target .. ": " .. tostring(reply.error and reply.error.message))
    return assert(bounds.object(reply.value))
end
local function bound(id: string): string
    local endpoint = assert(registry.get("bee.gateway.api:gateway_endpoint"))
    gateway_call("bee.gateway.binding:open", {address = tostring(assert(bounds.object(endpoint.data)).address)})
    local thread = gateway_call("bee.threads.binding:create", {thread_id = id .. "-thread", idempotency_key = id, title = "Start outcome"})
    local admitted = gateway_call("bee.gateway.binding:admit", {subject = OWNER, action_id = id, attempt_id = id,
        thread_id = thread.thread_id, owner_incarnation = 1, carrier_epoch = 1, workspace_id = WORKSPACE, ttl_ms = 600000, tools = {"thread_read"}, hooks = {}})
    return tostring(assert(bounds.object(admitted.binding)).binding_id)
end
local function revoked(binding_id: string): boolean
    local db = assert(store.open())
    local rows = assert(db:query("SELECT revoked_at FROM bee_gateway_bindings WHERE binding_id = ?", {binding_id}))
    db:release()
    return assert(rows[1]).revoked_at ~= nil
end
local function woken(wakes: channel.Channel<process.Message>, id: string): integer
    assert(process.send(process.pid(), "bee.test.woken", {barrier = true}))
    local count = 0
    while true do
        local data = assert(bounds.object(assert((wakes:receive())):payload():data()))
        if data.barrier then return count end
        if data.attempt_id == id then count = count + 1 end
    end
    error("unreachable")
end
local function detail(id: string, kind: string): string
    local db = assert(store.open())
    local page = assert(store.evidence(db, id, 0, 64))
    db:release()
    for _, line in ipairs(page.evidence) do
        if line.kind == kind then return line.detail end
    end
    error("no " .. kind .. " evidence")
end
local function observe(target: string, request: unknown, actor: string)
    local client = funcs.new():with_context({["bee.test.wake.controller"] = process.pid()}):with_actor(principals.actor(actor)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy"))}))
    local raw, problem = client:call(target, request)
    assert(not problem, tostring(problem))
    local reply = assert(bounds.object(raw))
    local fault = bounds.object(reply.error)
    test.is_true(reply.ok, tostring(fault and fault.message))
end
local function unrecorded(id: string)
    local db = assert(store.open())
    local row = assert(store.row(db, id))
    db:release()
    local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
    local seen: {string} = {tostring(row.start_failure), tostring(row.stop_reason)}
    for _, method in ipairs({"status", "evidence"}) do
        local raw, problem = client:call("bee.placement.native.binding:" .. method, {attempt_id = id})
        assert(not problem, tostring(problem))
        local reply = principals.reply(raw)
        assert(reply.ok, tostring(reply.error and reply.error.message))
        seen[#seen + 1] = assert(json.encode(reply.value))
    end
    local attempt = read(id)
    if attempt.execution_state == "start_failed" then
        local shown = assert(agents.placement_progress(attempt))
        seen[#seen + 1] = assert(shown.cause)
    end
    for _, text in ipairs(seen) do
        local part = sentinels.leaked(text)
        if part then error("an unexpected error's text is recorded: " .. part .. " in " .. text:sub(1, 400)) end
    end
end
local ORDERS = {reconcile_first = true, exit_first = false}
local function define_tests()
    test.describe("A start that ends before its child runs", function()
        test.it("is recorded by the runner that raises, which tells its carrier", function()
            local id = intend(false, {BEE_TEST_CLAIM_CONTROLLER = process.pid()})
            local held = assert(process.listen("bee.test.claim.held", {message = true}))
            local told = assert(process.listen(protocol.TOPIC_STARTED, {message = true}))
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.tests.placement.native:fixture_start_raising", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            local reply = principals.reply(raw)
            assert(reply.ok, tostring(reply.error and reply.error.message))
            local runner = assert(assert(decode.attempt(reply.value)).runner)
            assert((held:receive()))
            process.unlisten(held)
            assert(process.send(runner, "bee.test.claim.release", {}))
            local first = assert((told:receive()))
            process.unlisten(told)
            test.eq(tostring(first:from()), runner, "the runner tells its carrier itself")
            local hint = assert(bounds.object(first:payload():data()))
            test.eq(hint.attempt_id, id)
            test.eq(hint.generation, 1)
            local failure = failed_once(id)
            test.eq(failure, RAISED)
            test.is_true(await.until_changed({"bee_attempts"}, function()
                local _, row = read(id)
                return row.runner_pid == nil
            end, 20000), "the runner is not released after it ended")
            reconcile(id)
            test.eq(failed_once(id), failure)
        end)
        for name, reconcile_first in pairs(ORDERS) do
            test.it("classifies the end of a runner that raised: " .. name, function()
                local id, runner = claimed()
                local cause = "fixture runner raised " .. name
                local ended = raise(runner, cause)
                test.eq(tostring(ended.error), RAISED_ERROR)
                test.is_nil(sentinels.leaked(tostring(ended.error)))
                if reconcile_first then reconcile(id) end
                service.runner_ended(id, runner, ended)
                if not reconcile_first then reconcile(id) end
                test.eq(failed_once(id), RAISED)
            end)
            test.it("fails a start whose runner was killed: " .. name, function()
                local sweeper = sweeper_hold.hold()
                local id, runner = claimed(true)
                local binding = bound(id)
                local told = assert(process.listen(protocol.TOPIC_STARTED, {message = true}))
                local wakes = assert(process.listen("bee.test.woken", {message = true}))
                local killed = tostring(kill(runner).error)
                local ending = function() observe("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner, cause = killed}, RUNNERS) end
                local reconciling = function() observe("bee.tests.placement.native:fixture_sweep", {}, SWEEPER) end
                if reconcile_first then
                    reconciling(); ending()
                else
                    ending()
                    test.eq(failed_once(id), ENDED_UNSTARTED)
                    test.is_false(revoked(binding), "the runner service revokes nothing")
                    local checked = gateway_call("bee.gateway.binding:check", {binding_id = binding})
                    test.eq(checked.valid, false)
                    test.eq(checked.reason, "the attempt of this binding ended")
                    local refused = gateway_reply("bee.gateway.binding:authorize_materialization", {attempt_id = id, carrier_epoch = 1, binding_id = binding})
                    test.is_false(refused.ok == true)
                    test.eq(assert(refused.error).code, "DENIED")
                    reconciling()
                end
                sweeper_hold.release(sweeper)
                assert(process.send(process.pid(), protocol.TOPIC_STARTED, {barrier = true}))
                local hints: {{[string]: unknown}} = {}
                while true do
                    local data = assert(bounds.object(assert((told:receive())):payload():data()))
                    if data.barrier then break end
                    if data.attempt_id == id then hints[#hints + 1] = data end
                end
                process.unlisten(told)
                test.eq(woken(wakes, id), 1, "the settlement wakes supervision once")
                process.unlisten(wakes)
                test.eq(#hints, 1)
                test.eq(hints[1].generation, 1)
                test.eq(failed_once(id), ENDED_UNSTARTED)
                local _, row, kinds = read(id)
                test.is_nil(row.runner_pid)
                test.eq(kinds["runner.exited"], 1)
                test.is_nil(kinds["gateway.revoke_failed"])
                test.is_nil(kinds["child.unproven"])
                test.eq(detail(id, "child.start_failed"), ENDED_UNSTARTED)
                test.eq(detail(id, "runner.exited"), reconcile_first and "the runtime reports the runner gone" or FAILED_END)
                if reconcile_first then
                    test.eq(kinds["gateway.revoked"], 1)
                    test.is_true(revoked(binding), "reconcile retires the gateway binding")
                end
            end)
            test.it("records none of the text a killed runner's end carries: " .. name, function()
                local id, runner = claimed()
                kill(runner)
                if reconcile_first then reconcile(id) end
                service.runner_ended(id, runner, {error = sentinels.cause()})
                if not reconcile_first then reconcile(id) end
                test.eq(failed_once(id), ENDED_UNSTARTED)
                test.eq(detail(id, "runner.exited"), reconcile_first and "the runtime reports the runner gone" or FAILED_END)
                local _, row = read(id)
                test.is_nil(row.runner_pid)
                unrecorded(id)
            end)
            test.it("records none of the text a raising runner's end carries: " .. name, function()
                local id, runner = claimed()
                local ended = raise(runner, sentinels.cause())
                if reconcile_first then reconcile(id) end
                service.runner_ended(id, runner, ended)
                if not reconcile_first then reconcile(id) end
                test.eq(failed_once(id), RAISED)
                test.eq(detail(id, "child.start_failed"), RAISED)
                unrecorded(id)
            end)
        end
        for _, kind in ipairs({"native", "docker"}) do
            test.it("leaves a raise after a child was asked for to the placement's own rules: " .. kind, function()
                local sweeper = sweeper_hold.hold()
                local id, runner = claimed()
                local db = assert(store.open())
                assert(db:execute("UPDATE bee_attempts SET placement_kind = ?, spawn = 'intended' WHERE attempt_id = ?", {kind, id}))
                db:release()
                test.eq(tostring(raise(runner, "raised after the child was asked for").error), RAISED_ERROR)
                local attempt, row, kinds = read(id)
                test.eq(attempt.execution_state, "starting")
                test.is_nil(attempt.start_failure)
                test.eq(row.runner_pid, runner)
                test.is_nil(kinds["child.start_failed"])
                test.is_nil(kinds["child.unproven"])
                local restored = assert(store.open())
                assert(restored:execute("UPDATE bee_attempts SET placement_kind = 'native' WHERE attempt_id = ?", {id}))
                restored:release()
                service.runner_ended(id, runner, {error = sentinels.cause()})
                test.eq(read(id).execution_state, "uncertain")
                test.eq(detail(id, "child.unproven"), "the runner ended: " .. FAILED_END .. "; a child may exist")
                unrecorded(id)
                retire(id)
                sweeper_hold.release(sweeper)
            end)
        end
        test.it("settles and releases a killed runner together, or neither", function()
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed()
            kill(runner)
            local wakes = assert(process.listen("bee.test.woken", {message = true}))
            local db = assert(store.open())
            assert(db:execute("CREATE TRIGGER bee_test_refused_release BEFORE UPDATE ON bee_attempts WHEN NEW.runner_pid IS NULL AND OLD.runner_pid IS NOT NULL AND NEW.attempt_id = '"
                .. id .. "' BEGIN SELECT RAISE(ABORT, 'release refused by the case'); END"))
            observe("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner}, RUNNERS)
            assert(db:execute("DROP TRIGGER bee_test_refused_release"))
            db:release()
            local attempt, row, kinds = read(id)
            test.eq(attempt.execution_state, "starting")
            test.eq(row.runner_pid, runner)
            test.is_nil(kinds["child.not_started"])
            test.eq(woken(wakes, id), 1, "a settlement that failed is left to supervision")
            observe("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner}, RUNNERS)
            process.unlisten(wakes)
            test.eq(failed_once(id), ENDED_UNSTARTED)
            local _, released, settled = read(id)
            test.is_nil(released.runner_pid)
            test.eq(settled["runner.exited"], 1)
            sweeper_hold.release(sweeper)
        end)
        test.it("logs a release that is refused after a runner recorded its own failure", function()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local id, runner = claimed()
            local ended = raise(runner, "recorded by the runner")
            local db = assert(store.open())
            assert(db:execute("CREATE TRIGGER bee_test_refused_release BEFORE UPDATE ON bee_attempts WHEN NEW.runner_pid IS NULL AND OLD.runner_pid IS NOT NULL AND NEW.attempt_id = '"
                .. id .. "' BEGIN SELECT RAISE(ABORT, 'release refused by the case'); END"))
            service.runner_ended(id, runner, ended)
            assert(db:execute("DROP TRIGGER bee_test_refused_release"))
            db:release()
            local data = assert(logged(logs, "A runner was not released", id), "the refused release is not logged")
            logs:close()
            test.contains(assert(json.encode(data)), "release refused by the case")
            service.runner_ended(id, runner, ended)
            local _, row = read(id)
            test.is_nil(row.runner_pid)
        end)
        test.it("leaves a start another recorded first to the one that did", function()
            local id, runner = claimed(false, {BEE_TEST_RECORD_CONTROLLER = process.pid()})
            local held = assert(process.listen("bee.test.record.held", {message = true}))
            local told = assert(process.listen(protocol.TOPIC_STARTED, {message = true}))
            local exits = assert(process.events())
            assert(process.send(runner, "bee.test.outcome.raise", "raised while another records"))
            assert((held:receive()))
            local db = assert(store.open())
            assert(store.fail_start(db, id, "recorded by another").wrote)
            db:release()
            assert(process.send(runner, "bee.test.record.release", {}))
            await_exit(exits, runner)
            process.unlisten(held)
            assert(process.send(process.pid(), protocol.TOPIC_STARTED, {barrier = true}))
            local hints = 0
            while true do
                local data = assert(bounds.object(assert((told:receive())):payload():data()))
                if data.barrier then break end
                if data.attempt_id == id then hints = hints + 1 end
            end
            process.unlisten(told)
            test.eq(hints, 0, "the runner tells nothing about an outcome it did not record")
            test.eq(failed_once(id), "recorded by another")
        end)
        test.it("stores a text as written up to a character boundary within its limit", function()
            local id, runner = claimed()
            local exact = string.rep("a", 2046) .. "\t\n"
            local db = assert(store.open())
            assert(store.transition(db, id, {change = "note", evidence = {kind = "test.exact", detail = exact}}).ok)
            assert(store.transition(db, id, {change = "note", evidence = {kind = "test.over", detail = exact .. "b"}}).ok)
            assert(store.transition(db, id, {change = "stop", facts = {stop_mode = "forced"},
                evidence = {kind = "stop.requested", detail = "\n" .. string.rep("€", 2000)}}).ok)
            local row = assert(store.row(db, id))
            db:release()
            test.eq(detail(id, "test.exact"), exact)
            test.eq(detail(id, "test.over"), exact)
            test.eq(detail(id, "stop.requested"), "\n" .. string.rep("€", 682))
            test.eq(row.stop_reason, "stop.requested: \n" .. string.rep("€", 677))
            service.runner_ended(id, runner, kill(runner))
            local long, other = claimed()
            local failing = assert(store.open())
            assert(store.fail_start(failing, long, "c\n" .. string.rep("€", 2000)).ok)
            failing:release()
            test.eq(read(long).start_failure, "c\n" .. string.rep("€", 1364))
            test.eq(detail(long, "child.start_failed"), "c\n" .. string.rep("€", 682))
            service.runner_ended(long, other, kill(other))
        end)
        test.it("keeps the reason of a Docker start whose runner ended after it asked for a child", function()
            local id, runner = claimed()
            kill(runner)
            local db = assert(store.open())
            assert(db:execute("UPDATE bee_attempts SET placement_kind = 'docker', spawn = 'intended' WHERE attempt_id = ?", {id}))
            db:release()
            service.runner_ended(id, runner, {error = sentinels.cause()})
            local attempt, row, kinds = read(id)
            test.eq(attempt.execution_state, "start_failed")
            test.eq(attempt.start_failure, ENDED_UNSTARTED .. ": " .. FAILED_END)
            unrecorded(id)
            test.is_nil(row.runner_pid)
            test.eq(kinds["runner.exited"], 1)
        end)
        test.it("releases a stopped start once when its runner ends before asking for a child", function()
            local id, runner = claimed()
            local db = assert(store.open())
            assert(store.transition(db, id, {change = "stop", facts = {stop_mode = "forced"}, evidence = {kind = "stop.requested", detail = "by the case"}}).ok)
            db:release()
            kill(runner)
            service.runner_ended(id, runner, {error = sentinels.cause()})
            unrecorded(id)
            local attempt, row, kinds = read(id)
            test.eq(attempt.execution_state, "exited")
            test.is_true(attempt.start_cancelled)
            test.is_nil(row.runner_pid)
            test.eq(kinds["child.not_started"], 1)
            test.is_nil(kinds["runner.exited"])
        end)
        test.it("ends a runner with its own error when its failure cannot be written", function()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local id, runner = claimed()
            local db = assert(store.open())
            assert(db:execute("CREATE TRIGGER bee_test_refused_record BEFORE UPDATE ON bee_attempts WHEN NEW.execution_state = 'start_failed' AND NEW.attempt_id = '"
                .. id .. "' BEGIN SELECT RAISE(ABORT, 'refused by the case'); END"))
            local ran, ended = pcall(raise, runner, "the runner's own error")
            assert(db:execute("DROP TRIGGER bee_test_refused_record"))
            db:release()
            assert(ran, tostring(ended))
            local raised = tostring(ended.error)
            test.eq(raised, RAISED_ERROR)
            test.is_nil((raised:find("record failed start", 1, true)))
            test.is_nil((raised:find("refused by the case", 1, true)))
            local attempt, row = read(id)
            test.eq(attempt.execution_state, "starting")
            test.eq(row.runner_pid, runner)
            local data = assert(logged(logs, "A failed start was not recorded", id), "the refused write is not logged")
            logs:close()
            test.contains(assert(json.encode(data)), "refused by the case")
            service.runner_ended(id, runner, ended)
            test.eq(read(id).execution_state, "start_failed")
        end)
        test.it("settles once when two callers record the failure together", function()
            local id, runner = claimed()
            kill(runner)
            local results = channel.new(2)
            for _, caller in ipairs({"first", "second"}) do
                coroutine.spawn(function()
                    local db = assert(store.open())
                    local result = store.fail_start(db, id, caller .. " caller")
                    db:release()
                    results:send(result)
                end)
            end
            for _ = 1, 2 do
                local result = assert((results:receive()))
                test.is_true(result.ok, result.message)
                test.eq(assert(result.attempt).execution_state, "start_failed")
            end
            failed_once(id)
        end)
        test.it("settles once when both observers read the start before either writes", function()
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed()
            kill(runner)
            local told = assert(process.listen(protocol.TOPIC_STARTED, {message = true}))
            local held = assert(process.listen("bee.test.settle.held", {message = true}))
            local client = funcs.new():with_context({["bee.test.settle.controller"] = process.pid()}):with_actor(principals.actor(OWNER))
                :with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy"))}))
            local reconciling = assert(client:async("bee.tests.placement.native:fixture_reconcile", {attempt_id = id}))
            local ending = assert(client:async("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner}))
            local observers: {string} = {}
            for index = 1, 2 do
                local selected = channel.select({held:case_receive(), reconciling:response():case_receive(), ending:response():case_receive()})
                if selected.channel ~= held then
                    local future = selected.channel == reconciling:response() and reconciling or ending
                    local payload, problem = future:result()
                    error("an observer ended before it was held: " .. (future == reconciling and "reconcile " or "runner_ended ") .. "held " .. tostring(#observers) .. " " .. tostring(problem or assert(json.encode(assert(payload):data()))))
                end
                local message = selected.value
                local point = assert(bounds.object(message:payload():data()))
                test.eq(point.attempt_id, id)
                observers[index] = assert(bounds.id(point.observer))
            end
            test.neq(observers[1], observers[2])
            test.eq(read(id).execution_state, "starting", "both observers read a start nobody has written")
            for _, observer in ipairs(observers) do assert(process.send(observer, "bee.test.settle.release", {})) end
            for _, future in ipairs({reconciling, ending}) do
                assert(future:response():receive())
                local payload, problem = future:result()
                assert(not problem, tostring(problem))
                local reply = assert(bounds.object(assert(payload):data()))
                local fault = bounds.object(reply.error)
                test.is_true(reply.ok, tostring(fault and fault.message))
            end
            sweeper_hold.release(sweeper)
            assert(process.send(process.pid(), protocol.TOPIC_STARTED, {barrier = true}))
            local hints = 0
            while true do
                local message = assert((told:receive()))
                local data = assert(bounds.object(message:payload():data()))
                if data.barrier then break end
                if data.attempt_id == id then hints = hints + 1 end
            end
            process.unlisten(told)
            process.unlisten(held)
            test.eq(hints, 1, "the carrier is told once")
            local _, row, kinds = read(id)
            test.is_nil(row.runner_pid)
            test.eq(kinds["runner.exited"], 1)
            failed_once(id)
        end)
        test.it("serves every other attempt when the presence of a live runner cannot be read", function()
            local sweeper = sweeper_hold.hold()
            local silent, runner = claimed()
            local db = assert(store.open())
            assert(arrange.put(db, silent, {execution = "running", evidence = {kind = "child.started", detail = "the case runs it"}}).ok)
            local stops = assert(process.listen(protocol.TOPIC_CONTROL, {message = true}))
            local other = intend()
            assert(arrange.put(db, other, {execution = "stopping", fields = {runner_pid = process.pid(), control_token = other},
                evidence = {kind = "stop.requested", detail = "the case runs it"}}).ok)
            db:release()
            local client = funcs.new():with_context({["bee.test.read.fault"] = silent}):with_actor(principals.actor(SWEEPER))
                :with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy"))}))
            local pass = assert(client:async("bee.tests.placement.native:fixture_sweep", {}))
            local finished = channel.select({pass:response():case_receive(), time.after("10s"):case_receive()}).channel == pass:response()
            local served = false
            if finished then
                while not served do
                    local selected = channel.select({stops:case_receive(), time.after("5s"):case_receive()})
                    if selected.channel ~= stops then break end
                    served = assert(bounds.object(selected.value:payload():data())).control_token == other
                end
            end
            kill(runner)
            db = assert(store.open())
            for _, id in ipairs({silent, other}) do
                assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
            end
            db:release()
            process.unlisten(stops)
            sweeper_hold.release(sweeper)
            test.is_true(finished, "the pass waits for a live runner")
            test.is_true(served, "the other attempt's recorded stop is delivered")
            local payload, problem = pass:result()
            assert(not problem, tostring(problem))
            local reply = assert(bounds.object(assert(payload):data()))
            test.eq(assert(bounds.object(reply.error)).code, "STORAGE", "a pass that could not read an attempt is not a success")
        end)
        test.it("answers a stop with a storage failure and leaves the live runner's attempt when it cannot be read", function()
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed()
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "running", evidence = {kind = "child.started", detail = "the case runs it"}}).ok)
            db:release()
            local client = funcs.new():with_context({["bee.test.read.fault"] = id}):with_actor(principals.actor(OWNER))
                :with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy"))}))
            local raw, problem = client:call("bee.placement.native.binding:stop", {attempt_id = id})
            assert(not problem, tostring(problem))
            local reply = principals.reply(raw)
            local attempt, _, kinds = read(id)
            kill(runner)
            db = assert(store.open())
            assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
            db:release()
            sweeper_hold.release(sweeper)
            test.eq(attempt.execution_state, "running")
            test.is_nil(kinds["stop.unproven"])
            test.eq(assert(reply.error).code, "STORAGE")
        end)
        local EMPTY_GROUP = 2147480000
        local function swept() observe("bee.tests.placement.native:fixture_sweep", {}, SWEEPER) end
        local function runner_end(id: string, runner: string)
            observe("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner, cause = "killed"}, RUNNERS)
        end
        local function unusable(binding: string)
            test.eq(gateway_call("bee.gateway.binding:check", {binding_id = binding}).valid, false)
        end
        local function emptied(): (string, string, string)
            local id, runner = claimed(true)
            local binding = bound(id)
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "running", fields = {pid = EMPTY_GROUP, pgid = EMPTY_GROUP, boot_id = service.host_boot()},
                evidence = {kind = "child.started", detail = "the case runs it"}}).ok)
            db:release()
            return id, runner, binding
        end
        local function proven(id: string, binding: string)
            local attempt, row, kinds = read(id)
            test.eq(attempt.execution_state, "exited")
            test.eq(attempt.exit_source, "reconcile")
            test.is_nil(row.runner_pid)
            test.eq(kinds["group.ended"], 1)
            test.eq(kinds["gateway.revoked"], 1)
            test.not_nil(kinds["runner.exited"])
            test.is_nil(kinds["reconcile.unobserved"])
            test.is_true(revoked(binding))
            unusable(binding)
        end
        for name, sweep_first in pairs(ORDERS) do
            test.it("ends a stopped start whose runner ended before asking for a child: " .. name, function()
                local sweeper = sweeper_hold.hold()
                local id, runner = claimed(true)
                local binding = bound(id)
                local db = assert(store.open())
                assert(store.transition(db, id, {change = "stop", facts = {stop_mode = "forced"}, evidence = {kind = "stop.requested", detail = "by the case"}}).ok)
                db:release()
                kill(runner)
                if sweep_first then swept(); runner_end(id, runner) else runner_end(id, runner); swept() end
                sweeper_hold.release(sweeper)
                local attempt, row, kinds = read(id)
                test.eq(attempt.execution_state, "exited")
                test.is_true(attempt.start_cancelled)
                test.is_nil(attempt.start_failure)
                test.is_nil(row.runner_pid)
                test.eq(kinds["child.not_started"], 1)
                for _, kind in ipairs({"reconcile.unobserved", "child.unproven", "child.start_failed", "runner.exited"}) do
                    test.is_nil(kinds[kind], kind)
                end
                unusable(binding)
            end)
            test.it("proves the exit of a child whose group is empty when its runner ends: " .. name, function()
                local sweeper = sweeper_hold.hold()
                local id, runner, binding = emptied()
                kill(runner)
                if sweep_first then swept(); runner_end(id, runner) else runner_end(id, runner) end
                swept()
                sweeper_hold.release(sweeper)
                proven(id, binding)
            end)
        end
        test.it("releases a runner whose child the sweep proves while the runner's end is recorded", function()
            local sweeper = sweeper_hold.hold()
            local id, runner, binding = emptied()
            kill(runner)
            local held = assert(process.listen("bee.test.lost.held", {message = true}))
            local client = funcs.new():with_context({["bee.test.lost.controller"] = process.pid()}):with_actor(principals.actor(RUNNERS))
                :with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy"))}))
            local ending = assert(client:async("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner, cause = "killed"}))
            local message = assert((held:receive()))
            swept()
            assert(process.send(assert(bounds.id(assert(bounds.object(message:payload():data())).observer)), "bee.test.lost.release", {}))
            assert(ending:response():receive())
            local _, problem = ending:result()
            assert(not problem, tostring(problem))
            process.unlisten(held)
            sweeper_hold.release(sweeper)
            proven(id, binding)
        end)
        -- A window attempt in doubt whose session has not heard of its exit.
        local function unreported(): (string, string)
            local id, runner = emptied()
            kill(runner)
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "uncertain", fields = {is_window = 1, exit_reported = 0, session_ref = "bs:case:workspace:" .. id},
                evidence = {kind = "test.in_doubt", detail = "the case leaves the window's end unproven"}}).ok)
            db:release()
            return id, runner
        end
        for name, request in pairs({
            reconcile = {target = "bee.tests.placement.native:fixture_reconcile", actor = SWEEPER, policies = {"bee.tests.placement.native:client_test_policy"}},
            clear = {target = "bee.placement.native.binding:clear", actor = OWNER, policies = {"bee.tests.placement.native:client_test_policy", "bee.harness.security:attempt_clear_policy"}},
        }) do
            test.it("wakes supervision when a window's exit it has to report is recorded by " .. name, function()
                local sweeper = sweeper_hold.hold()
                local id = unreported()
                local wakes = assert(process.listen("bee.test.woken", {message = true}))
                local policies: {security.Policy} = {}
                for _, policy in ipairs(request.policies) do policies[#policies + 1] = assert(security.policy(policy)) end
                local client = funcs.new():with_context({["bee.test.wake.controller"] = process.pid()}):with_actor(principals.actor(request.actor))
                    :with_scope(security.new_scope(policies))
                local raw, problem = client:call(request.target, {attempt_id = id})
                assert(not problem, tostring(problem))
                local reply = principals.reply(raw)
                local count = woken(wakes, id)
                process.unlisten(wakes)
                local attempt = read(id)
                local db = assert(store.open())
                assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", fields = {exit_reported = 1},
                    evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
                db:release()
                sweeper_hold.release(sweeper)
                test.is_true(reply.ok, reply.error and reply.error.message)
                test.eq(attempt.execution_state, "exited")
                test.eq(count, 1, "the sweeper is woken to report the exit")
            end)
        end
        test.it("leaves an ended attempt as it is when its failure is recorded late", function()
            local id, runner = claimed()
            kill(runner)
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "exited", evidence = {kind = "test.ended", detail = "ended by another"}}).ok)
            local before = assert(store.attempt(db, id))
            local late = store.fail_start(db, id, "late cause")
            db:release()
            test.is_true(late.ok, late.message)
            test.eq(assert(late.attempt).execution_state, "exited")
            test.eq(assert(late.attempt).evidence_count, before.evidence_count)
        end)
        test.it("keeps the runner named when its failure could not be written", function()
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed()
            kill(runner)
            local db = assert(store.open())
            assert(db:execute("CREATE TRIGGER bee_test_refused_failure BEFORE UPDATE ON bee_attempts WHEN NEW.execution_state = 'start_failed' AND NEW.attempt_id = '"
                .. id .. "' BEGIN SELECT RAISE(ABORT, 'refused by the case'); END"))
            local wakes = assert(process.listen("bee.test.woken", {message = true}))
            observe("bee.tests.placement.native:fixture_runner_ended", {attempt_id = id, runner = runner, cause = "cause"}, RUNNERS)
            assert(db:execute("DROP TRIGGER bee_test_refused_failure"))
            db:release()
            test.eq(woken(wakes, id), 1, "a settlement that failed is left to supervision")
            process.unlisten(wakes)
            local attempt, row, kinds = read(id)
            test.eq(attempt.execution_state, "starting")
            test.eq(row.runner_pid, runner)
            test.is_nil(kinds["child.not_started"], "a refused settlement leaves no half of itself")
            service.runner_ended(id, runner, {error = "cause"})
            test.eq(failed_once(id), ENDED_UNSTARTED)
            sweeper_hold.release(sweeper)
        end)
        test.it("records which way a runner ended", function()
            local cases = {
                {ending = function(runner: string): (Ending, boolean?) return kill(runner), nil end, text = FAILED_END},
                {ending = function(runner: string): (Ending, boolean?) kill(runner); return {error = "process terminated"}, nil end, text = FAILED_END},
                {ending = function(runner: string): (unknown, boolean?) kill(runner); return sentinels.cause(), nil end, text = FAILED_END},
                {ending = function(runner: string): (Ending, boolean?) kill(runner); return {value = true}, true end, text = CANCELLED_END},
                {ending = function(runner: string): (Ending, boolean?) kill(runner); return {value = sentinels.cause()}, nil end,
                    text = "it returned without recording an outcome"},
            }
            for _, case in ipairs(cases) do
                local sweeper = sweeper_hold.hold()
                local id, runner = claimed()
                local ended: unknown, cancelled: boolean? = case.ending(runner)
                service.runner_ended(id, runner, ended, cancelled)
                test.eq(detail(id, "runner.exited"), case.text)
                test.eq(failed_once(id), ENDED_UNSTARTED)
                unrecorded(id)
                sweeper_hold.release(sweeper)
            end
        end)
        test.it("loses a running attempt whose runner ended with an error, without its text", function()
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed()
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "running", evidence = {kind = "child.started", detail = "the case runs it"}}).ok)
            db:release()
            local ended = raise(runner, sentinels.cause())
            service.runner_ended(id, runner, ended)
            test.eq(read(id).execution_state, "uncertain")
            test.eq(detail(id, "runner.exited"), "the runner ended without its child's result: " .. FAILED_END)
            unrecorded(id)
            retire(id)
            sweeper_hold.release(sweeper)
        end)
        test.it("keeps the raised text for the person, and out of the log", function()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local id, runner = claimed()
            raise(runner, sentinels.cause())
            local held = assert(person.entry("attempt", id), "the raised text is not kept")
            local quoted = carried(logs)
            logs:close()
            test.eq(held.stage, "raise")
            test.eq(held.reason, RAISED_ERROR)
            test.is_nil(sentinels.leaked(held.label))
            test.eq(held.label, "Fixture · Fixture")
            test.contains(held.cause, sentinels.CREDENTIAL)
            test.eq(quoted, 0)
            test.eq(failed_once(id), RAISED)
        end)
        test.it("keeps a session role's title without invisible formatting characters", function()
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed(false, nil, "Reviewer\226\128\174 \226\129\166of\226\129\167 \226\129\168the\226\129\169 node")
            raise(runner, sentinels.cause())
            local held = assert(person.entry("attempt", id), "the raised text is not kept")
            test.eq(held.label, "Fixture · Reviewer of the node")
            sweeper_hold.release(sweeper)
        end)
        test.it("ends a raising runner with the recorded reason and keeps its text once", function()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local sweeper = sweeper_hold.hold()
            local id, runner = claimed()
            local ended = raise(runner, sentinels.cause())
            service.runner_ended(id, runner, ended)
            local quoted = carried(logs)
            logs:close()
            test.eq(tostring(ended.error), RAISED_ERROR)
            test.eq(quoted, 0)
            local quoting = 0
            for _, held in ipairs(person.recent()) do
                if held.id == id and held.cause:find(sentinels.CREDENTIAL, 1, true) then quoting = quoting + 1 end
            end
            test.eq(quoting, 1)
            sweeper_hold.release(sweeper)
        end)
        test.it("says a cause was not kept without quoting it", function()
            local id = "unkept-" .. tostring(time.now():unix_nano())
            test.eq(reasons.recorded(id .. "-kept", "raise", sentinels.cause()), RAISED_ERROR)
            test.not_nil(person.attempt(id .. "-kept"))
            local restore = ring_file.obstruct()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local recorded = reasons.recorded(id, "raise", sentinels.cause())
            local data = assert(logged(logs, UNKEPT_LOG, id), "the unkept cause is not reported")
            logs:close()
            restore()
            test.eq(recorded, RAISED_ERROR)
            test.is_nil(sentinels.leaked(assert(json.encode(data))))
            test.eq(person.attempt(id), nil)
        end)
        test.it("ends a runner that raises before its claim with the recorded reason", function()
            local id = intend()
            local events = assert(process.events())
            local runner = tostring(assert(process.spawn_monitored("bee.tests.placement.native:unclaiming_runner", "bee:workers",
                id, process.pid(), "bee.test.unclaimed.reply")))
            local ended = await_exit(events, runner)
            test.eq(tostring(ended.error), RAISED_ERROR)
            unrecorded(id)
        end)
        test.it("raises a window's method with the recorded reason", function()
            local sweeper = sweeper_hold.hold()
            local id = intend(false, {BEE_TEST_FAULT = "terminal_raises"})
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.tests.placement.native:fixture_unsafe_window", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            test.eq(assert(bounds.object(raw)).raised, RAISED_ERROR)
            unrecorded(id)
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
            db:release()
            sweeper_hold.release(sweeper)
        end)
        local starts = {
            {name = "a raise in the executor", fault = "raise", state = "start_failed", reason = RAISED},
            {name = "an executor start error", fault = "start_error", state = "start_failed", reason = COMMAND_UNSTARTED},
            {name = "an executor refusal", fault = "exec_refused", state = "start_failed", reason = "executor refused the command"},
        }
        for _, case in ipairs(starts) do
            test.it("records a fixed reason for " .. case.name, function()
                local id = intend(false, {BEE_TEST_FAULT = case.fault})
                local told = assert(process.listen(protocol.TOPIC_STARTED, {message = true}))
                local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
                local raw, call_error = client:call("bee.tests.placement.native:fixture_start_unsafe", {attempt_id = id})
                assert(not call_error, tostring(call_error))
                local reply = principals.reply(raw)
                assert(reply.ok, tostring(reply.error and reply.error.message))
                await_hint(told, id)
                process.unlisten(told)
                local attempt = read(id)
                test.eq(attempt.execution_state, case.state)
                test.eq(attempt.start_failure, case.reason)
                unrecorded(id)
            end)
        end
        for _, spawn in ipairs({"none", "intended"}) do
            test.it("records a fixed reason for a raise in a Docker start that asked: " .. spawn, function()
                local sweeper = sweeper_hold.hold()
                local id, runner = claimed()
                local db = assert(store.open())
                assert(db:execute("UPDATE bee_attempts SET placement_kind = 'docker', spawn = ? WHERE attempt_id = ?", {spawn, id}))
                db:release()
                local ended = raise(runner, sentinels.cause())
                test.eq(tostring(ended.error), RAISED_ERROR)
                service.runner_ended(id, runner, ended)
                local attempt = read(id)
                test.eq(attempt.execution_state, "start_failed")
                test.eq(attempt.start_failure, spawn == "none" and RAISED or ENDED_UNSTARTED .. ": " .. FAILED_END)
                unrecorded(id)
                sweeper_hold.release(sweeper)
            end)
        end
        test.it("answers a Docker window whose terminal is refused with a fixed reason", function()
            local sweeper = sweeper_hold.hold()
            local id = intend(false, {BEE_TEST_FAULT = "terminal_error", BEE_TEST_KIND = "docker"})
            local db = assert(store.open())
            assert(db:execute("UPDATE bee_attempts SET placement_kind = 'docker' WHERE attempt_id = ?", {id}))
            db:release()
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.tests.placement.native:fixture_unsafe_window", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            test.eq(assert(bounds.object(raw)).refused, TERMINAL_UNSTARTED .. "; cleanup: cleanup requires runtime completion: runtime exit not observed")
            test.eq(read(id).start_failure, TERMINAL_UNSTARTED)
            test.eq(detail(id, "child.refused"), TERMINAL_UNSTARTED)
            unrecorded(id)
            sweeper_hold.release(sweeper)
        end)
        test.it("answers a window whose terminal is refused with a fixed reason", function()
            local sweeper = sweeper_hold.hold()
            local id = intend(false, {BEE_TEST_FAULT = "terminal_error"})
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.tests.placement.native:fixture_unsafe_window", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            test.eq(assert(bounds.object(raw)).refused, TERMINAL_UNSTARTED)
            test.eq(read(id).execution_state, "uncertain")
            test.eq(detail(id, "child.refused"), TERMINAL_UNSTARTED)
            test.eq(detail(id, "child.unproven"), TERMINAL_UNSTARTED .. "; a child may exist")
            unrecorded(id)
            sweeper_hold.release(sweeper)
        end)
        test.it("answers a start whose runner raised before its claim with the kind of its end", function()
            local id = intend()
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.tests.placement.native:fixture_start_unclaimed", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            local reply = principals.reply(raw)
            test.is_false(reply.ok == true)
            test.eq(assert(reply.error).message, "the runner ended before it claimed the attempt: " .. FAILED_END)
            unrecorded(id)
        end)
        test.it("answers a question whose runner raised with the kind of its end", function()
            local sweeper = sweeper_hold.hold()
            local id = intend()
            local ready = assert(process.listen("bee.test.crashing.ready", {message = true}))
            local runner = tostring(assert(process.spawn_monitored("bee.tests.placement.native:asked_runner", "bee:workers", process.pid())))
            assert((ready:receive()))
            process.unlisten(ready)
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "running", fields = {runner_pid = runner}, evidence = {kind = "child.started", detail = "the case runs it"}}).ok)
            db:release()
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.placement.native.binding:close_stdin", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            local reply = principals.reply(raw)
            test.is_false(reply.ok == true)
            test.eq(assert(reply.error).message, "stdin is not known to be closed: its runner ended before it answered: " .. FAILED_END)
            unrecorded(id)
            db = assert(store.open())
            assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
            db:release()
            sweeper_hold.release(sweeper)
        end)
        test.it("raises to a window's owner and leaves the start to it", function()
            local id = intend()
            local client = funcs.new():with_actor(principals.actor(OWNER)):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:client_test_policy")), assert(security.policy("bee.harness.security:attempt_run_policy"))}))
            local raw, call_error = client:call("bee.tests.placement.native:fixture_open_window", {attempt_id = id})
            assert(not call_error, tostring(call_error))
            local seen = assert(bounds.object(raw))
            test.eq(seen.raised, RAISED_ERROR)
            test.eq(seen.state, "starting")
            test.is_nil(seen.failure)
            local _, row, kinds = read(id)
            test.eq(row.is_window, 1)
            test.not_nil(row.runner_pid)
            test.is_nil(kinds["child.start_failed"])
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.retired", detail = "the case ends its own attempt"}}).ok)
            db:release()
        end)
    end)
end
return {run = test.run_cases(define_tests)}

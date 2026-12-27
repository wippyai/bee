-- MIT. Tests for workdir preparers extension point, discovery, setup, and cleanup.
local test = require("test")
local registry = require("registry")
local security = require("security")
local service = require("service")
local resources = require("resources")
local time = require("time")
local exec = require("exec")
local workdir_preparers = require("workdir_preparers")
local store = require("store")
local arrange = require("arrange")
local spec_codec = require("spec")
local spec_fixture = require("spec_fixture")
local quote = require("quote")
local types = require("types")
local env = require("env")
local process = require("process")
local channel = require("channel")
local eventbus = require("events")

local counter = 0
local owners: {string} = {}
local attempts: {string} = {}
local roots: {string} = {}
-- An attempt's log as rows.
local LOG = [[(SELECT a.attempt_id, json_extract(line.value, '$.sequence') AS sequence, json_extract(line.value, '$.kind') AS kind,
    json_extract(line.value, '$.detail') AS detail FROM bee_attempt_texts a, json_each(a.body) line WHERE a.part = 'log')]]
local function fresh(prefix: string): string
    counter = counter + 1
    return prefix .. "-" .. tostring(math.floor(time.now():unix_nano() / 1000)) .. "-" .. tostring(counter)
end

local function run_cmd(args: {string}): (string?, integer?, string?)
    local executor, exec_err = exec.get("bee.git.worktree.env:git_executor")
    if not executor then return nil, 1, "no executor: " .. tostring(exec_err) end
    local proc, err = executor:exec(quote.line(args), {})
    if not proc then return nil, 1, tostring(err) end
    local out = proc:stdout_stream()
    local started, start_err = proc:start()
    if not started then return nil, 1, tostring(start_err) end
    local data = out:read(65536)
    local code = proc:wait()
    local exit_code: integer = type(code) == "number" and math.floor(code) or 0
    return data and tostring(data) or "", exit_code, nil
end

local function temp_dir(): string
    local root = assert(env.get("bee.tests.placement.native:preparer_temp_root"))
    local dir = root .. "/bee-test-preparer-" .. fresh("dir")
    run_cmd({"mkdir", "-p", dir})
    roots[#roots + 1] = dir
    return dir
end

local function cleanup_dir(dir: string)
    run_cmd({"rm", "-rf", dir})
end

local function init_repo(dir: string)
    run_cmd({"git", "init", "-b", "main", dir})
    run_cmd({"git", "-C", dir, "config", "user.name", "Preparer Tester"})
    run_cmd({"git", "-C", dir, "config", "user.email", "preparer@example.test"})
    run_cmd({"git", "-C", dir, "config", "commit.gpgsign", "false"})
    run_cmd({"sh", "-c", "echo base > " .. dir .. "/base.txt"})
    run_cmd({"git", "-C", dir, "add", "base.txt"})
    run_cmd({"git", "-C", dir, "commit", "-m", "initial commit"})
end

local function make_request(attempt_id: string, options: types.WorkdirOptions?): types.Spec
    local env_names: {string} = {}
    local argv_list: {string} = {"worker"}
    local req = spec_fixture.spec({
        idempotency_key = fresh("key"),
        owner_id = "bee.test.owner",
        owner_incarnation = 1,
        action_id = fresh("action"),
        attempt_id = attempt_id,
        binding_ref = "bee.drivers.codex.binding:binding",
        policy_ref = "bee.tests.placement.native:test_launch_policy",
        profile_id = "session",
        binding_digest = string.rep("c", 64),
        profile_digest = string.rep("c", 64),
        options = options,
        launch = {
            executable = "codex",
            argv = argv_list,
            environment = env_names,
            readiness = "protocol:system.init",
        },
        resources = {},
        environment = {},
        environment_refs = {},
        secrets = {},
        required_cleanup = "direct_process",
        required_exit_observation = "eof_gated",
        timeouts = {stop_grace_ms = 500, drain_ms = 1000, retain_ms = 1000},
        delivery = {arguments = {}, files = {}},
    })
    return req
end

local function claim_attempt(db, request: types.Spec)
    attempts[#attempts + 1] = request.attempt_id
    local owner = assert(process.spawn("bee.tests.placement.native:preparer_owner", "bee:workers"))
    owners[#owners + 1] = tostring(owner)
    local intended = arrange.intend(db, request, assert(spec_codec.digest(request)),
        {kind = "native", capability = "direct_process", exit_observation = "eof_gated"})
    if not intended.ok then error(tostring(intended.message)) end
    local starting = arrange.put(db, request.attempt_id, {        execution = "starting",
        fields = {runner_pid = tostring(owner)},
        evidence = {kind = "test.started", detail = "test setup"},
    })
    if not starting.ok then error(tostring(starting.message)) end
end

-- hold_sweeper_name keeps the sweeper from running: its service is stopped
-- and a holder process owns its name, so a demanded start cannot register.
local function hold_sweeper_name(): string
    local events = assert(process.events())
    while true do
        local running = process.registry.lookup(resources.SWEEPER, process.registry.LOCAL)
        if running and process.monitor(tostring(running)) then
            assert(eventbus.send("supervisor", "service.stop", "bee.placement.native.service:sweeper_service"))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == tostring(running) then break end
            end
        end
        local acks = assert(process.listen("bee.test.name.held", {message = true}))
        local holder = tostring(assert(process.spawn("bee.tests.placement.native:name_holder", "bee:workers", resources.SWEEPER, tostring(process.pid()))))
        local message = assert((acks:receive()))
        process.unlisten(acks)
        local held = assert(message:payload():data())
        if held.ok == true then return holder end
    end
end
local function release_sweeper_name(holder: string)
    local events = assert(process.events())
    assert(process.monitor(holder))
    assert(process.cancel(holder, "sweeper name released"))
    while true do
        local event = assert((events:receive()))
        if event.kind == process.event.EXIT and tostring(event.from) == holder then return end
    end
end

local function with_preparer(config: {[string]: unknown}, body: () -> ())
    local host = registry.get("bee.placement.native.env:workdir_preparers")
    local fixture = registry.get("bee.tests.placement.native:preparer_fixture_config")
    if not host or not fixture then error("fixture configuration missing") end
    local original_host, original_config = host.data, fixture.data
    host.data = {preparers = {"bee.tests.placement.native:preparer_fixture_binding"}}
    fixture.data = config
    local changes = registry.snapshot():changes()
    changes:update(host); changes:update(fixture)
    assert(changes:apply())
    local ok, err = pcall(body)
    host.data, fixture.data = original_host, original_config
    local restoration = registry.snapshot():changes()
    restoration:update(host); restoration:update(fixture)
    assert(restoration:apply())
    if not ok then error(tostring(err)) end
end

local function define_tests()
    test.describe("Workdir preparers extension point", function()
        test.it("keeps the fixture's live preparation owner supervised during reconciliation", function()
            local db = assert(store.open())
            local req = make_request(fresh("supervised-fixture"))
            claim_attempt(db, req)
            local result = service.reconcile_attempt(assert(store.attempt(db, req.attempt_id)))
            local observed = assert(store.attempt(db, req.attempt_id)).execution_state
            arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"},
                evidence = {kind = "child.not_started", detail = "fixture supervision complete"}})
            db:release()
            test.is_true(result.ok)
            test.eq(observed, "starting", "the fixture owns setup until it records completion")
        end)
        test.it("registry metadata alone never selects a preparer", function()
            local preparers = workdir_preparers.authorized_preparers()
            if not preparers then error("resolve preparers") end
            for _, item in ipairs(preparers) do test.is_true(item.binding_id ~= "bee.tests.placement.native:preparer_fixture_binding") end
        end)

        test.it("rejects escaped roots and workdirs and preserves cleanup intent", function()
            local root, outside = temp_dir(), temp_dir()
            run_cmd({"ln", "-s", outside, root .. "/escape"})
            for _, output in ipairs({{extra_writable_roots = {root .. "/../" .. outside:match("[^/]+$")}},
                {extra_writable_roots = {root .. "/escape"}}, {working_directory = outside},
                {extra_writable_roots = {17}}, {extra_writable_roots = "invalid"}}) do
                with_preparer(output, function()
                    local db = assert(store.open())
                    local req = make_request(fresh("escape"))
                    claim_attempt(db, req)
                    local dir, _, err = workdir_preparers.setup(db, req, req.attempt_id, root, {root})
                    test.is_nil(dir)
                    test.not_nil(err)
                    local intents = assert(db:query("SELECT detail FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.state'", {req.attempt_id}))
                    test.eq(#intents, 1)
                    arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"}, evidence = {kind = "test.exited", detail = "fixture exit"}})
                    local attempt = assert(store.attempt(db, req.attempt_id))
                    db:release()
                    test.is_true(workdir_preparers.cleanup(attempt))
                end)
            end
            cleanup_dir(root); cleanup_dir(outside)
        end)

        for _, outcome in ipairs({"cleaned", "retained", "failed"}) do
            -- The first caller holds the attempt inside its preparer until the
            -- second caller reports that it follows that holder, so the two
            -- cleanups overlap whatever the scheduling.
            test.it("concurrent cleanups from two processes invoke once and share the " .. outcome .. " outcome", function()
                local root = temp_dir()
                local entered = assert(process.listen("bee.test.preparer.entered", {message = true}))
                local waiting = assert(process.listen("bee.test.preparer.waiting", {message = true}))
                with_preparer({cleanup_observer = tostring(process.pid()), cleanup_waiter = tostring(process.pid()),
                    cleanup_failure = outcome == "failed", cleanup_retained = outcome == "retained"}, function()
                    local db = assert(store.open())
                    local req = make_request(fresh("cleanup-race"))
                    claim_attempt(db, req)
                    test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                    if outcome ~= "failed" then
                        test.is_true(arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"},
                            evidence = {kind = "child.not_started", detail = "fixture setup ended"}}).ok)
                    end
                    local attempt = assert(store.attempt(db, req.attempt_id))
                    db:release()
                    local results = assert(process.listen("bee.test.cleanup.result", {message = true}))
                    local holder = tostring(assert(process.spawn("bee.tests.placement.native:cleanup_caller", "bee:workers", attempt, tostring(process.pid()))))
                    local selected = channel.select({entered:case_receive(), results:case_receive()})
                    assert(selected.ok and selected.channel == entered, "the first cleanup did not invoke the preparer")
                    local preparer = tostring(selected.value:from())
                    local follower = tostring(assert(process.spawn("bee.tests.placement.native:cleanup_caller", "bee:workers", attempt, tostring(process.pid()))))
                    selected = channel.select({waiting:case_receive(), entered:case_receive(), results:case_receive()})
                    assert(selected.ok and selected.channel == waiting, "the second cleanup did not follow the first while it held the attempt")
                    test.eq(tostring(selected.value:from()), follower)
                    test.eq(selected.value:payload():data().holder, holder)
                    assert(process.send(preparer, "bee.test.preparer.release", {}))
                    assert(process.send(follower, "bee.test.preparer.proceed", {}))
                    local calls = 1
                    local finished = 0
                    while finished < 2 do
                        selected = channel.select({entered:case_receive(), waiting:case_receive(), results:case_receive()})
                        assert(selected.ok, "concurrent cleanup did not finish: " .. tostring(calls) .. " invocations, " .. tostring(finished) .. " replies")
                        if selected.channel == entered then
                            calls = calls + 1
                            assert(process.send(tostring(selected.value:from()), "bee.test.preparer.release", {}))
                        elseif selected.channel == waiting then
                            assert(process.send(tostring(selected.value:from()), "bee.test.preparer.proceed", {}))
                        else
                            local reply = selected.value:payload():data()
                            test.eq(reply.ok, outcome ~= "failed", reply.err)
                            if outcome == "failed" then test.contains(reply.err or "", "fixture cleanup failure") end
                            finished = finished + 1
                        end
                    end
                    process.unlisten(results)
                    db = assert(store.open())
                    local rows = assert(db:query("SELECT sequence FROM " .. LOG .. " WHERE attempt_id = ? AND kind = ?",
                        {req.attempt_id, "workdir_preparer." .. outcome}))
                    db:release()
                    test.eq(calls, 1, "preparer cleanup invocations")
                    test.eq(#rows, 1, "cleanup outcome evidence rows")
                end)
                process.unlisten(entered)
                process.unlisten(waiting)
                cleanup_dir(root)
            end)
        end


        test.it("a cleanup that starts before a failure and takes the lock after it shares the failure", function()
            local root = temp_dir()
            local gate = assert(process.listen("bee.test.preparer.gate", {message = true}))
            local results = assert(process.listen("bee.test.cleanup.result", {message = true}))
            with_preparer({cleanup_failure = true, cleanup_gate = tostring(process.pid())}, function()
                local db = assert(store.open())
                local req = make_request(fresh("cleanup-late"))
                claim_attempt(db, req)
                test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                local attempt = assert(store.attempt(db, req.attempt_id))
                db:release()
                local callers: {string} = {}
                for _ = 1, 2 do
                    assert(process.spawn("bee.tests.placement.native:cleanup_caller", "bee:workers", attempt, tostring(process.pid())))
                end
                for _ = 1, 2 do
                    local selected = channel.select({gate:case_receive(), results:case_receive()})
                    assert(selected.ok and selected.channel == gate, "a cleanup caller passed the gate")
                    callers[#callers + 1] = tostring(selected.value:from())
                end
                for _, caller in ipairs(callers) do
                    assert(process.send(caller, "bee.test.preparer.gate.release", {}))
                    local selected = channel.select({results:case_receive(), gate:case_receive()})
                    assert(selected.ok and selected.channel == results, "a cleanup caller retried the lock while it was free")
                    local reply = selected.value:payload():data()
                    test.is_false(reply.ok)
                    test.contains(reply.err or "", "fixture cleanup failure")
                end
                db = assert(store.open())
                local rows = assert(db:query("SELECT sequence FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.failed'", {req.attempt_id}))
                db:release()
                test.eq(#rows, 1, "preparer cleanup invocations")
            end)
            process.unlisten(gate)
            process.unlisten(results)
            cleanup_dir(root)
        end)

        test.it("cleanup failures surface and a later call completes from evidence", function()
            local root = temp_dir()
            with_preparer({cleanup_failure = true}, function()
                local db = assert(store.open())
                local req = make_request(fresh("cleanup-fail"))
                claim_attempt(db, req)
                test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"}, evidence = {kind = "test.exited", detail = "fixture exit"}})
                local attempt = assert(store.attempt(db, req.attempt_id))
                db:release()
                local result = service.cleanup_attempt(attempt)
                test.is_false(result.ok)
                test.contains(result.error.message, "fixture cleanup failure")
                local entry = assert(registry.get("bee.tests.placement.native:preparer_fixture_config"))
                entry.data = {}
                local changes = registry.snapshot():changes(); changes:update(entry); assert(changes:apply())
                local completed = service.cleanup_attempt(attempt)
                test.is_true(completed.ok, completed.error and completed.error.message)
            end)
            cleanup_dir(root)
        end)

        test.it("recovers a vanished runner before child creation and cleans via sweep", function()
            local repo = temp_dir()
            init_repo(repo)
            local db = assert(store.open())
            local req = make_request(fresh("crash"), {worktree = "dedicated"})
            claim_attempt(db, req)
            local path = assert((workdir_preparers.setup(db, req, req.attempt_id, repo, {repo})))
            local replay = assert((workdir_preparers.setup(db, req, req.attempt_id, repo, {repo})))
            test.eq(path, replay)
            local owner = assert(store.row(db, req.attempt_id)).runner_pid
            assert(type(owner) == "string")
            assert(process.monitor(owner))
            local events = assert(process.events())
            assert(process.terminate(owner))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == owner then break end
            end
            process.unmonitor(owner)
            for index, held in ipairs(owners) do
                if held == owner then table.remove(owners, index); break end
            end
            local attempt = assert(store.attempt(db, req.attempt_id))
            local recovered = service.reconcile_attempt(attempt)
            test.is_true(recovered.ok)
            local ended = assert(store.attempt(db, req.attempt_id))
            test.eq(ended.execution_state, "start_failed")
            db:release()
            test.is_true(service.sweep().ok)
            local _, present = run_cmd({"test", "-e", path})
            test.is_true(present ~= 0)
            cleanup_dir(repo)
        end)

        test.it("cleans the worktree of a failed start in the sweep that finds it", function()
            local repo = temp_dir()
            init_repo(repo)
            local db = assert(store.open())
            local req = make_request(fresh("crash-sweep"), {worktree = "dedicated"})
            claim_attempt(db, req)
            local path = assert((workdir_preparers.setup(db, req, req.attempt_id, repo, {repo})))
            local owner = assert(store.row(db, req.attempt_id)).runner_pid
            assert(type(owner) == "string")
            assert(process.monitor(owner))
            local events = assert(process.events())
            assert(process.terminate(owner))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == owner then break end
            end
            process.unmonitor(owner)
            for index, held in ipairs(owners) do
                if held == owner then table.remove(owners, index); break end
            end
            test.is_true(service.sweep().ok)
            local ended = assert(store.attempt(db, req.attempt_id))
            test.eq(ended.execution_state, "start_failed")
            db:release()
            local _, present = run_cmd({"test", "-e", path})
            test.is_true(present ~= 0)
            cleanup_dir(repo)
        end)

        test.it("requires an authorized preparer to consume requested options", function()
            local root = temp_dir()
            with_preparer({}, function()
                local db = assert(store.open())
                local req = make_request(fresh("unhandled"), {worktree = "dedicated"})
                claim_attempt(db, req)
                local path, _, err = workdir_preparers.setup(db, req, req.attempt_id, root, {root})
                test.is_nil(path)
                test.contains(tostring(err), "no authorized preparer handled option worktree")
                db:release()
            end)
            cleanup_dir(root)
        end)

        test.it("discovers and authorizes registered preparers", function()
            local preparers, err = workdir_preparers.authorized_preparers()
            if not preparers then error(tostring(err)) end
            test.is_true(#preparers >= 1)
            local found_git_wt = false
            for _, p in ipairs(preparers) do
                if p.binding_id == "bee.git.worktree.binding:binding" then
                    found_git_wt = true
                    test.eq(p.setup, "bee.git.worktree.binding:setup")
                    test.eq(p.cleanup, "bee.git.worktree.binding:cleanup")
                end
            end
            test.is_true(found_git_wt)
        end)

        test.it("prepares dedicated worktree and cleans it up after child exit", function()
            local repo = temp_dir()
            init_repo(repo)
            local db, open_err = store.open()
            if not db then error(tostring(open_err)) end

            local attempt_id = fresh("attempt:prep")
            local req = make_request(attempt_id, {worktree = "dedicated"})
            claim_attempt(db, req)

            local work_dir, extra_roots, prep_err = workdir_preparers.setup(db, req, attempt_id, repo, {repo})
            if not work_dir then error(tostring(prep_err)) end
            test.is_true(work_dir ~= repo)
            test.is_true(work_dir:sub(1, #repo) == repo)
            test.is_true(extra_roots ~= nil and #extra_roots >= 1)

            -- Check that state evidence was written
            local rows, q_err = db:query("SELECT kind, detail FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.state'", {attempt_id})
            if q_err or not rows then error(tostring(q_err)) end
            test.eq(#rows, 1)

            -- Transition attempt to exited so cleanup can proceed
            arrange.put(db, attempt_id, {execution = "exited",
                fields = {exit_code = 0, exit_source = "runner"},
                evidence = {kind = "child.exited", detail = "exit code 0"},
            })

            local att, att_err = store.attempt(db, attempt_id)
            if not att then error(tostring(att_err)) end
            db:release()

            local cleaned, clean_err = workdir_preparers.cleanup(att)
            if not cleaned then error(tostring(clean_err)) end

            -- Verify worktree directory was removed
            local _, wt_stat_code = run_cmd({"test", "-d", work_dir})
            test.is_true(wt_stat_code ~= 0)

            local check_db, check_db_err = store.open()
            if not check_db then error(tostring(check_db_err)) end
            local cleaned_rows, c_err = check_db:query("SELECT kind FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.cleaned'", {attempt_id})
            check_db:release()
            if c_err or not cleaned_rows then error(tostring(c_err)) end
            test.eq(#cleaned_rows, 1)

            cleanup_dir(repo)
        end)

        test.it("keeps long ownership state whole through cleanup", function()
            local base = temp_dir()
            local repo = base .. "/" .. string.rep("a", 200) .. "/" .. string.rep("b", 200) .. "/" .. string.rep("c", 200)
            run_cmd({"mkdir", "-p", repo})
            init_repo(repo)
            local db = assert(store.open())
            local attempt_id = fresh("att-long")
            local req = make_request(attempt_id, {worktree = "dedicated"})
            claim_attempt(db, req)
            local work_dir, _, prep_err = workdir_preparers.setup(db, req, attempt_id, repo, {base})
            if not work_dir then error(tostring(prep_err)) end
            test.is_true(#work_dir * 3 > store.MAX_DETAIL_BYTES)
            arrange.put(db, attempt_id, {execution = "exited", fields = {exit_code = 0, exit_source = "runner"},
                evidence = {kind = "child.exited", detail = "exit code 0"}})
            local att = assert(store.attempt(db, attempt_id))
            db:release()
            local cleaned, clean_err = workdir_preparers.cleanup(att)
            if not cleaned then error(tostring(clean_err)) end
            local _, present = run_cmd({"test", "-d", work_dir})
            test.is_true(present ~= 0)
            cleanup_dir(base)
        end)

        test.it("refuses to set up when the preparer's ownership state is too large to keep", function()
            local root = temp_dir()
            with_preparer({oversized_state = true}, function()
                local db = assert(store.open())
                local req = make_request(fresh("oversized"))
                claim_attempt(db, req)
                local dir, _, err = workdir_preparers.setup(db, req, req.attempt_id, root, {root})
                test.is_nil(dir)
                test.contains(tostring(err), "preparer state exceeds")
                local plans = assert(store.preparers(db, req.attempt_id))
                test.eq(#plans, 0)
                db:release()
            end)
            cleanup_dir(root)
        end)

        test.it("retains dedicated worktree when dirty changes exist on cleanup", function()
            local repo = temp_dir()
            init_repo(repo)
            local db, open_err = store.open()
            if not db then error(tostring(open_err)) end

            local attempt_id = fresh("att-dirty")
            local req = make_request(attempt_id, {worktree = "dedicated"})
            claim_attempt(db, req)

            local work_dir, extra_roots, prep_err = workdir_preparers.setup(db, req, attempt_id, repo, {repo})
            if not work_dir then error(tostring(prep_err)) end

            -- Introduce uncommitted change in workdir
            run_cmd({"sh", "-c", "echo dirty > " .. work_dir .. "/dirty.txt"})

            arrange.put(db, attempt_id, {execution = "exited",
                fields = {exit_code = 0, exit_source = "runner"},
                evidence = {kind = "child.exited", detail = "exit code 0"},
            })

            local att, att_err = store.attempt(db, attempt_id)
            if not att then error(tostring(att_err)) end
            db:release()

            local cleaned, clean_err = workdir_preparers.cleanup(att)
            if not cleaned then error(tostring(clean_err)) end

            -- Verify worktree directory is kept
            local _, wt_stat_code = run_cmd({"test", "-d", work_dir})
            test.eq(wt_stat_code, 0)

            local check_db, check_db_err = store.open()
            if not check_db then error(tostring(check_db_err)) end
            local retained_rows, r_err = check_db:query("SELECT kind, detail FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.retained'", {attempt_id})
            check_db:release()
            if r_err or not retained_rows then error(tostring(r_err)) end
            test.eq(#retained_rows, 1)

            cleanup_dir(repo)
        end)
        test.it("a cleanup that crashes releases the attempt's lock for a later caller", function()
            local root = temp_dir()
            local claimed = assert(process.listen("bee.test.preparer.claimed", {message = true}))
            with_preparer({}, function()
                local db = assert(store.open())
                local req = make_request(fresh("cleanup-owner-crash"))
                claim_attempt(db, req)
                test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                local attempt = assert(store.attempt(db, req.attempt_id))
                db:release()
                local entry = assert(registry.get("bee.tests.placement.native:preparer_fixture_config"))
                entry.data = {cleanup_crash = tostring(process.pid()), cleanup_crash_attempt = req.attempt_id}
                local changes = registry.snapshot():changes(); changes:update(entry); assert(changes:apply())
                local result = channel.new(1) :: channel.Channel<{ok: boolean, err: string?}>
                coroutine.spawn(function()
                    local ok, err = workdir_preparers.cleanup(attempt)
                    result:send({ok = ok, err = err})
                end)
                local selected = channel.select({claimed:case_receive()})
                assert(selected.ok and selected.channel == claimed, "the cleanup did not start")
                entry.data = {}
                changes = registry.snapshot():changes(); changes:update(entry); assert(changes:apply())
                assert(process.send(tostring(process.pid()), "bee.test.preparer.crash", {}))
                local finished = channel.select({result:case_receive()})
                assert(finished.ok and finished.channel == result, "the crashed cleanup did not return")
                test.is_false(finished.value.ok)
                test.contains(finished.value.err or "", "fixture cleanup owner crashed")
                test.is_nil((process.registry.lookup(workdir_preparers.LOCK .. req.attempt_id, process.registry.LOCAL)))
                local owned, ownership_error = workdir_preparers.execute_cleanup(attempt, 0)
                test.is_false(owned)
                test.eq(ownership_error, "preparer cleanup runs under the attempt's cleanup lock")
                test.is_true(workdir_preparers.cleanup(attempt))
                db = assert(store.open())
                local rows = assert(db:query("SELECT sequence FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.cleaned'", {req.attempt_id}))
                db:release()
                test.eq(#rows, 1)
            end)
            process.unlisten(claimed)
            cleanup_dir(root)
        end)
        test.it("a caller waiting on a live holder settles the cleanup after the holder's run ends without an outcome", function()
            local root = temp_dir()
            local claimed = assert(process.listen("bee.test.preparer.claimed", {message = true}))
            local waiting = assert(process.listen("bee.test.preparer.waiting", {message = true}))
            local results = assert(process.listen("bee.test.cleanup.result", {message = true}))
            with_preparer({}, function()
                local db = assert(store.open())
                local req = make_request(fresh("cleanup-holder-ends"))
                claim_attempt(db, req)
                test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                test.is_true(arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"},
                    evidence = {kind = "test.exited", detail = "fixture exit"}}).ok)
                local attempt = assert(store.attempt(db, req.attempt_id))
                db:release()
                local entry = assert(registry.get("bee.tests.placement.native:preparer_fixture_config"))
                entry.data = {cleanup_crash = tostring(process.pid()), cleanup_crash_attempt = req.attempt_id, cleanup_waiter = tostring(process.pid())}
                local changes = registry.snapshot():changes(); changes:update(entry); assert(changes:apply())
                local held = channel.new(1) :: channel.Channel<{ok: boolean, err: string?}>
                coroutine.spawn(function()
                    local ok, err = workdir_preparers.cleanup(attempt)
                    held:send({ok = ok, err = err})
                end)
                local selected = channel.select({claimed:case_receive()})
                assert(selected.ok and selected.channel == claimed, "the holder did not start")
                assert(process.spawn("bee.tests.placement.native:cleanup_caller", "bee:workers", attempt, tostring(process.pid())))
                selected = channel.select({waiting:case_receive(), results:case_receive()})
                assert(selected.ok and selected.channel == waiting, "the caller did not wait on the holder")
                test.eq(selected.value:payload():data().holder, tostring(process.pid()))
                local follower = tostring(selected.value:from())
                entry.data = {}
                changes = registry.snapshot():changes(); changes:update(entry); assert(changes:apply())
                assert(process.send(tostring(process.pid()), "bee.test.preparer.crash", {}))
                local ended = channel.select({held:case_receive()})
                assert(ended.ok and ended.channel == held, "the holder did not return")
                test.is_false(ended.value.ok)
                test.contains(ended.value.err or "", "fixture cleanup owner crashed")
                assert(process.send(follower, "bee.test.preparer.proceed", {}))
                local replied = channel.select({results:case_receive()})
                assert(replied.ok and replied.channel == results, "the waiting caller did not return")
                local reply = replied.value:payload():data()
                test.is_true(reply.ok, reply.err)
                db = assert(store.open())
                local rows = assert(db:query("SELECT sequence FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.cleaned'", {req.attempt_id}))
                local ends = assert(db:query("SELECT detail FROM " .. LOG .. " WHERE attempt_id = ? AND kind = ? ORDER BY sequence", {req.attempt_id, workdir_preparers.ENDED}))
                db:release()
                test.eq(#rows, 1)
                test.eq(#ends, 2)
                test.contains(tostring(ends[1].detail), "fixture cleanup owner crashed")
                test.eq(ends[2].detail, "complete")
            end)
            process.unlisten(claimed)
            process.unlisten(waiting)
            process.unlisten(results)
            cleanup_dir(root)
        end)
        test.it("concurrent cleanups in one process invoke once and the second follows the first", function()
            local root = temp_dir()
            local entered = assert(process.listen("bee.test.preparer.entered", {message = true}))
            local waiting = assert(process.listen("bee.test.preparer.waiting", {message = true}))
            local observed = assert(process.listen("bee.test.preparer.observed", {message = true}))
            with_preparer({cleanup_observer = tostring(process.pid()), cleanup_waiter = tostring(process.pid())}, function()
                local db = assert(store.open())
                local req = make_request(fresh("cleanup-one-process"))
                claim_attempt(db, req)
                test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                test.is_true(arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"},
                    evidence = {kind = "test.exited", detail = "fixture exit"}}).ok)
                local attempt = assert(store.attempt(db, req.attempt_id))
                db:release()
                local results = channel.new(2) :: channel.Channel<{ok: boolean, err: string?}>
                local function call()
                    local ok, err = workdir_preparers.cleanup(attempt)
                    results:send({ok = ok, err = err})
                end
                coroutine.spawn(call)
                local selected = channel.select({entered:case_receive()})
                assert(selected.ok and selected.channel == entered, "the first cleanup did not invoke the preparer")
                local first = tostring(selected.value:from())
                coroutine.spawn(call)
                selected = channel.select({waiting:case_receive(), entered:case_receive()})
                assert(selected.ok and selected.channel == waiting, "the second cleanup invoked the preparer while the first held the attempt")
                test.eq(selected.value:payload():data().holder, tostring(process.pid()))
                assert(process.send(first, "bee.test.preparer.release", {}))
                for index = 1, 2 do
                    local finished = channel.select({results:case_receive(), entered:case_receive()})
                    assert(finished.ok and finished.channel == results, "a cleanup invoked the preparer again")
                    test.is_true(finished.value.ok, finished.value.err)
                    if index == 1 then assert(process.send(tostring(process.pid()), "bee.test.preparer.proceed", {})) end
                end
                db = assert(store.open())
                local rows = assert(db:query("SELECT sequence FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.cleaned'", {req.attempt_id}))
                db:release()
                test.eq(#rows, 1)
            end)
            process.unlisten(entered)
            process.unlisten(waiting)
            process.unlisten(observed)
            cleanup_dir(root)
        end)
        test.it("releases the preparer lock before a long-lived cleanup caller exits", function()
            local db = assert(store.open())
            local req = make_request(fresh("cleanup-release"))
            claim_attempt(db, req)
            test.is_true(arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"},
                evidence = {kind = "test.exited", detail = "fixture exit"}}).ok)
            local attempt = assert(store.attempt(db, req.attempt_id))
            db:release()

            local policies: {security.Policy} = {}
            for _, name in ipairs({"placement_store_policy", "placement_preparer_lock_policy", "placement_runner_policy"}) do
                policies[#policies + 1] = assert(security.policy("bee.placement.native.security:" .. name))
            end
            local results = assert(process.listen("bee.test.cleanup.result", {message = true}))
            local caller = tostring(assert(process.with_options({}):with_scope(security.new_scope(policies)):
                spawn("bee.tests.placement.native:cleanup_caller", "bee:workers", attempt, process.pid(), true)))
            owners[#owners + 1] = caller
            local result = assert((results:receive()))
            process.unlisten(results)
            test.eq(tostring(result:from()), caller)
            local reply = result:payload():data()
            test.is_true(reply.ok, reply.err)
            test.is_nil((process.registry.lookup(workdir_preparers.LOCK .. req.attempt_id, process.registry.LOCAL)))
        end)
        test.it("a cleanup caller settles the preparers itself while the sweeper cannot run", function()
            local root = temp_dir()
            with_preparer({}, function()
                local db = assert(store.open())
                local req = make_request(fresh("cleanup-sweeper-down"))
                claim_attempt(db, req)
                test.not_nil((workdir_preparers.setup(db, req, req.attempt_id, root, {root})))
                test.is_true(arrange.put(db, req.attempt_id, {execution = "exited", fields = {exit_source = "runner"},
                    evidence = {kind = "test.exited", detail = "fixture exit"}}).ok)
                local attempt = assert(store.attempt(db, req.attempt_id))
                db:release()
                local result = channel.new(1) :: channel.Channel<{ok: boolean, err: string?}>
                coroutine.spawn(function()
                    local ok, err = workdir_preparers.cleanup(attempt)
                    result:send({ok = ok, err = err})
                end)
                local selected = channel.select({result:case_receive()})
                assert(selected.ok and selected.channel == result, "cleanup caller did not return")
                test.is_true(selected.value.ok, selected.value.err)
                db = assert(store.open())
                local rows = assert(db:query("SELECT sequence FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'workdir_preparer.cleaned'", {req.attempt_id}))
                db:release()
                test.eq(#rows, 1)
            end)
            cleanup_dir(root)
        end)
    end)
end

local cases = test.run_cases(define_tests)
-- The suite's cases are the only cleanup callers: the sweeper stays held off
-- until every attempt they record is settled.
return {run = function(options)
    local sweeper = hold_sweeper_name()
    local ok, result = pcall(cases, options)
    local events = assert(process.events())
    local pending: {[string]: boolean} = {}
    for _, owner in ipairs(owners) do
        assert(process.monitor(owner))
        pending[owner] = true
        assert(process.cancel(owner, "preparer fixture complete"))
    end
    while next(pending) ~= nil do
        local selected = channel.select({events:case_receive()})
        assert(selected.ok and selected.channel == events, "preparer fixture owners did not exit")
        local event = selected.value
        if event.kind == process.event.EXIT then pending[tostring(event.from)] = nil end
    end
    for _, root in ipairs(roots) do cleanup_dir(root) end
    local db = assert(store.open())
    for _, id in ipairs(attempts) do
        local current = assert(store.attempt(db, id))
        if current.execution_state == "starting" or current.execution_state == "running" or current.execution_state == "uncertain" then
            assert(arrange.put(db, id, {execution = "exited", fields = {exit_code = 0, exit_source = "runner"},
                evidence = {kind = "test.fixture_retired", detail = "preparation fixture never creates an OS child"}}).ok)
        end
        assert(arrange.put(db, id, {cleanup = "complete", evidence = {kind = "workdir_preparers.settled", detail = "fixture roots removed after assertions"}}).ok)
    end
    db:release()
    release_sweeper_name(sweeper)
    owners, attempts, roots = {}, {}, {}
    if not ok then error(tostring(result)) end
    return result
end}

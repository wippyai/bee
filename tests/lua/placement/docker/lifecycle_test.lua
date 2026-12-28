-- SPDX-License-Identifier: MIT
local test = require("test")
local fs = require("fs")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local process = require("process")
local channel = require("channel")
local cdc = require("cdc")
local json = require("json")
local events = require("events")
local time = require("time")
local logger = require("logger")
local completion = require("completion")
local protocol = require("protocol")
local principals = require("principals")
local profiles = require("profiles")
local spec_fixture = require("spec_fixture")
local store = require("store")
local supervision = require("supervision")
local arrange = require("arrange")
local await_changes = require("await_changes")
local types = require("types")
local placement_decode = require("placement_decode")
local spec = require("spec")
local service = require("service")
local materialization = require("materialization")
local bounds = require("bounds")
local profile_home = require("profile_home")
local daemon = require("daemon")
local threads = require("threads")
local OWNER = "bee.test.docker"
local PROFILE = "bee.tests.placement.docker:profile"
local REFUSED_PROFILE = "bee.tests.placement.docker:refused_profile"
local POLICY = "bee.tests.placement.native:test_launch_policy_without_provider"
local ROOT = "bee.tests.placement.native:project_fixture"
-- An attempt's log as rows.
local LOG = [[(SELECT a.attempt_id, json_extract(line.value, '$.sequence') AS sequence, json_extract(line.value, '$.kind') AS kind,
    json_extract(line.value, '$.detail') AS detail FROM bee_attempt_texts a, json_each(a.body) line WHERE a.part = 'log')]]
-- What every placement does alike, one function serves both bindings.
local SHARED: {[string]: boolean} = {start = true, attach = true, evidence = true, close_stdin = true}
local function call(method: string, value: unknown, owner: string?, context: {[string]: unknown}?): service.Reply
    local grant = assert(security.policy("bee.tests.placement.docker:client_policy"))
    local launches = assert(security.policy("bee.harness.security:attempt_run_policy"))
    local client = assert(funcs.new():with_actor(principals.actor(owner or OWNER, "workspace-1")):with_scope(security.new_scope({grant, launches})))
    if context then client = client:with_context(context) end
    local reply, err = client:call(method == "prepare" and "bee.tests.placement:record" or (SHARED[method] and "bee.placement.native.binding:" or "bee.placement.docker.binding:") .. method, value)
    if err then error(method .. ": " .. tostring(err)) end
    return principals.reply(reply)
end
local function value(reply: service.Reply): types.Attempt
    if not reply.ok then error(tostring(reply.error and reply.error.code) .. ": " .. tostring(reply.error and reply.error.message)) end
    return assert(placement_decode.attempt(reply.value))
end
local function placement_call(method: string, input: unknown): service.Reply
    return call(method, input)
end
local function running(id: string, allow_failure: boolean?, owner: string?): types.Attempt
    local function owned(method: string, input: unknown): service.Reply return call(method, input, owner) end
    local watch = completion.listen()
    local ok, result = pcall(function(): types.Attempt
        completion.attach(watch, owned, id)
        local accepted = value(owned("start", {attempt_id = id}))
        test.eq(accepted.execution_state, "starting")
        return completion.started(watch, owned, id, allow_failure ~= true)
    end)
    completion.close(watch)
    if not ok then error(tostring(result)) end
    return result
end
local function configure()
    local changes = registry.snapshot():changes()
    local roots = assert(registry.get("bee.node:folder_roots"))
    roots.data.roots = {{root_ref = ROOT, access = "write"}}; changes:update(roots)
    local policy = assert(registry.get(POLICY))
    policy.data.placement_profiles = {PROFILE, REFUSED_PROFILE}; changes:update(policy)
    -- The fixture's executor stands in for the one image preparation creates,
    -- so it runs as the user the host-user profile resolves to on this node.
    local executor = assert(registry.get("bee.tests.placement.docker:executor"))
    executor.data.user = assert(spec.user("host")); changes:update(executor)
    local activation = assert(registry.get("bee.harness.launch:harness_activation"))
    local bindings = principals.strings(activation.data.bindings)
    activation.data.bindings = bindings
    local admitted = false
    for _, binding in ipairs(bindings) do
        if binding == "bee.tests.placement.native:fixture_agent_binding" then admitted = true end
    end
    if not admitted then bindings[#bindings + 1] = "bee.tests.placement.native:fixture_agent_binding" end
    changes:update(activation)
    assert(changes:apply())
end
local function request(id: string, profile_ref: string?): types.Spec
    return assert((spec_fixture.choose({idempotency_key = id, owner_id = OWNER, action_id = id, attempt_id = id,
        binding_ref = "bee.tests.placement.native:fixture_agent_binding", policy_ref = POLICY, profile_id = "batch",
        binding_digest = string.rep("a", 64), profile_digest = string.rep("a", 64), placement_profile_ref = profile_ref or PROFILE,
        launch = {executable = "/bin/sh", argv = {"-c", "printf running; sleep 60"}, environment = {},
            working_directory_ref = "project", readiness = "none"},
        resources = {{name = "project", root_ref = ROOT, subpath = "", access = "write", purpose = "project"}},
        required_cleanup = "contained_tree", timeouts = {stop_grace_ms = 500, drain_ms = 1000, retain_ms = 1000}})))
end
local function creator()
    local events = assert(process.events())
    events:receive()
end
local function boundary()
    test.describe("Docker failed-start reporting", function()
        configure()
        test.it("reports cancellation before create without inventing an exit", function()
            local id = "docker-cancelled-before-create"
            value(call("prepare", {spec = request(id)}))
            local stopped = value(call("stop", {attempt_id = id}))
            test.eq(stopped.execution_state, "exited")
            test.eq(stopped.cleanup_state, "complete")
            test.is_true(stopped.start_cancelled)
            test.is_nil(stopped.start_failure)
            test.is_nil(stopped.exit)
            test.is_nil(stopped.exit_source)
        end)
        test.it("answers that it holds no attempt for one that never started", function()
            for _, operation in ipairs({"stop", "reconcile"}) do
                local answer = call(operation, {attempt_id = "docker-never-started"})
                test.is_false(answer.ok)
                test.eq(answer.error and answer.error.code, "NOT_FOUND")
            end
        end)
        test.it("leaves a container attempt that waits for its window to its own owner, which ends it once that window is gone", function()
            local function waiting(id: string, starter: string): string
                value(call("prepare", {spec = request(id)}))
                local db = assert(store.open())
                assert(arrange.put(db, id, {fields = {starter_pid = starter}, evidence = {kind = "start.awaited", detail = "a window is to start it"}}).ok)
                for _, row in ipairs(assert(supervision.rows(db, "native", 1024))) do test.neq(row.attempt_id, id) end
                db:release()
                return id
            end
            local open = waiting("docker-window-open", tostring(process.pid()))
            local closed = waiting("docker-window-closed", (tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff0}")))
            service.sweep()
            local db = assert(store.open())
            local kept, gone = assert(store.attempt(db, open)), assert(store.attempt(db, closed))
            db:release()
            test.eq(kept.execution_state, "intended")
            test.eq(gone.execution_state, "exited")
            test.is_true(gone.start_cancelled)
            value(call("stop", {attempt_id = open}))
        end)
        test.it("keeps materialization refusal separate from container exit", function()
            local id = "docker-materialization-refused"
            value(call("prepare", {spec = request(id)}))
            local loaded = assert(service.load({attempt_id = id}, true))
            loaded.request.environment.HOME = "/unadmitted-home"
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "starting", fields = {runner_pid = process.pid()},
                evidence = {kind = "runner.started", detail = "fixture owns materialization"}}).ok)
            local prepared, reason = materialization.prepare(db, loaded.request, id, 0, nil, nil, spec.HOME)
            test.is_nil(prepared)
            test.not_nil(reason)
            local attempt = assert(store.attempt(db, id))
            test.eq(attempt.execution_state, "start_failed")
            test.is_nil(attempt.start_cancelled)
            test.is_nil(attempt.exit)
            local recorded = store.fail_start(db, id, assert(reason))
            test.is_true(recorded.ok)
            test.eq(assert(recorded.attempt).start_failure, reason)
            assert(arrange.put(db, id, {cleanup = "complete", evidence = {kind = "test.cleanup", detail = "materialization refused before scratch creation"}}).ok)
            db:release()
        end)
        test.it("rejects a retained startup refusal before waiting for Docker output", function()
            local id = "docker-output-start-refused"
            value(call("prepare", {spec = request(id)}))
            local cause = "containers/create: HTTP 500: exact fixture refusal"
            local db = assert(store.open())
            assert(arrange.put(db, id, {execution = "starting", spawn = "intended", fields = {runner_pid = process.pid()}, evidence = {kind = "child.creating", detail = "fixture create"}}).ok)
            assert(store.fail_start(db, id, cause).ok)
            db:release()
            for _, observe in ipairs({
                function(watch: completion.Watch) completion.started(watch, placement_call, id, true) end,
                function(watch: completion.Watch) completion.wait(watch, placement_call, id, true,
                    function(_output: protocol.Output) error("failed launch produced output") end) end,
            }) do
                local watch = completion.listen()
                local ok, reason = pcall(function() observe(watch) end)
                completion.close(watch)
                test.is_false(ok)
                test.is_true(tostring(reason):find(cause, 1, true) ~= nil, tostring(reason))
            end
        end)
        for index, cause in ipairs({
            'failed to create container: Post "http://docker/v1.45/containers/create": context deadline exceeded',
            'containers/create: HTTP 500: daemon create refused',
            'failed to start container: unable to find user 99999999999999999999: no matching entries in passwd file',
        }) do
            test.it("preserves failed launch cause " .. tostring(index) .. " in status and session failure", function()
                local id = "docker-failed-" .. tostring(index)
                value(call("prepare", {spec = request(id)}))
                local db = assert(store.open())
                assert(arrange.put(db, id, {execution = "starting", spawn = "intended", fields = {runner_pid = process.pid()}, evidence = {kind = "child.creating", detail = "executor startup dispatched"}}).ok)
                local recorded = store.fail_start(db, id, cause)
                test.is_true(recorded.ok)
                local attempt = assert(store.attempt(db, id))
                db:release()
                test.eq(attempt.execution_state, "start_failed")
                test.eq(attempt.start_failure, cause)
                test.is_nil(attempt.exit)
                test.is_nil(attempt.exit_source)
                local decoded = assert(placement_decode.attempt(attempt))
                test.eq(decoded.start_failure, cause)
                local page = call("evidence", {attempt_id = id, limit = 64})
                test.is_true(page.ok)
                local evidence = assert(bounds.array(assert(bounds.object(page.value)).evidence, 64))
                local final = assert(bounds.object(evidence[#evidence]))
                test.eq(final.kind, "child.start_failed")
                test.eq(final.detail, cause)
            end)
        end
    end)
end
local function put(id: string, state: arrange.State): store.Result
    local db = assert(store.open())
    local result = arrange.put(db, id, state)
    db:release()
    return result
end
-- logged answers the unrecorded cause logged for an attempt, among the entries
-- written before this call.
local function logged(logs, id: string): string?
    local marker = "docker start log barrier " .. tostring(time.now():unix_nano())
    logger:info(marker)
    local found: string? = nil
    while true do
        local event = assert(bounds.object((logs:channel():receive())))
        local entry = assert(bounds.object(assert(bounds.object(event.data)).entry))
        if entry.message == marker then return found end
        local data = assert(json.encode(event.data))
        if entry.message == "Unexpected error text is kept out of the record" and data:find(id, 1, true) then found = data end
    end
    error("unreachable")
end
local function run()
    test.describe("Real Docker placement lifecycle", function()
        configure()
        test.it("records a real daemon start refusal as a failed launch and logs its text", function()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local id = "docker-start-refused-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            value(call("prepare", {spec = request(id, REFUSED_PROFILE)}))
            local reply: service.Reply = {ok = true, value = running(id, true)}
            test.is_true(reply.ok)
            local status = assert(placement_decode.status(call("status", {attempt_id = id}).value))
            local attempt = status.attempt
            test.eq(attempt.execution_state, "start_failed")
            local reason = assert(attempt.start_failure)
            test.eq(reason, "the executor could not start the command")
            local refusal = assert(logged(logs, id), "the daemon's refusal is not logged")
            logs:close()
            test.is_true(refusal:find("failed to start container", 1, true) ~= nil,
                "expected a daemon start refusal; logged: " .. refusal)
            test.is_true(refusal:find("user", 1, true) ~= nil,
                "expected the invalid user refusal; logged: " .. refusal)
            test.eq(value(reply).start_failure, reason)
            test.is_nil(attempt.exit)
            test.is_nil(attempt.exit_source)
            test.eq(status.attempt.start_failure, reason)
            local page = call("evidence", {attempt_id = id, limit = 64})
            test.is_true(page.ok)
            local evidence = assert(bounds.array(assert(bounds.object(page.value)).evidence, 64))
            local found = false
            for _, item in ipairs(evidence) do
                local event = assert(bounds.object(item))
                if event.kind == "child.start_failed" then test.eq(event.detail, reason); found = true end
            end
            test.is_true(found)
        end)
        test.it("keeps a live runner's creation phase when no container exists yet", function()
            local id = "docker-creating-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            value(call("prepare", {spec = request(id)}))
            local creator = assert(process.spawn("bee.tests.placement.docker:creator", "bee:workers"))
            assert(put(id, {execution = "starting", fields = {runner_pid = tostring(creator)},
                evidence = {kind = "test.creating", detail = "live creator before daemon dispatch"}}).ok)
            local result = call("reconcile", {attempt_id = id})
            local exits = assert(process.events())
            assert(process.monitor(tostring(creator)))
            assert(process.terminate(creator))
            while true do
                local event = assert((exits:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == tostring(creator) then break end
            end
            process.unmonitor(tostring(creator))
            test.is_true(result.ok)
            test.eq((result.value).execution_state, "starting")
            assert(put(id, {execution = "exited", cleanup = "complete", fields = {exit_source = "runner"},
                evidence = {kind = "test.finished", detail = "fixture has no dispatched container"}}).ok)
        end)
        test.it("retains one environment-identified realization, fences foreign stop and proves cancellation before removal", function()
            local id = "docker-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            local prepared = value(call("prepare", {spec = request(id)}))
            test.eq(prepared.execution_state, "intended")
            local started = running(id)
            test.eq(started.execution_state, "running")
            local ok, failure = pcall(function()
                test.is_false(call("stop", {attempt_id = id}, "bee.other").ok)
                local repeated = value(call("start", {attempt_id = id}))
                test.eq(repeated.attempt_id, id)
                local reconciled = value(call("reconcile", {attempt_id = id}))
                test.eq(reconciled.execution_state, "running")
                assert(put(id, {execution = "uncertain", evidence = {kind = "test.owner_lost", detail = "simulate unknown dispatch observation"}}).ok)
                local stopped = value(call("stop", {attempt_id = id, mode = "forced"}))
                test.eq(stopped.execution_state, "exited")
                test.not_nil(stopped.exit and stopped.exit.code)
                local cleaned = value(call("cleanup", {attempt_id = id}))
                test.eq(cleaned.cleanup_state, "complete")
                test.eq(cleaned.exit_source, "reconcile")
                test.eq(cleaned.exit and cleaned.exit.code, stopped.exit and stopped.exit.code)
                local raw = call("evidence", {attempt_id = id, limit = 64})
                test.is_true(raw.ok)
                local page = raw.value
                local stopped_at, verified_at, removed_at = 0, 0, 0
                for i, item in ipairs(page.evidence) do
                    if item.kind == "docker.stopped" then stopped_at = i end
                    if item.kind == "docker.exit_verified" then verified_at = i end
                    if item.kind == "docker.removed" then removed_at = i end
                end
                test.is_true(stopped_at > 0 and verified_at > stopped_at and removed_at > verified_at)
            end)
            call("stop", {attempt_id = id, mode = "forced"})
            call("cleanup", {attempt_id = id})
            completion.join(started.runner)
            if not ok then error(tostring(failure)) end
        end)
        test.it("hides Bee's state folder from a container the executor gives the folder that holds it", function()
            local id = "docker-private-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            local proof = id .. ".proof"
            local spec = request(id)
            spec.resources = {{name = "project", root_ref = "bee.env:workspace_root", subpath = "", access = "write", purpose = "project"}}
            spec.launch.argv = {"-c", "{ echo 'database:'; cat /workspace/.wippy/bee.db | head -c 15; echo; echo 'listing:'; ls -A /workspace/.wippy; "
                .. "touch /workspace/.wippy/planted && echo planted; echo end; } > /workspace/" .. proof .. " 2>&1; sleep 60"}
            local project = assert(fs.get("bee.env:workspace_root"))
            test.is_true(project:exists(".wippy/bee.db"), "the mounted folder holds the node's database")
            local roots = assert(registry.get("bee.node:folder_roots"))
            local admitted = roots.data
            local widened = principals.objects(assert(bounds.object(admitted)).roots)
            widened[#widened + 1] = {root_ref = "bee.env:workspace_root", access = "write"}
            local changes = registry.snapshot():changes()
            roots.data = {roots = widened}
            changes:update(roots)
            assert(changes:apply())
            value(call("prepare", {spec = spec}))
            local started = running(id)
            local ok, failure = pcall(function()
                test.eq(started.execution_state, "running")
                local seen = ""
                for _ = 1, 100 do
                    seen = project:exists(proof) and tostring(project:readfile(proof)) or ""
                    if seen:find("\nend\n", 1, true) then break end
                    time.sleep("100ms")
                end
                test.contains(seen, "database:")
                test.is_nil((seen:find("SQLite format", 1, true)), "the database is not readable inside the container")
                test.contains(seen, "listing:\ntouch:", "the state folder is empty and read-only")
                test.is_nil((seen:find("planted\n", 1, true)))
                test.is_false((project:exists(".wippy/planted")))
            end)
            call("stop", {attempt_id = id, mode = "forced"})
            call("cleanup", {attempt_id = id})
            completion.join(started.runner)
            project:remove(proof)
            local restore = registry.snapshot():changes()
            roots.data = admitted
            restore:update(roots)
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end)
        test.it("stops a live container whose folder was revoked", function()
            local id = "docker-revoked-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            value(call("prepare", {spec = request(id)}))
            test.eq(running(id).execution_state, "running")
            local client = funcs.new():with_actor(principals.actor(OWNER, "workspace-1")):with_scope(security.new_scope({assert(security.policy("bee.tests.placement.docker:client_policy"))}))
            local raw, call_error = client:call("bee.tests.resources:revoke", {grant_id = id .. ":folder:1"})
            assert(not call_error and assert(bounds.object(raw)).ok == true, tostring(call_error))
            local db = assert(store.open())
            local ended = await_changes.until_changed({"bee_attempts"}, function(): boolean return assert(store.attempt(db, id)).execution_state == "exited" end, 30000)
            db:release()
            local cleaned = value(call("cleanup", {attempt_id = id}))
            test.is_true(ended)
            test.eq(cleaned.cleanup_state, "complete")
        end)
        test.it("stops a live container whose stored request cannot be decoded, naming the decode failure", function()
            local id = "docker-unreadable-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            value(call("prepare", {spec = request(id)}))
            local started = running(id)
            test.eq(started.execution_state, "running")
            local db = assert(store.open())
            local original = assert(db:query("SELECT body AS spec_json FROM bee_attempt_texts WHERE attempt_id = ? AND part = 'spec'", {id}))[1].spec_json
            local ok, failure = pcall(function()
                local stored = assert(bounds.object(json.decode(tostring(original))))
                stored.launch = "retired"
                local changes = assert(cdc.stream("bee:changes", {tables = {"bee_attempts"}, ops = {"update"}}))
                local updates = changes:channel()
                assert(db:execute("UPDATE bee_attempt_texts SET body = ? WHERE attempt_id = ? AND part = 'spec'", {assert(json.encode(stored)), id}))
                local owner = assert(process.registry.lookup("bee.placement.docker/image"))
                assert(process.send(tostring(owner), "bee.placement.docker.wake", {}))
                local attempt = assert(store.attempt(db, id))
                while attempt.execution_state ~= "exited" do
                    assert((updates:receive()), "placement change stream closed")
                    attempt = assert(store.attempt(db, id))
                end
                changes:close()
                local page = assert(store.evidence(db, id, 0, 256))
                local detail: string? = nil
                for _, item in ipairs(page.evidence) do
                    if item.kind == "request.unreadable" then detail = tostring(item.detail) end
                end
                test.not_nil(detail)
                test.is_true(tostring(detail):find("attempt spec is unreadable", 1, true) ~= nil, tostring(detail))
                local recorded = assert(db:query("SELECT identity_json FROM bee_attempts WHERE attempt_id = ?", {id}))[1]
                local identity = assert(bounds.object(json.decode(tostring(recorded.identity_json))))
                local inspected = assert(bounds.object(daemon.inspect("container", tostring(identity.backend_ref))))
                test.is_false(assert(bounds.object(inspected.State)).Running == true)
            end)
            assert(db:execute("UPDATE bee_attempt_texts SET body = ? WHERE attempt_id = ? AND part = 'spec'", {original, id}))
            db:release()
            call("reconcile", {attempt_id = id})
            call("stop", {attempt_id = id, mode = "forced"})
            call("cleanup", {attempt_id = id})
            completion.join(started.runner)
            if not ok then error(tostring(failure)) end
        end)
    end)
end
local function input_tests()
    test.describe("Docker placement stdin", function()
        configure()
        for index, input in ipairs({"literal 'quotes' $(no-substitution)\n", ""}) do
            local title = index == 1 and "delivers quoted initial input and EOF to a real Docker child"
                or "gives an argv-based batch provider immediate EOF for empty input"
            test.it(title, function()
                local id = "docker-stdin-" .. tostring(index) .. "-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
                local selected = request(id)
                local expected = index == 1 and "\nEOF_OK" or "EMPTY_EOF_OK"
                selected.launch.argv = {"-c", index == 1 and "cat; printf '\\nEOF_OK'" or "cat; printf EMPTY_EOF_OK"}
                selected.launch.stdin = input
                selected.launch.stdin_eof = true
                local watch = completion.listen()
                local ok, failure = pcall(function()
                    value(call("prepare", {spec = selected}))
                    completion.attach(watch, placement_call, id)
                    value(call("start", {attempt_id = id}))
                    local stdout = ""
                    completion.wait(watch, placement_call, id, true, function(output: protocol.Output)
                        if output.stream == "stdout" then stdout = stdout .. (output.data or "") end
                    end)
                    test.eq(stdout, input .. expected)
                end)
                local cleaned, cleanup_error = pcall(function() completion.cleanup(placement_call, id) end)
                completion.close(watch)
                if not ok then error(tostring(failure)) end
                if not cleaned then error(tostring(cleanup_error)) end
            end)
        end
    end)
end
local function evidence_count(id: string, kind: string): integer
    local db = assert(store.open())
    local rows = assert(db:query("SELECT COUNT(*) AS count FROM " .. LOG .. " WHERE attempt_id = ? AND kind = ?", {id, kind}))
    db:release()
    return rows[1].count
end
local function requested(id: string): integer return evidence_count(id, "docker.cleanup_requested") end
local function removed(id: string): integer return evidence_count(id, "docker.removed") end
local function cleanup_tests()
    test.describe("Docker cleanup ownership", function()
        configure()
        test.it("joins concurrent cleanup callers, preserves failure, and removes once on the next request", function()
            local id = "docker-cleanup-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            local selected = request(id)
            selected.launch.argv = {"-c", "printf DONE"}
            selected.launch.stdin, selected.launch.stdin_eof = "", true
            local held = assert(process.listen("bee.test.docker.cleanup", {message = true}))
            local snapshots = assert(process.listen("bee.test.docker.cleanup.snapshot", {message = true}))
            local outcomes = assert(process.listen("bee.test.docker.cleanup.outcome", {message = true}))
            assert(process.registry.register("bee.test.docker.cleanup"))
            assert(process.registry.register("bee.test.docker.cleanup.outcome"))
            local changes = assert(cdc.stream("bee:changes", {tables = {"bee_attempts"}, ops = {"update"}}))
            local source = assert(changes:channel())
            local watch = completion.listen()
            local owner: string? = nil
            local release_topic = "bee.test.docker.cleanup.release"
            local ok, failure = pcall(function()
                value(call("prepare", {spec = selected}))
                completion.attach(watch, placement_call, id)
                value(call("start", {attempt_id = id}))
                completion.wait(watch, placement_call, id, true, nil)
                owner = tostring(assert((held:receive())):from())
                local finished = channel.new(2) :: channel.Channel<service.Reply>
                coroutine.spawn(function() finished:send(call("cleanup", {attempt_id = id}, nil,
                    {["bee.test.docker.cleanup.snapshot"] = tostring(process.pid())})) end)
                coroutine.spawn(function() finished:send(call("cleanup", {attempt_id = id})) end)
                local snapshot = assert((snapshots:receive()))
                while true do
                    local db = assert(store.open())
                    local rows = assert(db:query("SELECT COUNT(*) AS count FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'docker.cleanup_requested'", {id}))
                    db:release()
                    if rows[1].count == 2 then break end
                    assert((source:receive()))
                end
                process.registry.unregister("bee.test.docker.cleanup")
                assert(process.send(assert(owner), "bee.test.docker.cleanup.release", {fail = true}))
                release_topic = "bee.test.docker.cleanup.continue"
                local outcome = assert((outcomes:receive()))
                test.eq(tostring(outcome:from()), owner)
                assert(process.send(tostring(snapshot:from()), "bee.test.docker.cleanup.resume", {}))
                for _ = 1, 2 do
                    local failed = assert((finished:receive()))
                    test.eq(failed.ok, false)
                    test.eq(failed.error and failed.error.code, "UNAVAILABLE")
                    test.eq(failed.error and failed.error.message, "fixture cleanup refusal")
                end
                process.registry.unregister("bee.test.docker.cleanup.outcome")
                assert(process.send(tostring(outcome:from()), "bee.test.docker.cleanup.continue", {}))
                owner = nil
                test.eq(value(call("cleanup", {attempt_id = id})).cleanup_state, "complete")
                local db = assert(store.open())
                local rows = assert(db:query("SELECT COUNT(*) AS count FROM " .. LOG .. " WHERE attempt_id = ? AND kind = 'docker.removed'", {id}))
                db:release()
                test.eq(rows[1].count, 1)
            end)
            process.registry.unregister("bee.test.docker.cleanup")
            process.registry.unregister("bee.test.docker.cleanup.outcome")
            if owner then process.send(owner, release_topic, {}) end
            changes:close(); process.unlisten(held); process.unlisten(snapshots); process.unlisten(outcomes); completion.close(watch)
            if not ok then error(tostring(failure)) end
        end)
        test.it("removes an exited container once its runner ends, with no cleanup request", function()
            local id = "docker-runner-end-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            local selected = request(id)
            selected.launch.argv = {"-c", "printf DONE"}
            selected.launch.stdin, selected.launch.stdin_eof = "", true
            selected.environment.BEE_TEST_RETENTION_CONTROLLER = tostring(process.pid())
            local armed = assert(process.listen("bee.test.retention.armed", {message = true}))
            local runner_held = assert(process.listen("bee.test.docker.runner_held", {message = true}))
            local held = assert(process.listen("bee.test.docker.cleanup", {message = true}))
            assert(process.registry.register("bee.test.docker.runner_held"))
            assert(process.registry.register("bee.test.docker.cleanup"))
            local watch = completion.listen()
            local owner: string? = nil
            local ok, failure = pcall(function()
                value(call("prepare", {spec = selected}))
                completion.attach(watch, placement_call, id)
                value(call("start", {attempt_id = id}))
                local runner: string? = nil
                local awaited = false
                while not runner or not awaited do
                    local received = channel.select({armed:case_receive(), runner_held:case_receive()})
                    assert(received.ok)
                    local message = received.value
                    local point = bounds.object(message:payload():data())
                    if received.channel == armed and point and point.attempt_id == id then runner = tostring(message:from()) end
                    if received.channel == runner_held and point and point.attempt_id == id then awaited = true end
                end
                process.registry.unregister("bee.test.docker.runner_held")
                assert(process.send(assert(runner), "bee.test.retention.expire", {}))
                owner = tostring(assert((held:receive())):from())
                test.eq(requested(id), 0)
                process.registry.unregister("bee.test.docker.cleanup")
                assert(process.send(assert(owner), "bee.test.docker.cleanup.release", {}))
                owner = nil
                completion.join(runner)
                test.eq(value(call("cleanup", {attempt_id = id})).cleanup_state, "complete")
                test.eq(removed(id), 1)
            end)
            process.registry.unregister("bee.test.docker.runner_held")
            process.registry.unregister("bee.test.docker.cleanup")
            if owner then process.send(owner, "bee.test.docker.cleanup.release", {}) end
            process.unlisten(armed); process.unlisten(runner_held); process.unlisten(held); completion.close(watch)
            if not ok then
                pcall(function() completion.cleanup(placement_call, id) end)
                error(tostring(failure))
            end
        end)
        test.it("leaves no container once the runner service cancels the runner of a live session at node stop", function()
            local id = "docker-node-stop-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            value(call("prepare", {spec = request(id)}))
            local runner = assert(running(id).runner)
            local held = assert(process.listen("bee.test.docker.cleanup", {message = true}))
            local owner: string? = nil
            local ok, failure = pcall(function()
                local found = assert(service.find(assert(service.load({attempt_id = id}, true))))
                test.eq(found.state, "running")
                assert(process.registry.register("bee.test.docker.cleanup"))
                local exits = assert(process.events())
                assert(process.monitor(runner))
                -- The runner service cancels each runner it adopted.
                assert(process.cancel(runner, "runner service stopping"))
                owner = tostring(assert((held:receive())):from())
                test.eq(requested(id), 0)
                process.registry.unregister("bee.test.docker.cleanup")
                assert(process.send(assert(owner), "bee.test.docker.cleanup.release", {}))
                owner = nil
                while true do
                    local event = assert((exits:receive()))
                    if event.kind == process.event.EXIT and tostring(event.from) == runner then break end
                end
                process.unmonitor(runner)
                test.eq(value(call("cleanup", {attempt_id = id})).cleanup_state, "complete")
                test.eq(removed(id), 1)
                local inspected, inspect_error = daemon.inspect("container", found.backend_ref)
                test.is_nil(inspect_error)
                test.is_nil(inspected)
            end)
            process.registry.unregister("bee.test.docker.cleanup")
            if owner then process.send(owner, "bee.test.docker.cleanup.release", {}) end
            process.unlisten(held)
            if not ok then
                pcall(function() completion.cleanup(placement_call, id) end)
                error(tostring(failure))
            end
        end)
        test.it("removes, in the pass that observes it, a container that exits after its runner is gone", function()
            local id = "docker-runner-gone-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            value(call("prepare", {spec = request(id)}))
            local started = running(id)
            local swept = assert(process.listen("bee.test.docker.sweep", {message = true}))
            local held = assert(process.listen("bee.test.docker.cleanup", {message = true}))
            local sweeper: string? = nil
            local owner: string? = nil
            local ok, failure = pcall(function()
                local found = assert(service.find(assert(service.load({attempt_id = id}, true))))
                test.eq(found.state, "running")
                -- A supervision pass that has seen the container alive is
                -- held at its end; the container exits meanwhile, so exactly
                -- one later pass observes the exit.
                assert(process.registry.register("bee.test.docker.sweep"))
                local runner = assert(started.runner)
                local exits = assert(process.events())
                assert(process.monitor(runner))
                assert(process.terminate(runner))
                while true do
                    local event = assert((exits:receive()))
                    if event.kind == process.event.EXIT and tostring(event.from) == runner then break end
                end
                process.unmonitor(runner)
                sweeper = tostring(assert((swept:receive())):from())
                daemon.command({"docker", "--host", "unix:///var/run/docker.sock", "kill", found.backend_ref})
                assert(daemon.command({"docker", "--host", "unix:///var/run/docker.sock", "wait", found.backend_ref}))
                assert(process.registry.register("bee.test.docker.cleanup"))
                assert(process.send(assert(sweeper), "bee.test.docker.sweep.release", {}))
                sweeper = nil
                -- The next pass observes the exit and removes the container
                -- before it ends.
                local first = channel.select({held:case_receive(), swept:case_receive()})
                assert(first.ok)
                if first.channel == swept then sweeper = tostring(first.value:from()) end
                test.eq(first.channel == held and "removal" or "pass ended", "removal")
                owner = tostring(first.value:from())
                test.eq(requested(id), 0)
                process.registry.unregister("bee.test.docker.cleanup")
                assert(process.send(assert(owner), "bee.test.docker.cleanup.release", {}))
                owner = nil
                sweeper = tostring(assert((swept:receive())):from())
                process.registry.unregister("bee.test.docker.sweep")
                assert(process.send(assert(sweeper), "bee.test.docker.sweep.release", {}))
                sweeper = nil
                test.eq(value(call("cleanup", {attempt_id = id})).cleanup_state, "complete")
                test.eq(removed(id), 1)
                local inspected, inspect_error = daemon.inspect("container", found.backend_ref)
                test.is_nil(inspect_error)
                test.is_nil(inspected)
            end)
            process.registry.unregister("bee.test.docker.sweep")
            process.registry.unregister("bee.test.docker.cleanup")
            if sweeper then process.send(sweeper, "bee.test.docker.sweep.release", {}) end
            if owner then process.send(owner, "bee.test.docker.cleanup.release", {}) end
            process.unlisten(swept); process.unlisten(held)
            if not ok then
                pcall(function() completion.cleanup(placement_call, id) end)
                error(tostring(failure))
            end
        end)
    end)
end
local function readiness_tests()
    test.describe("Docker placement readiness", function()
        configure()
        test.it("reports image and runtime readiness without starting a container", function()
            local reply = call("capabilities", {placement_profile_ref = PROFILE, runtime_name = "claude"})
            test.is_true(reply.ok)
            local report = reply.value
            test.is_true(report.image_readiness.present)
            test.is_false(report.image_readiness.runtime_present)
        end)
    end)
end
local function home_tests()
    test.describe("Saved Docker profile homes", function()
        configure()
        test.it("persists across launches, isolates profiles, excludes launch secrets, resets and deletes", function()
            local workspace = "saved-profile-workspace"
            local client = funcs.new():with_actor(security.new_actor("dockerhome-person")):with_scope(security.new_scope({
                assert(security.policy("bee.tests.harness.profiles:test_call")), assert(security.policy("bee.tests.harness.profiles:test_read")),
                assert(security.policy("bee.tests.harness.profiles:test_write"))}))
            local function profile_call(operation: string, id: string, revision: integer): {[string]: unknown}
                local input: {[string]: unknown} = {operation = operation, workspace_id = workspace, profile_id = id,
                    expected_revision = revision, idempotency_key = id .. ":" .. operation .. ":" .. tostring(revision)}
                if operation == "put" then input.profile = {schema_revision = "bee.agent-profile@3", name = "Docker home " .. id:sub(-1),
                    definition_ref = "bee.driver.codex.profiles:research_batch", driver_binding_ref = "bee.drivers.codex.binding:binding",
                    provider = {}, bee = {mcp = {}}, placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}} end
                local raw, err = client:call("bee.harness.binding:call", input)
                test.is_nil(err)
                local reply = assert(bounds.object(raw))
                test.is_true(reply.ok == true, tostring(reply.message or (bounds.object(reply.error) or {}).message))
                return assert(bounds.object(reply.value))
            end
            local prefix = "dockerhome-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            local alpha, beta = prefix .. "-a", prefix .. "-b"
            local first, second = profile_call("put", alpha, 0), profile_call("put", beta, 0)
            local source = "bee.tests.credentials:codex_login_fixture"
            local sources = assert(registry.get("bee.credentials.env:credential_sources"))
            local rows = principals.objects(sources.data.sources)
            rows[#rows + 1] = {ref = source, workspace_id = workspace, audience = OWNER, provider = "codex", projection_kinds = {"file"}, path = ".codex/auth.json", write_back = true}
            sources.data.sources = rows
            local changes = registry.snapshot():changes()
            changes:update(sources)
            local format = assert(registry.get("bee.drivers.codex.credentials:credential_format"))
            format.data.file.initialize = {{path = ".codex/state.json", content = '{"theme":"light"}'}}
            changes:update(format)
            for _, ref in ipairs({"bee.credentials.security:credential_file_policy", "bee.credentials.security:credential_file_write_policy"}) do
                local entry = assert(registry.get(ref))
                entry.data.policy.resources = {source}
                changes:update(entry)
            end
            assert(changes:apply())
            local seeded, seed_error = daemon.command({"/bin/sh", "-c", [[mkdir -p .wippy/codex-login-fixture/.codex; printf '%s' '{"fixture":"fixture-broker-token"}' > .wippy/codex-login-fixture/.codex/auth.json]]})
            test.is_nil(seed_error); test.not_nil(seeded)
            local credential_client = funcs.new():with_actor(principals.actor(OWNER, workspace)):with_scope(security.new_scope({
                assert(security.policy("bee.tests.placement.native:client_test_policy")),
                assert(security.policy("bee.credentials.security:credential_manage_policy")), assert(security.policy("bee.credentials.security:credential_issue_policy"))}))
            local function credential(method: string, input: {[string]: unknown}): {[string]: unknown}
                local raw, err = credential_client:call("bee.credentials.binding:" .. method, input)
                test.is_nil(err)
                local reply = principals.reply(raw)
                test.is_true(reply.ok, tostring(reply.error and reply.error.message))
                return assert(bounds.object(reply.value))
            end
            credential("define", {workspace_id = workspace, name = "dockerhome-login", provider = "codex", source = {kind = "fs_directory", ref = source}})
            local index = 0
            local function launch(saved: {[string]: unknown}, script: string): (string, string)
                index = index + 1
                local id = prefix .. "-launch-" .. tostring(index)
                local selected = request(id)
                selected.workspace_id = workspace
                local projection = credential("select", {workspace_id = workspace, name = "dockerhome-login"})
                selected.secrets = {projection}
                selected.authority_grant_id = assert(bounds.id(saved.grant_id))
                selected.launch.argv = {"-c", "set -eu; grep -q fixture-broker-token \"$HOME/.codex/auth.json\"; " .. script}
                selected.launch.stdin, selected.launch.stdin_eof = "fixture-broker-token", true
                selected.launch.provider_home = {provider = "codex", private = true, variable = "CODEX_HOME", directory = ".codex",
                    files = {{source_path = ".codex/auth.json", path = ".codex/auth.json", kind = "login", optional = true, write_back = true},
                        {path = ".codex/state.json", kind = "state", optional = false, write_back = false}}}
                local db = assert(store.open())
                local name = assert(profile_home.selected(db, selected))
                db:release()
                local watch = completion.listen()
                local output = ""
                local ok, failure = pcall(function()
                    value(call("prepare", {spec = selected}))
                    local blocked = client:call("bee.harness.binding:call", {operation = "reset_home", workspace_id = workspace,
                        profile_id = saved.profile_id, expected_revision = saved.revision, idempotency_key = id .. ":busy-reset"})
                    local refusal = assert(bounds.object(blocked))
                    test.eq(refusal.ok, false)
                    test.eq(refusal.code, "UNAVAILABLE")
                    completion.attach(watch, placement_call, id)
                    value(call("start", {attempt_id = id}))
                    completion.wait(watch, placement_call, id, true, function(item: protocol.Output)
                        if item.stream == "stdout" then output = output .. (item.data or "") end
                    end)
                end)
                local cleaned, cleanup_error = pcall(function() completion.cleanup(placement_call, id) end)
                completion.close(watch)
                if not ok then error(tostring(failure)) end
                if not cleaned then error(tostring(cleanup_error)) end
                return output, name
            end
            local output, name = launch(first, [[test "$(cat)" = fixture-broker-token; grep -q light "$HOME/.codex/state.json"; printf dark > "$HOME/.codex/state.json"; printf history > "$HOME/history"; mkdir "$HOME/sessions"; printf session > "$HOME/sessions/one"; printf settings > "$HOME/settings"; if printf forbidden > "$HOME/.codex/auth.json" 2>/dev/null; then exit 9; fi; printf FIRST]])
            test.eq(output, "FIRST")
            local again, same = launch(first, [[grep -q dark "$HOME/.codex/state.json"; cat "$HOME/history" "$HOME/sessions/one" "$HOME/settings"]])
            test.eq(again, "historysessionsettings"); test.eq(name, same)
            local isolated, other = launch(second, [[test ! -e "$HOME/history"; test ! -e "$HOME/settings"; printf ISOLATED]])
            test.eq(isolated, "ISOLATED"); test.is_true(name ~= other)
            local image = assert(profiles.resolve(registry.snapshot(), PROFILE)).profile.image_ref
            local checked, check_error = daemon.command({"docker", "--host", "unix:///var/run/docker.sock", "run", "--rm", "--network", "none", "--read-only",
                "--mount", "type=volume,source=" .. name .. ",target=/state,readonly", "--entrypoint", "/bin/sh", assert(image), "-c",
                "test ! -s /state/.codex/auth.json && test ! -s /state/.bee-stdin && ! grep -R -l fixture-broker-token /state && printf CLEAN"})
            test.is_nil(check_error); test.eq(checked, "CLEAN")
            first = profile_call("reset_home", alpha, 1)
            local empty, reset_name = launch(first, [[test ! -e "$HOME/history"; test ! -e "$HOME/sessions"; test ! -e "$HOME/settings"; printf EMPTY]])
            test.eq(empty, "EMPTY"); test.eq(reset_name, name)
            profile_call("remove", alpha, 2)
            local _, _, absent = daemon.request("GET", "/volumes/" .. name)
            test.eq(absent, true)
            profile_call("remove", beta, 1)
            local _, _, other_absent = daemon.request("GET", "/volumes/" .. other)
            test.eq(other_absent, true)
        end)
    end)
end
-- A session whose agent runs in a container, stopped by the operations an
-- agent's tools and the Agents window call.
local function session_tests()
    test.describe("Docker session control", function()
        configure()
        local workspace = string.rep("d", 32)
        local owner = "bee.application:" .. workspace .. ":docker-session"
        local journal = threads.principal(owner, {"bee.threads.security:sessions_owner"}, workspace)
        local tools = security.new_scope({assert(security.policy("bee.security.gateway:gateway_tool_session_policy"))})
        local function owned(method: string, input: unknown): service.Reply return call(method, input, owner) end
        local function ask(actor: string, method: string, input: {[string]: unknown})
            input.operation_key = threads.key()
            local raw, call_error = funcs.new():with_actor(principals.actor(actor, workspace)):with_scope(tools):call("bee.threads.sessions.binding:" .. method, input)
            test.is_nil(call_error, tostring(call_error))
            local reply = assert(bounds.object(raw))
            local fault = bounds.object(reply.error)
            test.is_true(reply.ok == true, method .. ": " .. tostring(fault and fault.message))
        end
        -- with_turn runs a case on a session whose container works on a turn.
        local function with_turn(name: string, case: (string, string, string) -> ())
            local id = "docker-session-" .. name .. "-" .. tostring(process.pid()):gsub("[^A-Za-z0-9-]", "-")
            local binding = assert(bounds.object(assert(registry.get("bee.placement.docker.binding:binding")).data))
            local contract = assert(bounds.object(assert(bounds.array(binding.contracts, 4))[1]))
            local opened = threads.value(journal:call("session_create", {operation_key = threads.key(), route = {delivery = "hook", provider = "claude",
                definition = "docker-session", placement_methods = contract.methods}}))
            local session = tostring(opened.session)
            local spec_value = request(id)
            spec_value.owner_id = owner
            value(owned("prepare", {spec = spec_value}))
            threads.value(journal:call("session_attach", {session = session, attempt_id = id, operation_key = threads.key()}))
            local work = threads.value(journal:call("work_send", {session = session, input = "keep working", operation_key = threads.key()}))
            local turn = threads.value(journal:call("turn_reserve", {session = session, operation_key = threads.key()}))
            threads.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = turn.input_digest,
                checkpoint = {attempt_id = id}, operation_key = threads.key()}))
            local started = running(id, nil, owner)
            local ok, failure = pcall(case, id, session, tostring(work.work))
            owned("stop", {attempt_id = id, mode = "forced"})
            owned("cleanup", {attempt_id = id})
            completion.join(started.runner)
            if not ok then error(tostring(failure)) end
        end
        test.it("closes a session its owner closes once its container has stopped", function()
            with_turn("close", function(id: string, session: string, work: string)
                ask(owner, "close", {session = session})
                test.eq(value(owned("reconcile", {attempt_id = id})).execution_state, "exited")
                test.eq(threads.value(journal:call("session_describe", {session = session})).state, "closed")
                test.eq(threads.value(journal:call("work_describe", {work = work})).phase, "settled")
            end)
        end)
        test.it("cancels the work an agent of the workspace cancels by stopping its container", function()
            with_turn("cancel", function(id: string, _: string, work: string)
                ask("bee.test.docker.agent", "cancel", {work = work})
                local described = threads.value(journal:call("work_describe", {work = work}))
                local doubt = bounds.object(described.uncertainty)
                test.is_nil(doubt, tostring(doubt and doubt.summary))
                test.eq(value(owned("reconcile", {attempt_id = id})).execution_state, "exited")
                test.eq(described.phase, "settled")
                test.eq(assert(bounds.object(described.result)).state, "cancelled")
            end)
        end)
    end)
end
local function isolated_cases(definition: () -> ())
    local cases = test.run_cases(definition)
    return function(options)
        local originals: {[string]: unknown} = {}
        for _, ref in ipairs({"bee.node:folder_roots",
            POLICY, "bee.harness.launch:harness_activation", "bee.tests.placement.docker:executor", "bee.credentials.env:credential_sources",
            "bee.credentials.security:credential_file_policy", "bee.credentials.security:credential_file_write_policy", "bee.drivers.codex.credentials:credential_format"}) do
            originals[ref] = assert(registry.get(ref)).data
        end
        local ok, result = pcall(cases, options)
        local changes = assert(registry.snapshot()):changes()
        for ref, data in pairs(originals) do
            local entry = assert(registry.get(ref))
            entry.data = data
            changes:update(entry)
        end
        assert(changes:apply())
        if not ok then error(tostring(result)) end
        return result
    end
end
return {home = isolated_cases(home_tests), run = isolated_cases(run), boundary = isolated_cases(boundary), input = isolated_cases(input_tests), cleanup = isolated_cases(cleanup_tests), readiness = isolated_cases(readiness_tests), session = isolated_cases(session_tests), creator = creator}

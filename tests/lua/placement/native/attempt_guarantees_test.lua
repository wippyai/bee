-- MIT. What a person relies on when a native attempt starts, stops and
-- resumes: one child per key, a revoke that reaches the child whatever became
-- of its notice, and a sign-out that lasts.
local test = require("test")
local bounds = require("bounds")
local json = require("json")
local principals = require("principals")
local service = require("service")
local homes = require("homes")
local channel = require("channel")
local funcs = require("funcs")
local process = require("process")
local security = require("security")
local time = require("time")
local protocol = require("protocol")
local placement_decode = require("placement_decode")
local store = require("store")
local arrange = require("arrange")
local grants = require("grants")
local launch_environment = require("launch_environment")
local native_fixture = require("native_fixture")
local OWNER = native_fixture.OWNER

local function state_of(attempt_id: string): string
    return native_fixture.attempt_of({ok = true, value = native_fixture.value(native_fixture.call(OWNER, "status", {attempt_id = attempt_id})).attempt}).execution_state
end

local function ended(attempt_id: string)
    if not native_fixture.wait_for(function() return state_of(attempt_id) == "exited" end, 15000) then
        error("attempt " .. attempt_id .. " did not exit: " .. state_of(attempt_id))
    end
end

local function prepare(request: {[string]: unknown}): string
    return native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request)).attempt_id
end

local function start(attempt_id: string): string
    return native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = attempt_id})).execution_state
end

-- lost leaves an attempt as a Bee that died between creating the child and
-- recording it does: claimed by a runner that is gone, with no identity.
local function lost(attempt_id: string): string
    local runner = tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff0}")
    local db = assert(store.open())
    assert(arrange.put(db, attempt_id, {execution = "starting", fields = {runner_pid = runner},
        evidence = {kind = "runner.started", detail = "claimed"}}).ok)
    assert(arrange.put(db, attempt_id, {spawn = "intended", evidence = {kind = "child.creating", detail = "executor process start"}}).ok)
    db:release()
    return runner
end

local function define_tests()
    test.describe("Native attempt guarantees", function()
        test.it("runs one child when the same request is prepared and started twice at once", function()
            local mark = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("starts")
            local request = native_fixture.launch({"sh", "-c", "echo run >> '" .. mark .. "'"}, "direct_process")
            local client = native_fixture.caller(OWNER, nil)
            local prepares = {assert(client:async("bee.tests.placement:record", {spec = assert(native_fixture.resolved(request))})), assert(client:async("bee.tests.placement:record", {spec = assert(native_fixture.resolved(request))}))}
            local ids: {string} = {}
            for index, future in ipairs(prepares) do
                ids[index] = native_fixture.attempt_of(principals.reply(native_fixture.await(future))).attempt_id
            end
            test.eq(ids[1], ids[2])
            local starts = {assert(client:async("bee.placement.native.binding:start", {attempt_id = ids[1]})), assert(client:async("bee.placement.native.binding:start", {attempt_id = ids[1]}))}
            for _, future in ipairs(starts) do native_fixture.await(future) end
            ended(ids[1])
            test.eq(native_fixture.shell("wc -l < '" .. mark .. "'"):match("%d+"), "1")
            local moved: {[string]: unknown} = {}
            for name, item in pairs(request) do moved[name] = item end
            moved.resources = {{name = "project", root_ref = native_fixture.ROOT, subpath = "", access = "read", purpose = "project"}}
            local refused = native_fixture.call(OWNER, "prepare", moved)
            test.eq(refused.error and refused.error.code, "CONFLICT", "the same key asks for another folder")
        end)

        test.it("starts nothing in a work folder replaced by a link out of its granted root", function()
            local base = native_fixture.shell("pwd"):gsub("\n$", "")
            local name = native_fixture.fresh("folder")
            local folder, outside = base .. "/placement-project/" .. name, base .. "/" .. name .. "-outside"
            native_fixture.shell("mkdir '" .. folder .. "' '" .. outside .. "'")
            local request = native_fixture.launch({"sh", "-c", "echo ran > ran"}, "process_group")
            assert(principals.objects(request.resources)[1]).subpath = name
            local attempt_id = native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request)).attempt_id
            native_fixture.shell("rmdir '" .. folder .. "' && ln -s '" .. outside .. "' '" .. folder .. "'")
            test.eq(native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = attempt_id})).execution_state, "start_failed")
            test.eq(native_fixture.shell("ls '" .. outside .. "'"), "")
        end)

        test.it("starts nothing once any folder it may reach was replaced, also one only its tools use", function()
            local base = native_fixture.shell("pwd"):gsub("\n$", "") .. "/placement-project/"
            local name = native_fixture.fresh("files")
            native_fixture.shell("mkdir '" .. base .. name .. "'")
            local request = assert((native_fixture.resolved(native_fixture.launch({"sh", "-c", "true"}, "process_group"))))
            request.profile_grants = {{workspace_id = "files", name = "files", root_ref = native_fixture.ROOT, subpath = name, access = "read"}}
            test.is_nil((launch_environment.record_folders(request)))
            test.not_nil(request.profile_grants[1].folder)
            test.is_nil(launch_environment.folders_changed(request))
            native_fixture.shell("mv '" .. base .. name .. "' '" .. base .. name .. ".old' && mkdir '" .. base .. name .. "'")
            test.contains(tostring(launch_environment.folders_changed(request)), "folder files was replaced")
            native_fixture.shell("rmdir '" .. base .. name .. "' && ln -s / '" .. base .. name .. "'")
            local refused = tostring((launch_environment.record_folders(request)))
            -- Tools that walk the run's folder follow links: none to the machine root stays.
            native_fixture.shell("rm '" .. base .. name .. "'")
            test.eq(refused, "DENIED", "a folder outside its root, however it is spelled")
        end)

        test.it("ends an attempt whose folder grant expires as one whose grant is revoked", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "process_group"))
            test.eq(start(attempt_id), "running")
            native_fixture.resource_call("expire", {grant_id = attempt_id .. ":folder:1"})
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "grant.expired"))
            ended(attempt_id)
        end)

        test.it("keeps the folders of an agent whose end is unproven listed until the person clears it", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local db = assert(store.open())
            local function kept(): integer
                local tx = assert(db:begin())
                assert(grants.forget_attempts(tx, 1024))
                assert(tx:commit())
                return #assert(db:query("SELECT 1 FROM bee_approval_grants WHERE requester_id = ?", {attempt_id}))
            end
            assert(arrange.put(db, attempt_id, {execution = "uncertain", evidence = {kind = "test.lost", detail = "nobody saw it end"}}).ok)
            test.eq(kept(), 1)
            assert(arrange.put(db, attempt_id, {execution = "exited", cleanup = "complete", fields = {exit_source = "person"}, evidence = {kind = "test.cleared", detail = "the person cleared it"}}).ok)
            test.eq(kept(), 0)
            db:release()
        end)

        test.it("stays open while processes its ended agent started still run in its group", function()
            local holders = native_fixture.holder_watch()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "exec 9>'" .. holders.path .. "'; sleep 6 >/dev/null 2>&1 </dev/null & exit 0"}, "process_group"))
            start(attempt_id)
            native_fixture.wait_for(function() return native_fixture.has(native_fixture.kinds(attempt_id), "child.left_group") or state_of(attempt_id) == "exited" end, 4000)
            test.neq(state_of(attempt_id), "exited")
            test.eq(native_fixture.call(OWNER, "cleanup", {attempt_id = attempt_id}).ok, false, "its home stays while they run")
            test.is_true(holders.wait(15000))
            test.is_true(native_fixture.wait_for(function() return state_of(attempt_id) == "exited" end, 5000))
        end)

        test.it("ends what an agent left behind when the person clears it, and what a stopped agent leaves at once", function()
            local function leaving(command: string): string
                local attempt_id = prepare(native_fixture.launch({"sh", "-c", command}, "process_group"))
                start(attempt_id)
                return attempt_id
            end
            local left = leaving("sleep 300 >/dev/null 2>&1 </dev/null & exit 0")
            test.is_true(native_fixture.wait_for(function() return native_fixture.has(native_fixture.kinds(left), "child.left_group") end, 4000))
            local raw, call_error = native_fixture.caller(OWNER, nil, {"bee.harness.security:attempt_clear_policy"}):call("bee.placement.native.binding:clear", {attempt_id = left})
            test.is_nil(call_error)
            test.eq(native_fixture.attempt_of(principals.reply(raw)).execution_state, "exited")
            local stopped = leaving("(trap '' TERM; exec sleep 300) >/dev/null 2>&1 </dev/null & exec tail -f /dev/null")
            native_fixture.call(OWNER, "stop", {attempt_id = stopped})
            ended(stopped)
        end)

        test.it("ends what an agent left behind when a folder it rested on is revoked", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "sleep 300 >/dev/null 2>&1 </dev/null & exit 0"}, "process_group"))
            start(attempt_id)
            test.is_true(native_fixture.wait_for(function() return native_fixture.has(native_fixture.kinds(attempt_id), "child.left_group") end, 4000))
            native_fixture.resource_call("revoke", {grant_id = attempt_id .. ":folder:1"})
            native_fixture.value(service.sweep())
            ended(attempt_id)
        end)

        test.it("gives a session back whose leftover processes no signal ends only on the person's explicit word, and keeps saying so", function()
            local session_ref = native_fixture.fresh("stuck-session")
            local attempt_id = prepare(native_fixture.retained_launch(OWNER, session_ref, "first"))
            -- A group whose only member ended and was never reaped: no signal
            -- empties it while its parent lives.
            local mark = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("stuck")
            native_fixture.shell("setsid sh -c 'setsid sh -c \"echo \\$\\$ > " .. mark .. "; exit 0\" & echo $$ > " .. mark .. ".parent; exec sleep 60' >/dev/null 2>&1 </dev/null & while [ ! -s " .. mark .. " ] || [ ! -s " .. mark .. ".parent ]; do sleep 0.05; done")
            local group = assert(math.tointeger(tonumber((native_fixture.shell("cat " .. mark):gsub("%s", "")))))
            local db = assert(store.open())
            assert(arrange.put(db, attempt_id, {execution = "stopping", spawn = "seen", fields = {pid = group, pgid = group, exit_source = "terminal", exit_code = 0},
                evidence = {kind = "child.left_group", detail = "left"}}).ok)
            db:release()
            local function clear(leave: boolean?): service.Reply
                local raw, call_error = native_fixture.caller(OWNER, nil, {"bee.harness.security:attempt_clear_policy"}):call("bee.placement.native.binding:clear", {attempt_id = attempt_id, leave = leave})
                test.is_nil(call_error)
                return principals.reply(raw)
            end
            local refused = clear(nil)
            test.eq(refused.error and refused.error.code, "CONFLICT")
            test.eq(state_of(attempt_id), "stopping")
            local released = clear(true)
            native_fixture.shell("kill $(cat " .. mark .. ".parent)")
            test.eq(native_fixture.attempt_of(released).execution_state, "exited")
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "person.left_running"))
            local liveness = assert(bounds.object(native_fixture.value(native_fixture.call(OWNER, "status", {attempt_id = attempt_id})).liveness))
            test.is_false(liveness.observed)
            test.contains(tostring(liveness.detail), "may still run")
            native_fixture.attempt_of(native_fixture.call(OWNER, "cleanup", {attempt_id = attempt_id}))
            native_fixture.call(OWNER, "stop", {attempt_id = prepare(native_fixture.retained_launch(OWNER, session_ref, "second"))})
        end)

        test.it("ends an attempt whose group its child did not lead, and keeps one open whose group nobody recorded", function()
            local other = assert(math.tointeger(tonumber((native_fixture.shell("ps -o pgid= -p $$"):gsub("%s", "")))))
            local db = assert(store.open())
            local function run(fields: {[string]: unknown}, execution: string): string
                local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
                assert(arrange.put(db, attempt_id, {execution = execution, spawn = "seen", fields = fields, evidence = {kind = "test.arranged", detail = "arranged"}}).ok)
                return attempt_id
            end
            local foreign = run({runner_pid = tostring(process.pid())}, "running")
            test.is_true(service.finish_child(db, foreign, {pid = other + 1, pgid = other, exit_code = 0, exit_source = "runner"}, "exit code 0", false).ok)
            test.eq(state_of(foreign), "exited")
            local unnamed = run({exit_source = "terminal", exit_code = 0}, "stopping")
            db:release()
            native_fixture.call(OWNER, "stop", {attempt_id = unnamed, mode = "forced"})
            test.eq(state_of(unnamed), "stopping")
            local raw = native_fixture.caller(OWNER, nil, {"bee.harness.security:attempt_clear_policy"}):call("bee.placement.native.binding:clear", {attempt_id = unnamed, leave = true})
            test.eq(native_fixture.attempt_of(principals.reply(raw)).execution_state, "exited")
        end)

        test.it("keeps the row of an attempt to its state, whatever it runs and however long its log is", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", ": " .. string.rep("x", 20000)}, "process_group"))
            local db = assert(store.open())
            for _ = 1, 64 do assert(store.transition(db, attempt_id, {change = "note", evidence = {kind = "test.note", detail = string.rep("n", 1000)}}).ok) end
            local row = assert(db:query("SELECT * FROM bee_attempts WHERE attempt_id = ?", {attempt_id}))[1]
            db:release()
            test.is_true(#assert(json.encode(row)) < 4096, "a change of state stays small")
        end)

        test.it("keeps a forced stop forced, whoever asks again", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local db = assert(store.open())
            assert(arrange.put(db, attempt_id, {execution = "running", evidence = {kind = "test.running", detail = "runs"}}).ok)
            for _, mode in ipairs({"cooperative", "forced", "cooperative"}) do
                assert(store.transition(db, attempt_id, {change = "stop", facts = {stop_mode = mode}, evidence = {kind = "stop.requested", detail = mode}}).ok)
            end
            test.eq(assert(store.row(db, attempt_id)).stop_mode, "forced")
            assert(arrange.put(db, attempt_id, {execution = "exited", cleanup = "complete", evidence = {kind = "test.ended", detail = "ended"}}).ok)
            db:release()
        end)

        test.it("stops an attempt whose folder was revoked by a Bee that died before telling placement", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "process_group"))
            test.eq(start(attempt_id), "running")
            native_fixture.resource_call("revoke", {grant_id = attempt_id .. ":folder:1"})
            native_fixture.value(service.sweep())
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "grant.revoked"), table.concat(native_fixture.kinds(attempt_id), ","))
            ended(attempt_id)
        end)

        test.it("ends an attempt that has not started when its folder is revoked, and frees its session", function()
            local session_ref = native_fixture.fresh("revoked-session")
            local attempt_id = prepare(native_fixture.retained_launch(OWNER, session_ref, "first"))
            native_fixture.resource_call("revoke", {grant_id = attempt_id .. ":folder:1"})
            test.eq(state_of(attempt_id), "start_failed")
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "child.not_started"))
            test.eq(start(attempt_id), "start_failed", "nothing starts it again")
            prepare(native_fixture.retained_launch(OWNER, session_ref, "second"))
        end)

        test.it("ends an attempt whose window closed before it started it, once that window is gone", function()
            local request = assert((native_fixture.resolved(native_fixture.launch({"sh", "-c", "true"}, "process_group"))))
            request.mode = "window"
            local function waiting(starter: string): string
                local db = assert(store.open())
                request.attempt_id, request.idempotency_key, request.action_id = native_fixture.fresh("attempt"), native_fixture.fresh("key"), native_fixture.fresh("action")
                local raw, call_error = native_fixture.caller(OWNER, nil):call("bee.tests.placement:record", {spec = request})
                test.is_nil(call_error)
                local attempt_id = native_fixture.attempt_of(principals.reply(raw)).attempt_id
                assert(arrange.put(db, attempt_id, {fields = {starter_pid = starter}, evidence = {kind = "start.awaited", detail = "a window is to start it"}}).ok)
                db:release()
                return attempt_id
            end
            local open = waiting(tostring(process.pid()))
            local closed = waiting((tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff0}")))
            native_fixture.value(service.sweep())
            ended(closed)
            test.eq(state_of(open), "intended")
            native_fixture.call(OWNER, "stop", {attempt_id = open})
        end)

        test.it("stops an attempt in the step that replaces its credential, says to start it again, and ends one not yet started", function()
            native_fixture.admit_credential_source()
            local workspace = native_fixture.fresh("ws")
            local definition = {workspace_id = workspace, name = "anthropic", provider = "claude", source = {kind = "env_variable", ref = "bee.tests.placement.native:sentinel_key"}}
            native_fixture.credential_call("define", definition)
            local function given(): string
                local request = native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "process_group")
                request.secrets = {native_fixture.credential_call("select", {workspace_id = workspace, name = "anthropic"})}
                return prepare(request)
            end
            local running, waiting = given(), given()
            test.eq(start(running), "running")
            definition.expected_revision = 1
            native_fixture.credential_call("define", definition)
            local after = state_of(running)
            test.is_true(after == "stopping" or after == "exited", after)
            test.eq(state_of(waiting), "start_failed")
            local told = false
            for _, item in ipairs(principals.objects(native_fixture.value(native_fixture.call(OWNER, "evidence", {attempt_id = running, limit = 64})).evidence)) do
                if item.kind == "credential.replaced" and tostring(item.detail):find("start the agent again", 1, true) then told = true end
            end
            test.is_true(told)
            ended(running)
        end)

        test.it("keeps a session signed out after the person signs out of its private home", function()
            local source = "bee.tests.credentials:codex_login_fixture"
            native_fixture.admit_login_source(source)
            native_fixture.shell("mkdir -p .wippy/codex-login-fixture && printf '{\"fixture\":\"login\"}' > .wippy/codex-login-fixture/auth.json")
            local workspace = native_fixture.fresh("login-workspace")
            native_fixture.credential_call("define", {workspace_id = workspace, name = "login", provider = "codex", optional = true, source = {kind = "fs_directory", ref = source}})
            local session_ref = native_fixture.fresh("login-session")
            local function run(marker: string)
                local request = native_fixture.retained_launch(OWNER, session_ref, marker)
                local id = assert(bounds.id(request.attempt_id))
                request.secrets = {native_fixture.credential_call("select", {workspace_id = workspace, name = "login"})}
                native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request))
                native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = id}))
                ended(id)
                native_fixture.attempt_of(native_fixture.call(OWNER, "cleanup", {attempt_id = id}))
            end
            run("signed-in")
            local home = assert(homes.os_path(assert(homes.ensure_session(assert(homes.session_key(OWNER, session_ref)))) .. "/home"))
            native_fixture.shell("test -f '" .. home .. "/.codex/auth.json' && rm '" .. home .. "/.codex/auth.json'")
            run("signed-out")
            test.eq(native_fixture.shell("cat '" .. home .. "/marker'; test -e '" .. home .. "/.codex/auth.json' && echo restored || true"):find("restored", 1, true), nil)
        end)

        test.it("records the boot an attempt starts in before its child exists", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local db = assert(store.open())
            test.is_true(arrange.put(db, attempt_id, {execution = "starting",
                fields = {runner_pid = tostring(process.pid())}, evidence = {kind = "runner.started", detail = "claimed"}}).ok)
            local row = assert(store.row(db, attempt_id))
            db:release()
            test.eq(row.boot_id, service.host_boot())
        end)

        test.it("refuses a work folder replaced before the child starts", function()
            local project = native_fixture.shell("pwd"):gsub("\n$", "") .. "/placement-project"
            for _, replace in ipairs({'mv "$folder" "$folder-kept"; mkdir "$folder"', 'rmdir "$folder"; mkdir "$folder-other"; ln -s "$folder-other" "$folder"'}) do
                local name = native_fixture.fresh("folder")
                native_fixture.shell("mkdir '" .. project .. "/" .. name .. "'")
                local request = native_fixture.launch({"sh", "-c", "echo ran > ran"}, "process_group")
                assert(principals.objects(request.resources)[1]).subpath = name
                local attempt_id = prepare(request)
                native_fixture.shell("folder='" .. project .. "/" .. name .. "'; " .. replace)
                test.eq(start(attempt_id), "start_failed", replace)
                test.eq(native_fixture.shell("find '" .. project .. "' -path '*" .. name .. "*' -name ran"), "", replace)
            end
        end)

        test.it("writes no input to an attempt whose stop was requested", function()
            local got = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("answers")
            local request = native_fixture.launch({"sh", "-c", "trap '' TERM INT HUP; while IFS= read -r line; do echo \"$line\" >> '" .. got .. "'; done"}, "process_group")
            request.timeouts = {stop_grace_ms = 3000, retain_ms = 1000}
            local attempt_id = prepare(request)
            native_fixture.attempt_of(native_fixture.call(OWNER, "attach", {attempt_id = attempt_id, recipient = process.pid(), generation = 1}))
            test.eq(start(attempt_id), "running")
            local db = assert(store.open())
            local runner = tostring(assert(store.row(db, attempt_id)).runner_pid)
            db:release()
            local answers = assert(process.listen(protocol.TOPIC_ACK, {message = true}))
            native_fixture.attempt_of(native_fixture.call(OWNER, "stop", {attempt_id = attempt_id, mode = "cooperative"}))
            assert(process.send(runner, protocol.TOPIC_INPUT, {write_id = "late", generation = 1, data = "late answer\n"}))
            local selected = channel.select({answers:case_receive(), time.after("5s"):case_receive()})
            process.unlisten(answers)
            assert(selected.ok and selected.channel == answers, "the runner did not answer the write")
            test.is_false(assert(bounds.object(selected.value:payload():data())).accepted == true)
            native_fixture.call(OWNER, "stop", {attempt_id = attempt_id, mode = "forced"})
            test.eq(native_fixture.shell("cat '" .. got .. "' 2>/dev/null || true"), "")
        end)

        test.it("ends an attempt whose Bee died before it recorded a child once the machine restarts, and never before", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local gone = lost(attempt_id)
            test.eq(native_fixture.attempt_of(native_fixture.call(OWNER, "reconcile", {attempt_id = attempt_id})).execution_state, "uncertain", gone)
            local db = assert(store.open())
            assert(db:execute("UPDATE bee_attempts SET boot_id = 'an-earlier-boot' WHERE attempt_id = ?", {attempt_id}))
            db:release()
            local settled = native_fixture.attempt_of(native_fixture.call(OWNER, "reconcile", {attempt_id = attempt_id}))
            test.eq(settled.execution_state, "exited")
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "host.restarted"))
        end)

        test.it("holds a session whose agent may still run until the person says it is gone", function()
            local session_ref = native_fixture.fresh("held-session")
            local first = native_fixture.retained_launch(OWNER, session_ref, "first")
            local attempt_id = prepare(first)
            lost(attempt_id)
            native_fixture.call(OWNER, "reconcile", {attempt_id = attempt_id})
            local blocked = native_fixture.call(OWNER, "prepare", native_fixture.retained_launch(OWNER, session_ref, "second"))
            test.eq(blocked.error and blocked.error.code, "CONFLICT")
            local agent = native_fixture.call(OWNER, "clear", {attempt_id = attempt_id})
            test.eq(agent.error and agent.error.code, "FORBIDDEN", "a caller that is not the person")
            local person, call_error = native_fixture.caller(OWNER, nil, {"bee.harness.security:attempt_clear_policy"})
                :call("bee.placement.native.binding:clear", {attempt_id = attempt_id})
            test.is_nil(call_error)
            local cleared = native_fixture.attempt_of(principals.reply(person))
            test.eq(cleared.execution_state, "exited")
            test.eq(cleared.exit_source, "person")
            test.eq(native_fixture.attempt_of(native_fixture.call(OWNER, "cleanup", {attempt_id = attempt_id})).cleanup_state, "complete")
            prepare(native_fixture.retained_launch(OWNER, session_ref, "second"))
        end)

        test.it("clears no agent that still runs", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "process_group"))
            start(attempt_id)
            local person = native_fixture.caller(OWNER, nil, {"bee.harness.security:attempt_clear_policy"})
                :call("bee.placement.native.binding:clear", {attempt_id = attempt_id})
            local refused = principals.reply(person)
            test.eq(refused.error and refused.error.code, "CONFLICT")
            test.eq(state_of(attempt_id), "running")
            native_fixture.call(OWNER, "stop", {attempt_id = attempt_id, mode = "forced"})
            ended(attempt_id)
        end)

        test.it("moves an attempt as its runner only for the process it names", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local runner = lost(attempt_id)
            local db = assert(store.open())
            local claimed = store.transition(db, attempt_id, {change = "started", evidence = {kind = "child.started", detail = "said by another process"}})
            test.is_false(claimed.ok)
            test.eq(claimed.code, "CONFLICT")
            local row = assert(store.row(db, attempt_id))
            db:release()
            test.eq(row.execution_state, "starting")
            test.eq(row.runner_pid, runner)
        end)

        test.it("writes only what a named change of the attempt may write, once", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local db = assert(store.open())
            local before = assert(store.row(db, attempt_id))
            for _, forged in ipairs({{change = "note", facts = {spec_json = "{}"}}, {change = "note", facts = {owner_id = "someone"}}, {change = "claim", facts = {control_token = "known"}},
                {change = "anything"}, {change = "clean"}}) do
                forged.evidence = {kind = "test.forged", detail = "forged"}
                local refused = store.transition(db, attempt_id, forged :: store.Update)
                test.eq(refused.code, "CONFLICT", forged.change)
            end
            local after = assert(store.row(db, attempt_id))
            for _, column in ipairs({"spec_json", "owner_id", "control_token", "evidence_count"}) do test.eq(after[column], before[column], column) end
            local evidence = {kind = "test.claimed", detail = "claimed"}
            test.is_true(store.transition(db, attempt_id, {change = "claim", evidence = evidence}).ok)
            test.eq(store.transition(db, attempt_id, {change = "claim", evidence = evidence}).code, "CONFLICT", "a second claim")
            db:release()
        end)

        test.it("says an attempt never started only when no child can exist", function()
            for _, asked in ipairs({"none", "intended"}) do
                local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
                local db = assert(store.open())
                assert(arrange.put(db, attempt_id, {execution = "starting", spawn = asked, fields = {runner_pid = process.pid()}, evidence = {kind = "runner.started", detail = "claimed"}}).ok)
                assert(store.fail_start(db, attempt_id, "terminal startup failed").ok)
                local failed = assert(store.attempt(db, attempt_id))
                db:release()
                test.eq(failed.execution_state, asked == "none" and "start_failed" or "uncertain")
                test.is_nil(failed.start_cancelled)
            end
        end)

        test.it("asks for no child once an attempt whose starter died was ended", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local db = assert(store.open())
            assert(arrange.put(db, attempt_id, {execution = "starting", fields = {runner_pid = (tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff0}"))},
                evidence = {kind = "runner.started", detail = "its runner died before it asked for a child"}}).ok)
            test.eq(native_fixture.attempt_of(native_fixture.call(OWNER, "reconcile", {attempt_id = attempt_id})).execution_state, "start_failed")
            assert(arrange.put(db, attempt_id, {fields = {runner_pid = process.pid()}, evidence = {kind = "test.late", detail = "its runner lives on"}}).ok)
            local late = store.transition(db, attempt_id, {change = "ask_child", evidence = {kind = "child.creating", detail = "late"}})
            db:release()
            test.eq(late.code, "CONFLICT")
        end)

        test.it("takes what an agent runs from its row alone, and only for the process that carries it", function()
            local request = native_fixture.launch({"sh", "-c", "true"}, "process_group")
            local attempt_id = prepare(request)
            -- An agent may call any function as the owner of its own attempt.
            local client = funcs.new():with_actor(principals.actor(OWNER, nil))
                :with_scope(security.new_scope({assert(security.policy("bee.tests.placement.native:any_function_policy"))}))
            local function code(target: string, value: unknown): string?
                local raw, call_error = client:call(target, value)
                test.is_nil(call_error)
                local reply = principals.reply(raw)
                return reply.error and reply.error.code
            end
            for _, method in ipairs({"spec", "start", "close_stdin"}) do
                test.eq(code("bee.placement.native.binding:" .. method, {attempt_id = attempt_id}), "FORBIDDEN", method)
            end
            test.eq(code("bee.placement.native.binding:attach", {attempt_id = attempt_id, recipient = tostring(process.pid()), generation = 1}), "FORBIDDEN")
            test.eq(state_of(attempt_id), "intended")
            -- Its owner reads how it stands; nobody else does.
            local outcome = assert(placement_decode.outcome(native_fixture.value(native_fixture.call(OWNER, "outcome", {attempt_id = attempt_id})), attempt_id))
            test.eq(outcome.attempt.execution_state, "intended")
            test.is_nil(outcome.conversation)
            test.is_false(outcome.conversation_conflict)
            local stranger = native_fixture.call("somebody-else", "outcome", {attempt_id = attempt_id})
            test.eq(stranger.error and stranger.error.code, "FORBIDDEN")
            local unknown = native_fixture.call(OWNER, "outcome", {attempt_id = "never-recorded"})
            test.eq(unknown.error and unknown.error.code, "NOT_FOUND")
            -- No stage takes anything but the attempt it names.
            local spec = native_fixture.resolved(request)
            for _, method in ipairs({"start", "attach", "stop", "cleanup", "clear", "reconcile"}) do
                local refused = native_fixture.call(OWNER, method, {attempt_id = attempt_id, spec = spec})
                test.eq(refused.error and refused.error.code, "INVALID", method)
            end
        end)
    end)
end
return {run = native_fixture.suite(define_tests)}

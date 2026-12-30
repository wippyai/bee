-- MIT.
local test = require("test")
local operations = require("operations")
local bounds = require("bounds")
local principals = require("principals")
local process = require("process")
local channel = require("channel")
local time = require("time")
local registry = require("registry")
local hostprocess = require("hostprocess")
local events = require("events")
local service = require("service")
local resources = require("resources")
local store = require("store")
local arrange = require("arrange")
local protocol = require("protocol")
local quote = require("quote")
local native_fixture = require("native_fixture")
local harness = require("harness")
local funcs = require("funcs")
local security = require("security")
local tty = require("tty")
local await = require("await")
local owner_observer = require("owner_observer")
local SWEEPER_SERVICE = "bee.placement.native.service:sweeper_service"

local function cleanup_tests()
    test.describe("Native placement cleanup", function()
        local measured = native_fixture.value(operations.capabilities())
        local capability = tostring(measured.capability)
        local observation = tostring(measured.exit_observation)
        test.it("sweeps live attempts in bounded batches that make progress and survives a sweeper restart", function()
            local ids: {string} = {}
            for index = 1, 3 do
                local request = native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "direct_process")
                ids[index] = request.attempt_id
                native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = ids[index]})).execution_state, "running")
            end
            local previous_bound = service.SWEEP_BOUND
            service.SWEEP_BOUND = 2
            local db = assert(store.open())
            local rows = assert(db:query("SELECT COUNT(*) AS total FROM bee_attempts"))
            db:release()
            local retained = assert(bounds.integer(rows[1].total))
            local sweep_bound = math.ceil(retained / service.SWEEP_BOUND)
            local function touched_count(): integer
                local total = 0
                for _, id in ipairs(ids) do
                    local page = native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = id, limit = 64}))
                    for _, item in ipairs(principals.objects(page.evidence)) do
                        if tostring(item.kind):find("^reconcile%.") then
                            total = total + 1
                            break
                        end
                    end
                end
                return total
            end
            local sweeps = 0
            while sweeps == 0 or (touched_count() < 3 and sweeps < sweep_bound) do
                local swept = native_fixture.value(service.sweep())
                test.is_true((swept.reconciled) <= 2)
                for _, outcome in ipairs(principals.objects(swept.outcomes)) do
                    test.is_true(outcome.ok == true, "sweep " .. tostring(outcome.attempt_id) .. ": " .. tostring(outcome.code))
                end
                sweeps = sweeps + 1
            end
            service.SWEEP_BOUND = previous_bound
            test.eq(touched_count(), 3)
            local before = process.registry.lookup(resources.SWEEPER)
            if not before then error("sweeper is not registered") end
            local updates = assert(events.subscribe("supervisor", "service.update"))
            assert(process.terminate(tostring(before)))
            local restarted = native_fixture.wait_for(function()
                local now = process.registry.lookup(resources.SWEEPER)
                return now ~= nil and tostring(now) ~= tostring(before)
            end, 10000, updates:channel())
            updates:close()
            test.is_true(restarted)
            for _, id in ipairs(ids) do native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = id, mode = "forced"})) end
        end)
        if capability == "process_group" then
            test.it("records a supervision wake the absent Hive supervisor cannot take and leaves the attempt to its restart", function()
                local request = native_fixture.launch({"true"}, "direct_process")
                local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                local updates = assert(events.subscribe("supervisor", "service.update"))
                local lifecycle = assert(process.events())
                local hive = tostring(assert(process.registry.lookup("bee.hive.supervisor", process.registry.LOCAL)))
                assert(process.monitor(hive))
                assert(process.terminate(hive))
                while true do
                    local event = assert((lifecycle:receive()))
                    if event.kind == process.event.EXIT and tostring(event.from) == hive then break end
                end
                local db = assert(store.open())
                local ok, woke = pcall(service.wake_supervision, db, prepared.attempt_id, "native")
                db:release()
                local restarted: string? = nil
                while not restarted do
                    local current = process.registry.lookup("bee.hive.supervisor", process.registry.LOCAL)
                    if current and tostring(current) ~= hive then restarted = tostring(current) break end
                    local selected = channel.select({updates:channel():case_receive(), time.after("10s"):case_receive()})
                    assert(selected.ok and selected.channel == updates:channel(), "the Hive supervisor did not restart after its process ended")
                end
                updates:close()
                test.is_true(ok, "a wake to an absent Hive supervisor must not raise: " .. tostring(woke))
                test.is_false(woke)
                local recorded: string? = nil
                for _, item in ipairs(principals.objects(native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = prepared.attempt_id, limit = 64})).evidence)) do
                    if item.kind == "supervision.wake_deferred" then recorded = tostring(item.detail) end
                end
                test.is_true(recorded ~= nil and recorded:find("not registered", 1, true) ~= nil, "the deferred wake records its cause: " .. tostring(recorded))
            end)
            test.it("records a refused cleanup with its reason", function()
                local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", native_fixture.launch({"sh", "-c", "true"}, "process_group")))
                native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
                if not native_fixture.wait_for(function()
                    return (native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt).execution_state == "exited"
                end, 8000) then error("grouped attempt did not exit") end
                local db = store.open()
                if not db then error("store") end
                local completion_source = assert(store.attempt(db, prepared.attempt_id)).exit_source
                test.not_nil(completion_source)
                local recorded_row = assert(store.row(db, prepared.attempt_id))
                local recorded_group = recorded_row.pgid
                test.not_nil(recorded_group)
                local _, clear_error = db:execute("UPDATE bee_attempts SET exit_source = NULL, pgid = NULL WHERE attempt_id = ?", {prepared.attempt_id})
                db:release()
                if clear_error then error("clear completion source: " .. tostring(clear_error)) end
                local refused = native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id})
                test.eq(refused.error and refused.error.code, "CONFLICT")
                local reason = "cleanup requires runtime completion: runtime exit not observed"
                test.eq(refused.error and refused.error.message, reason)
                local recorded = false
                local page = native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = prepared.attempt_id, limit = 64}))
                for _, item in ipairs(principals.objects(page.evidence)) do
                    if item.kind == "cleanup.refused" and item.detail == reason then recorded = true end
                end
                test.is_true(recorded, table.concat(native_fixture.kinds(prepared.attempt_id), ","))
                local after = native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt
                test.eq(after.cleanup_state, "pending")
                db = assert(store.open())
                assert(db:execute("UPDATE bee_attempts SET exit_source = ?, pgid = ? WHERE attempt_id = ?", {completion_source, recorded_group, prepared.attempt_id}))
                db:release()
                local cleaned = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
                test.eq(cleaned.cleanup_state, "complete")
            end)
            test.it("keeps a lost owner's outcome uncertain while its group has members, without reconstructing PID authority", function()
                local holders = native_fixture.holder_watch()
                local request = native_fixture.launch({"sh", "-c", "exec 9>" .. quote.posix(holders.path) .. "; sleep 8"}, "process_group")
                local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
                local db = store.open()
                if not db then error("store") end
                local row = store.row(db, prepared.attempt_id)
                local runner = tostring(row and row.runner_pid)
                local group = assert(bounds.integer(row and row.pgid))
                local _, clear_error = db:execute("UPDATE bee_attempts SET runner_pid = NULL WHERE attempt_id = ?", {prepared.attempt_id})
                db:release()
                if clear_error then error("clear runner: " .. tostring(clear_error)) end
                local before = native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id}))
                local live = before.liveness
                test.is_false(live.observed, "a missing owner must not trigger PID inspection")
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id})).execution_state, "uncertain")
                assert(process.monitor(runner))
                local events = assert(process.events())
                assert(process.terminate(runner))
                local deadline = time.after("5s")
                while true do
                    local selected = channel.select({events:case_receive(), deadline:case_receive()})
                    assert(selected.ok and selected.channel == events, "runner EXIT not delivered")
                    local event = selected.value
                    if event.kind == process.event.EXIT and tostring(event.from) == runner then break end
                end
                -- The runtime ends the child after the runner's EXIT, so the empty group proves the tree gone.
                test.is_true(holders.wait(15000), "the released runner's child group ends")
                test.eq((hostprocess.group_present(group)), false)
                local outcome = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id}))
                test.eq(outcome.execution_state, "exited")
                test.eq(outcome.exit_source, "reconcile")
                test.is_true(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "group.ended"))
                local cleaned = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
                test.eq(cleaned.cleanup_state, "complete")
                process.unmonitor(runner)
            end)
            test.it("proves the exit of a window child whose window owner ended without recording it", function()
                local request = native_fixture.launch({"sh", "-c", "exit 0"}, "process_group")
                local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                local owner = tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff0}")
                local leader = assert(math.tointeger(tonumber((native_fixture.shell("setsid sh -c 'echo $$'"):gsub("%s", "")))))
                local db = assert(store.open())
                test.is_true(arrange.put(db, prepared.attempt_id, {execution = "starting",
                    fields = {runner_pid = owner, is_window = 1}, evidence = {kind = "window.started", detail = "managed window owner " .. owner}}).ok)
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'running', spawn = 'seen', pid = ?, pgid = ? WHERE attempt_id = ?", {leader, leader, prepared.attempt_id}))
                db:release()
                native_fixture.value(service.sweep())
                local read = assert(store.open())
                local settled = assert(store.attempt(read, prepared.attempt_id))
                read:release()
                test.eq(settled.execution_state, "exited")
                test.eq(settled.exit_source, "reconcile")
                test.is_true(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "group.ended"))
            end)
            test.it("suspends a window from a previous Bee runtime and wakes session await on the sweep", function()
                local workspace = string.rep("a", 32)
                local window_owner = "bee.application:" .. workspace .. ":sweep-window"
                local journal = harness.principal(window_owner, {"bee.threads.security:sessions_owner"}, workspace)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {
                    delivery = "hook", provider = "claude", definition = "sweep-window",
                    placement_methods = {reconcile = "bee.placement.native.binding:reconcile"}}}))
                local request = native_fixture.retained_launch(window_owner, tostring(opened.session), "interrupted")
                request.required_cleanup = "process_group"
                local attempt = native_fixture.attempt_of(native_fixture.call(window_owner, "prepare", request))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt.attempt_id, operation_key = harness.key()}))
                local work = harness.value(journal:call("work_send", {session = opened.session, input = "interrupted at restart", operation_key = harness.key()}))
                local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
                harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, input_digest = turn.input_digest,
                    checkpoint = {attempt_id = attempt.attempt_id}, operation_key = harness.key()}))
                local caller = funcs.new():with_actor(principals.actor(window_owner, workspace))
                    :with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:await_test_caller"))}))
                local waiting = assert(caller:async("bee.threads.sessions.binding:await", {subject = work.work, timeout_ms = 5000}))

                local owner = tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff0}")
                local leader = assert(math.tointeger(tonumber((native_fixture.shell("setsid sh -c 'echo $$'"):gsub("%s", "")))))
                local db = assert(store.open())
                test.is_true(arrange.put(db, attempt.attempt_id, {execution = "starting", fields = {runner_pid = owner, is_window = 1},
                    evidence = {kind = "window.started", detail = "previous runtime window"}}).ok)
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'running', spawn = 'seen', pid = ?, pgid = ? WHERE attempt_id = ?", {leader, leader, attempt.attempt_id}))
                db:release()

                local swept = native_fixture.value(service.sweep())
                for _, entry in ipairs(principals.objects(swept.outcomes)) do
                    if entry.attempt_id == attempt.attempt_id then test.is_true(entry.ok, tostring(entry.code)) end
                end
                local status = native_fixture.value(native_fixture.call(window_owner, "status", {attempt_id = attempt.attempt_id}))
                test.eq(assert(bounds.object(status.attempt)).execution_state, "exited")
                test.eq(harness.value(journal:call("session_describe", {session = opened.session})).state, "suspended")
                local payload = native_fixture.await(waiting)
                test.eq(assert(bounds.object(principals.reply(payload).value)).tag, "uncertain")
                local settled = harness.value(journal:call("work_describe", {work = work.work}))
                test.eq(settled.phase, "settled")
                test.not_nil(settled.uncertainty)
            end)
            test.it("reports a window exit whose session detach was refused to Sessions when its owner ends", function()
                local workspace = string.rep("a", 32)
                local window_owner = "bee.application:" .. workspace .. ":refused-detach"
                local journal = harness.principal(window_owner, {"bee.threads.security:sessions_owner"}, workspace)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {
                    delivery = "hook", provider = "claude", definition = "refused-detach",
                    placement_methods = {reconcile = "bee.placement.native.binding:reconcile"}}}))
                local request = native_fixture.retained_launch(window_owner, tostring(opened.session), "detach refused")
                local attempt = native_fixture.attempt_of(native_fixture.call(window_owner, "prepare", request))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt.attempt_id, operation_key = harness.key()}))
                local owner = tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff1}")
                local db = assert(store.open())
                test.is_true(arrange.put(db, attempt.attempt_id, {execution = "starting", fields = {runner_pid = owner, is_window = 1},
                    evidence = {kind = "window.started", detail = "managed window owner " .. owner}}).ok)
                test.is_true(arrange.put(db, attempt.attempt_id, {execution = "exited", fields = {exit_source = "terminal", exit_code = 3},
                    evidence = {kind = "child.exited", detail = "terminal process completed; exit code 3"}}).ok)
                db:release()
                test.is_true(service.pending())
                native_fixture.value(service.sweep())
                test.eq(harness.value(journal:call("session_describe", {session = opened.session})).state, "suspended")
                local page = native_fixture.value(native_fixture.call(window_owner, "evidence", {attempt_id = attempt.attempt_id, limit = 64}))
                local reported = false
                for _, item in ipairs(principals.objects(page.evidence)) do reported = reported or item.kind == "session.exit_reported" end
                test.is_true(reported)
            end)
            -- A managed window of a session, its end unproven and its group empty.
            local function window_in_doubt(name: string)
                local workspace = string.rep("a", 32)
                local window_owner = "bee.application:" .. workspace .. ":" .. name
                local journal = harness.principal(window_owner, {"bee.threads.security:sessions_owner"}, workspace)
                local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {
                    delivery = "hook", provider = "claude", definition = name,
                    placement_methods = {reconcile = "bee.placement.native.binding:reconcile"}}}))
                local request = native_fixture.retained_launch(window_owner, tostring(opened.session), name)
                local attempt = native_fixture.attempt_of(native_fixture.call(window_owner, "prepare", request))
                harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt.attempt_id, operation_key = harness.key()}))
                local owner = tostring(process.pid()):gsub("|0x%x+}$", "|0x7ffffff2}")
                local db = assert(store.open())
                test.is_true(arrange.put(db, attempt.attempt_id, {execution = "starting", fields = {runner_pid = owner, is_window = 1},
                    evidence = {kind = "window.started", detail = "managed window owner " .. owner}}).ok)
                test.is_true(arrange.put(db, attempt.attempt_id, {execution = "uncertain", spawn = "seen",
                    fields = {pid = 2147480000, pgid = 2147480000, boot_id = service.host_boot()},
                    evidence = {kind = "test.in_doubt", detail = "the case leaves the window's end unproven"}}).ok)
                db:release()
                return window_owner, attempt.attempt_id, journal, opened.session
            end
            local function exit_reported(attempt_id: string): boolean
                return await.until_changed({"bee_attempts"}, function()
                    local db = assert(store.open())
                    local row = assert(store.row(db, attempt_id))
                    db:release()
                    return row.exit_reported == 1
                end, 10000)
            end
            test.it("starts the stopped sweeper to report a window exit that reconcile proves", function()
                local window_owner, id, journal, session = window_in_doubt("proven-exit")
                owner_observer.stopped(SWEEPER_SERVICE, resources.SWEEPER)
                local proven = native_fixture.attempt_of(native_fixture.call(window_owner, "reconcile", {attempt_id = id}))
                test.eq(proven.execution_state, "exited")
                test.is_true(exit_reported(id), "the window's exit is not reported")
                test.eq(harness.value(journal:call("session_describe", {session = session})).state, "suspended")
                owner_observer.stopped(SWEEPER_SERVICE, resources.SWEEPER)
            end)
            test.it("has the running sweeper report a window exit the person records", function()
                local request = native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "direct_process")
                native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = request.attempt_id})).execution_state, "running")
                local window_owner, id, journal, session = window_in_doubt("cleared-exit")
                local raw = native_fixture.caller(window_owner, nil, {"bee.harness.security:attempt_clear_policy"})
                    :call("bee.placement.native.binding:clear", {attempt_id = id})
                test.is_true(principals.reply(raw).ok)
                test.is_true(exit_reported(id), "the window's exit is not reported")
                test.eq(harness.value(journal:call("session_describe", {session = session})).state, "suspended")
                native_fixture.value(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = request.attempt_id, mode = "forced"}))
                owner_observer.stopped(SWEEPER_SERVICE, resources.SWEEPER)
            end)
            test.it("removes the grandchild with the group on stop", function()
                local holders = native_fixture.holder_watch()
                local request = native_fixture.launch({"sh", "-c", "exec 9>" .. quote.posix(holders.path) .. "; sleep 8 & echo child:$!; wait"}, "process_group")
                local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                local outputs = assert(process.listen(protocol.TOPIC_OUTPUT, {message = true}))
                native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1})
                native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
                local grandchild = ""
                local deadline = time.after("10s")
                while grandchild == "" do
                    local selected = channel.select({outputs:case_receive(), deadline:case_receive()})
                    if not selected.ok or selected.channel == deadline then break end
                    local data = assert(bounds.object(selected.value:payload():data()))
                    grandchild = tostring(data.data or ""):match("child:(%d+)") or ""
                end
                test.neq(grandchild, "")
                local stopped = native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = prepared.attempt_id, mode = "forced"})
                if not stopped.ok then
                    local status = native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt
                    local page = native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = prepared.attempt_id, limit = 64}))
                    local lines: {string} = {}
                    for _, item in ipairs(principals.objects(page.evidence)) do lines[#lines + 1] = tostring(item.kind) .. ": " .. tostring(item.detail) end
                    error("stop refused: " .. tostring(stopped.error and stopped.error.message) .. "; execution " .. status.execution_state .. " exit " .. tostring(status.exit and status.exit.code) .. " exit_source " .. tostring(status.exit_source) .. " grandchild alive " .. tostring(native_fixture.alive(grandchild)) .. "; evidence: " .. table.concat(lines, " | "))
                end
                if not native_fixture.wait_for(function()
                    return (native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt).execution_state == "exited"
                end, 8000) then error("forced stop did not end the child") end
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id})).execution_state, "exited")
                test.is_true(holders.wait(5000), "the group's members end with the stop")
                test.is_false(native_fixture.alive(grandchild))
                local order: {string} = {}
                for _, item in ipairs(principals.objects(native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = prepared.attempt_id, limit = 64})).evidence)) do
                    if item.kind == "stop.requested" or item.kind == "child.exited" then order[#order + 1] = tostring(item.kind) end
                end
                test.eq(table.concat(order, ","), "stop.requested,child.exited")
                local cleaned = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
                test.eq(cleaned.cleanup_state, "complete")
                process.unlisten(outputs)
            end)
        end
        test.it("stores the terminal child's exit code and signal", function()
            for _, scenario in ipairs({{command = "exit 23", code = 23}, {command = "kill -KILL $$", code = 137, signal = 9}}) do
                local request = native_fixture.launch({"sh", "-c", "read -r input; " .. scenario.command}, "direct_process")
                local attempt = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                local view = assert(tty.viewport({width = 80, height = 24}))
                local lifecycle = assert(process.events())
                local runner = tostring(assert(process.with_options({terminal = assert(view:grant())})
                    :with_actor(principals.actor(native_fixture.OWNER, nil)):spawn_monitored(
                        "bee.tests.placement.native:window_exit_probe", "bee:workers", attempt.attempt_id)))
                local deadline = time.after("10s")
                while true do
                    local ended = channel.select({lifecycle:case_receive(), deadline:case_receive()})
                    assert(ended.channel == lifecycle and ended.ok, "terminal did not complete")
                    if ended.value.kind == process.event.EXIT and tostring(ended.value.from) == runner then
                        assert(not (ended.value.result and ended.value.result.error), tostring(ended.value.result and ended.value.result.error))
                        break
                    end
                end
                view:close()
                local db = assert(store.open())
                local row = assert(store.row(db, attempt.attempt_id))
                db:release()
                test.eq(row.execution_state, "exited")
                test.eq(row.exit_code, scenario.code)
                test.eq(row.exit_signal, scenario.signal)
            end
        end)
    end)
end

return {cleanup = native_fixture.suite(cleanup_tests)}

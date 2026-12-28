-- MIT. Native placement output regressions.
local test = require("test")
local operations = require("operations")
local bounds = require("bounds")
local principals = require("principals")
local process = require("process")
local channel = require("channel")
local time = require("time")
local registry = require("registry")
local service = require("service")
local store = require("store")
local attempt_grants = require("attempt_grants")
local grants = require("grants")
local protocol = require("protocol")
local quote = require("quote")
local native_fixture = require("native_fixture")

local function output_tests()
    test.describe("Native placement output", function()
        local measured = native_fixture.value(operations.capabilities())
        local capability = tostring(measured.capability)
        test.it("drains for a bounded time after an independently observed exit while descendants hold the pipes", function()
            local outputs = assert(process.listen(protocol.TOPIC_OUTPUT, {message = true}))
            local exits = assert(process.listen(protocol.TOPIC_EXIT, {message = true}))
            local held = assert(process.listen("bee.test.runner.held", {message = true}))
            local retained = assert(process.listen("bee.test.retention.armed", {message = true}))
            local events = assert(process.events())
            local release = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("descendant-drain")
            native_fixture.shell("mkfifo " .. quote.posix(release))
            local script = "read release < " .. quote.posix(release) .. " & echo hi"
            local request = native_fixture.launch({"sh", "-c", script}, "direct_process")
            request.timeouts = {stop_grace_ms = 500, drain_ms = 300, retain_ms = 300}
            request.environment.BEE_TEST_STARTUP_CONTROLLER = tostring(process.pid())
            request.environment.BEE_TEST_RETENTION_CONTROLLER = tostring(process.pid())
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            local raw, start_error = native_fixture.caller(native_fixture.OWNER):call("bee.placement.native.binding:start", {attempt_id = prepared.attempt_id})
            assert(not start_error, tostring(start_error))
            local started = native_fixture.attempt_of(principals.reply(raw))
            local runner = assert(started.runner)
            assert(process.monitor(runner))
            local ready = assert((held:receive()))
            test.eq(tostring(ready:from()), runner)
            test.eq(ready:payload():data().attempt_id, prepared.attempt_id)
            assert(process.send(runner, "bee.test.runner.release", {}))
            if started.exit_observation ~= "independent" then native_fixture.shell("exec 3<> " .. quote.posix(release) .. "; printf 'release\n' >&3") end
            while true do
                local message = assert((exits:receive()))
                if message:payload():data().attempt_id == prepared.attempt_id then break end
            end
            while true do
                local selected = channel.select({retained:case_receive(), events:case_receive()})
                assert(selected.ok, "retention observation closed")
                if selected.channel == retained then
                    test.eq(tostring(selected.value:from()), runner)
                    test.eq(selected.value:payload():data().attempt_id, prepared.attempt_id)
                    break
                end
                local event = selected.value
                if event.kind == process.event.EXIT and tostring(event.from) == runner then
                    native_fixture.shell("exec 3<> " .. quote.posix(release) .. "; printf 'release\n' >&3")
                    native_fixture.shell("rm " .. quote.posix(release))
                    error("runner retired before drain output consumption")
                end
                assert(event.kind ~= process.event.CANCEL, "drain observer cancelled")
            end
            local eof, marked, text = 0, false, ""
            while eof < 2 do
                local message = assert((outputs:receive()))
                local data = assert(bounds.object(message:payload():data()))
                if data.attempt_id == prepared.attempt_id then
                    if data.eof == true then eof = eof + 1 end
                    if data.truncated == true then marked = true end
                    if type(data.data) == "string" then text = text .. data.data end
                    assert(process.send(tostring(message:from()), protocol.TOPIC_ACK, {generation = 1, consumed_through = data.sequence}))
                end
            end
            if started.exit_observation == "independent" then native_fixture.shell("exec 3<> " .. quote.posix(release) .. "; printf 'release\n' >&3") end
            native_fixture.shell("rm " .. quote.posix(release))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == runner then
                    test.is_nil(event.result and event.result.error)
                    break
                end
                assert(event.kind ~= process.event.CANCEL, "drain observer cancelled")
            end
            local recorded = native_fixture.kinds(prepared.attempt_id)
            test.eq(text, "hi\n")
            test.eq(marked, started.exit_observation == "independent", table.concat(recorded, ","))
            test.is_false(native_fixture.has(recorded, "output.lost"))
            test.is_true(native_fixture.has(recorded, "runner.finished"))
            process.unmonitor(runner)
            process.unlisten(held)
            process.unlisten(retained)
            process.unlisten(outputs)
            process.unlisten(exits)
        end)
        test.it("retains pipe data across post-exit consumer backpressure without false truncation", function()
            local outputs = assert(process.listen(protocol.TOPIC_OUTPUT, {message = true}))
            local exits = assert(process.listen(protocol.TOPIC_EXIT, {message = true}))
            local request = native_fixture.launch({"sh", "-c", "head -c 300000 /dev/zero | tr '\\000' x"}, "direct_process")
            request.timeouts = {stop_grace_ms = 500, drain_ms = 100, retain_ms = 1500}
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            local end_deadline = time.after("10s")
            while true do
                local exited = channel.select({exits:case_receive(), end_deadline:case_receive()})
                assert(exited.ok and exited.channel == exits, "producer did not exit with buffered output")
                if exited.value:payload():data().attempt_id == prepared.attempt_id then break end
            end
            local hold = time.after("300ms")
            channel.select({hold:case_receive()})
            local received, eof, marked = 0, 0, false
            local deadline = time.after("10s")
            while eof < 2 do
                local selected = channel.select({outputs:case_receive(), deadline:case_receive()})
                assert(selected.ok and selected.channel == outputs, "buffered streams did not finish")
                local data = assert(bounds.object(selected.value:payload():data()))
                if data.attempt_id == prepared.attempt_id then
                received = received + #(type(data.data) == "string" and data.data or "")
                if data.eof == true then eof = eof + 1 end
                if data.truncated == true then marked = true end
                assert(process.send(tostring(selected.value:from()), protocol.TOPIC_ACK, {generation = 1, consumed_through = data.sequence}))
                end
            end
            test.eq(received, 300000)
            test.is_false(marked)
            test.is_false(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "output.drain_elapsed"))
            process.unlisten(outputs)
            process.unlisten(exits)
        end)
        test.it("consumes queued pipe data before an expired drain is selected", function()
            local outputs = assert(process.listen(protocol.TOPIC_OUTPUT, {message = true}))
            local exits = assert(process.listen(protocol.TOPIC_EXIT, {message = true}))
            local request = native_fixture.launch({"sh", "-c", "head -c 300000 /dev/zero | tr '\\000' x"}, "direct_process")
            request.environment = {PROBE_VALUE = "expire-pipe"}
            request.timeouts = {stop_grace_ms = 500, drain_ms = 100, retain_ms = 1500}
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            while true do
                local message = assert((exits:receive()))
                if message:payload():data().attempt_id == prepared.attempt_id then break end
            end
            local received, eof, marked = 0, 0, false
            while eof < 2 do
                local message = assert((outputs:receive()))
                local data = assert(bounds.object(message:payload():data()))
                if data.attempt_id == prepared.attempt_id then
                    if type(data.data) == "string" then received = received + #data.data end
                    if data.eof == true then eof = eof + 1 end
                    if data.truncated == true then marked = true end
                    assert(process.send(tostring(message:from()), protocol.TOPIC_ACK, {generation = 1, consumed_through = data.sequence}))
                end
            end
            local order = table.concat(native_fixture.kinds(prepared.attempt_id), ",")
            test.eq(received, 300000, order)
            test.is_false(marked, order)
            test.is_false(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "output.drain_elapsed"), order)
            process.unlisten(outputs)
            process.unlisten(exits)
        end)
        test.it("replays an acknowledged stream end to a takeover while the other pipe remains open", function()
            local outputs = assert(process.listen(protocol.TOPIC_OUTPUT, {message = true}))
            local exits = assert(process.listen(protocol.TOPIC_EXIT, {message = true}))
            local release = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("eof-replay")
            native_fixture.shell("mkfifo " .. quote.posix(release))
            local request = native_fixture.launch({"sh", "-c", "exec 2>&-; echo before; read release < " .. quote.posix(release) .. "; echo after"}, "direct_process")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            local ended = false
            while not ended do
                local message = assert((outputs:receive()))
                local data = assert(protocol.decode_output(message:payload():data()))
                if data.attempt_id == prepared.attempt_id then
                    assert(process.send(tostring(message:from()), protocol.TOPIC_ACK, {generation = 1, consumed_through = data.sequence}))
                    ended = data.stream == "stderr" and data.eof
                end
            end
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 2}))
            local replayed = false
            while not replayed do
                local message = assert((outputs:receive()))
                local data = assert(protocol.decode_output(message:payload():data()))
                if data.attempt_id == prepared.attempt_id and data.generation == 2 then
                    assert(process.send(tostring(message:from()), protocol.TOPIC_ACK, {generation = 2, consumed_through = data.sequence}))
                    replayed = data.stream == "stderr" and data.eof
                end
            end
            native_fixture.shell("exec 3<> " .. quote.posix(release) .. "; printf 'release\n' >&3")
            while true do
                local message = assert((exits:receive()))
                local data = assert(protocol.decode_exit(message:payload():data()))
                if data.attempt_id == prepared.attempt_id and data.generation == 2 then break end
            end
            while true do
                local message = assert((outputs:receive()))
                local data = assert(protocol.decode_output(message:payload():data()))
                if data.attempt_id == prepared.attempt_id and data.generation == 2 then
                    assert(process.send(tostring(message:from()), protocol.TOPIC_ACK, {generation = 2, consumed_through = data.sequence}))
                    if data.stream == "stdout" and data.eof then break end
                end
            end
            native_fixture.shell("rm " .. quote.posix(release))
            process.unlisten(outputs)
            process.unlisten(exits)
        end)
        test.it("records unacknowledged output as lost once the retention deadline passes after exit", function()
            local request = native_fixture.launch({"sh", "-c", "echo one; echo two"}, "direct_process")
            request.timeouts = {stop_grace_ms = 500, retain_ms = 300}
            request.environment = {PROBE_VALUE = "hold-retention"}
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            native_fixture.await_retained_runner(prepared)
            local recorded = native_fixture.kinds(prepared.attempt_id)
            test.is_true(native_fixture.has(recorded, "child.exited"))
            test.is_true(native_fixture.has(recorded, "output.lost"))
            test.is_true(native_fixture.has(recorded, "runner.finished"))
            local after_finish = assert(store.open())
            local final_row = store.row(after_finish, prepared.attempt_id)
            after_finish:release()
            test.is_nil(final_row and final_row.runner_pid, "runner.finished clears its process identity")
            local page = native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = prepared.attempt_id, limit = 64}))
            for _, item in ipairs(principals.objects(page.evidence)) do
                if item.kind == "output.lost" then test.is_true(tostring(item.detail):find("unacknowledged chunks", 1, true) ~= nil) end
            end
        end)
        test.it("keeps the demand owner active while a terminal runner retains output", function()
            local retained = assert(process.listen("bee.test.retention.armed", {message = true}))
            local events = assert(process.events())
            local request = native_fixture.launch({"sh", "-c", "printf retained"}, "direct_process")
            request.environment.BEE_TEST_RETENTION_CONTROLLER = tostring(process.pid())
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id})
            local armed = assert((retained:receive()))
            local runner = tostring(armed:from())
            test.eq(armed:payload():data().attempt_id, prepared.attempt_id)
            local active = service.pending()
            assert(process.monitor(runner))
            assert(process.send(runner, "bee.test.retention.expire", {}))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == runner then
                    test.is_nil(event.result and event.result.error)
                    break
                end
            end
            process.unmonitor(runner)
            process.unlisten(retained)
            test.is_true(active, "a retained runner still belongs to the native demand owner")
            test.is_true(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "output.lost"))
            test.is_false(service.pending(), "retired output no longer holds the demand owner")
        end)
        test.it("bounds post-exit retention when an unacknowledged burst fills the spool", function()
            local request = native_fixture.launch({"sh", "-c", "head -c 300000 /dev/zero | tr '\\000' x"}, "direct_process")
            request.timeouts = {stop_grace_ms = 500, drain_ms = 100, retain_ms = 300}
            request.environment = {PROBE_VALUE = "hold-retention"}
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "attach", {attempt_id = prepared.attempt_id, recipient = process.pid(), generation = 1}))
            native_fixture.await_retained_runner(prepared)
            local recorded = native_fixture.kinds(prepared.attempt_id)
            test.is_true(native_fixture.has(recorded, "child.exited"))
            test.is_true(native_fixture.has(recorded, "output.lost"))
            test.is_true(native_fixture.has(recorded, "runner.finished"))
            test.is_false(native_fixture.has(recorded, "output.drain_elapsed"))
        end)
        test.it("keeps supervising a live attempt without an execution identity while its runner answers", function()
            local request = native_fixture.launch({"sh", "-c", "sleep 8"}, "direct_process")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            test.eq(started.execution_state, "running")
            local db = store.open()
            if not db then error("store") end
            local _, clear_error = db:execute("UPDATE bee_attempts SET pid = NULL, pgid = NULL, boot_id = NULL WHERE attempt_id = ?", {prepared.attempt_id})
            db:release()
            if clear_error then error("clear identity: " .. tostring(clear_error)) end
            local reconciled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id}))
            test.eq(reconciled.execution_state, "running")
            test.is_true(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "reconcile.supervised"))
            local page = native_fixture.value(native_fixture.call(native_fixture.OWNER, "evidence", {attempt_id = prepared.attempt_id, limit = 64}))
            local reported = false
            for _, item in ipairs(principals.objects(page.evidence)) do
                if item.kind == "reconcile.supervised" and tostring(item.detail):find("runner reports running", 1, true) then reported = true end
            end
            test.is_true(reported)
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id})).execution_state, "running")
            native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = prepared.attempt_id, mode = "forced"})
        end)
        test.it("keeps uncertainty when the runner is lost without an execution identity", function()
            local request = native_fixture.launch({"sh", "-c", "sleep 8"}, "direct_process")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local db = store.open()
            if not db then error("store") end
            -- Inject the persisted state left by an unobserved execution.
            -- Starting and killing a real child first allowed the background
            -- sweep to prove its exit before the fixture removed its identity.
            local _, clear_error = db:execute("UPDATE bee_attempts SET execution_state = 'running', runner_pid = NULL, pid = NULL, pgid = NULL, boot_id = NULL WHERE attempt_id = ?", {prepared.attempt_id})
            db:release()
            if clear_error then error("clear identity: " .. tostring(clear_error)) end
            local reconciled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id}))
            test.eq(reconciled.execution_state, "uncertain")
            local stopped = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = prepared.attempt_id, mode = "forced"}))
            test.eq(stopped.execution_state, "uncertain")
            local blocked = native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id})
            test.eq(blocked.error and blocked.error.code, "CONFLICT")
        end)
        -- The persisted state a machine restart leaves: the child and its
        -- runner ran under the recorded boot, and no runtime owner remains.
        local EMPTY_GROUP = 2147480000
        local function orphan(execution: string, boot: string?, exit_source: string?, group: integer?): string
            local request = native_fixture.launch({"sh", "-c", "sleep 8"}, "process_group")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local db = store.open()
            if not db then error("store") end
            local pgid = group or EMPTY_GROUP
            local _, inject_error = db:execute("UPDATE bee_attempts SET execution_state = ?, runner_pid = NULL, pid = ?, pgid = ?, boot_id = ? WHERE attempt_id = ?",
                {execution, pgid, pgid, boot, prepared.attempt_id})
            if not inject_error and exit_source then
                _, inject_error = db:execute("UPDATE bee_attempts SET exit_source = ? WHERE attempt_id = ?", {exit_source, prepared.attempt_id})
            end
            db:release()
            if inject_error then error("inject orphan: " .. tostring(inject_error)) end
            return prepared.attempt_id
        end
        test.it("proves the exit of a child recorded under an earlier boot once its runtime owner is gone", function()
            local current = service.host_boot()
            test.is_true(current ~= nil and current ~= "", "the host names its boot")
            local attempt_id = orphan("running", "earlier-boot")
            local reconciled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = attempt_id}))
            test.eq(reconciled.execution_state, "exited")
            test.eq(reconciled.exit_source, "reconcile")
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "host.restarted"))
            local cleaned = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = attempt_id}))
            test.eq(cleaned.cleanup_state, "complete", "a restart proves the whole group is gone")
            local stopped_id = orphan("running", "earlier-boot")
            local stopped = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = stopped_id, mode = "forced"}))
            test.eq(stopped.execution_state, "exited")
            local uncertain_id = orphan("uncertain", "earlier-boot")
            local settled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = uncertain_id}))
            test.eq(settled.execution_state, "exited", "an attempt left uncertain is proven once the machine restarted")
            local legacy_id = orphan("exited", "earlier-boot", "reconcile")
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = legacy_id})).cleanup_state, "complete")
        end)
        -- A group under the current boot that still has a member: the child
        -- of a started attempt, recorded under the group it leads.
        local function live_group(): (string, integer)
            local request = native_fixture.launch({"sh", "-c", "sleep 8"}, "process_group")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            test.eq(started.execution_state, "running")
            local db = assert(store.open())
            local row = assert(store.row(db, prepared.attempt_id))
            db:release()
            return prepared.attempt_id, assert(bounds.integer(row.pgid))
        end
        test.it("keeps uncertainty for a child recorded under the current boot while its process group has members", function()
            local current = assert(service.host_boot())
            local live, group = live_group()
            local ok, problem = pcall(function()
                local attempt_id = orphan("running", current, nil, group)
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = attempt_id})).execution_state, "uncertain")
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = attempt_id, mode = "forced"})).execution_state, "uncertain")
                local blocked = native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = attempt_id})
                test.eq(blocked.error and blocked.error.code, "CONFLICT")
                local unbooted = orphan("uncertain", nil, nil, group)
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = unbooted})).execution_state, "uncertain")
                local leader_only = orphan("exited", current, "reconcile", group)
                local refused = native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = leader_only})
                test.eq(refused.error and refused.error.code, "CONFLICT", "a group with a member left does not prove the recorded tree is gone")
            end)
            native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = live, mode = "forced"})
            if not ok then error(tostring(problem)) end
        end)
        test.it("proves the exit of a child whose recorded process group has no members once its runtime owner is gone", function()
            local current = assert(service.host_boot())
            local attempt_id = orphan("running", current)
            local reconciled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = attempt_id}))
            test.eq(reconciled.execution_state, "exited")
            test.eq(reconciled.exit_source, "reconcile")
            test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "group.ended"))
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = attempt_id})).cleanup_state, "complete")
            local stopped_id = orphan("running", current)
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = stopped_id, mode = "forced"})).execution_state, "exited")
            local unbooted = orphan("uncertain", nil)
            local settled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = unbooted}))
            test.eq(settled.execution_state, "exited", "an attempt saved without a boot identity is proven by its empty group")
            local leader_only = orphan("exited", current, "reconcile")
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = leader_only})).cleanup_state, "complete")
        end)
        test.it("keeps a starting attempt while its runner is present, and once it is gone knows whether a child was asked for", function()
            local request = native_fixture.launch({"sh", "-c", "sleep 8"}, "direct_process")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local db = store.open()
            if not db then error("store") end
            -- A runner materializing configuration is a live host process
            -- that does not answer status probes until its child exists.
            local runner = tostring(assert(process.spawn("bee.tests.support.host:idle_process", "bee:workers")))
            local _, claim_error = db:execute("UPDATE bee_attempts SET execution_state = 'starting', runner_pid = ?, pid = NULL, pgid = NULL, boot_id = NULL WHERE attempt_id = ?", {runner, prepared.attempt_id})
            db:release()
            if claim_error then error("claim attempt: " .. tostring(claim_error)) end
            local reconciled = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id}))
            test.eq(reconciled.execution_state, "starting")
            test.is_true(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "reconcile.supervised"))
            assert(process.cancel(runner, "runner stand-in released"))
            local released = store.open()
            if not released then error("store") end
            local _, release_error = released:execute("UPDATE bee_attempts SET runner_pid = NULL WHERE attempt_id = ?", {prepared.attempt_id})
            released:release()
            if release_error then error("release attempt: " .. tostring(release_error)) end
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = prepared.attempt_id})).execution_state, "exited", "no child was asked for")
            test.is_true(native_fixture.has(native_fixture.kinds(prepared.attempt_id), "child.not_started"))
            local asked = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", native_fixture.launch({"sh", "-c", "true"}, "direct_process")))
            local claims = assert(store.open())
            assert(claims:execute("UPDATE bee_attempts SET execution_state = 'starting', spawn = 'intended' WHERE attempt_id = ?", {asked.attempt_id}))
            claims:release()
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "reconcile", {attempt_id = asked.attempt_id})).execution_state, "uncertain")
        end)
        test.it("gives an attempt its folders as grants of its own, which end with it", function()
            local request = native_fixture.launch({"sh", "-c", "pwd"}, "direct_process")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local other = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", native_fixture.launch({"sh", "-c", "true"}, "direct_process")))
            local grant_id = prepared.attempt_id .. ":folder:1"
            local db = assert(store.open())
            local held, refused = attempt_grants.check(db, prepared.attempt_id, grant_id)
            test.eq(assert(held, refused).root_ref, native_fixture.ROOT)
            test.eq(held and held.access, "write")
            local borrowed, borrowed_refused = attempt_grants.check(db, other.attempt_id, grant_id)
            test.is_nil(borrowed)
            test.is_true(tostring(borrowed_refused):find("DENIED", 1, true) ~= nil)
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = prepared.attempt_id}))
            test.is_nil((attempt_grants.check(db, prepared.attempt_id, grant_id)))
            test.eq(assert(grants.read(db, grant_id)).state, "revoked")
            db:release()
        end)
        test.it("stops a revoked agent while another runner cannot answer", function()
            local held = assert(process.listen("bee.test.runner.held", {message = true}))
            local slow = native_fixture.launch({"sh", "-c", "sleep 8"}, "process_group")
            slow.environment.BEE_TEST_STARTUP_CONTROLLER = tostring(process.pid())
            local slow_id = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", slow)).attempt_id
            local _, start_error = native_fixture.caller(native_fixture.OWNER):call("bee.placement.native.binding:start", {attempt_id = slow_id})
            assert(not start_error, tostring(start_error))
            -- The runner is held on its way to its child and reads no control
            -- message until released.
            local runner = tostring(assert((held:receive())):from())
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = slow_id}))
            local request = native_fixture.launch({"sh", "-c", "sleep 30"}, "process_group")
            local attempt_id = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request)).attempt_id
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = attempt_id})).execution_state, "running")
            native_fixture.resource_call("revoke", {grant_id = attempt_id .. ":folder:1"})
            local function exited(id: string): boolean
                return (native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = id})).attempt).execution_state == "exited"
            end
            local stopped = native_fixture.wait_for(function() return exited(attempt_id) end, 8000)
            assert(process.send(runner, "bee.test.runner.release", {}))
            test.is_true(native_fixture.wait_for(function() return exited(slow_id) end, 8000))
            test.is_true(stopped, "the revoked agent is stopped while the other runner is held")
            process.unlisten(held)
        end)
        test.it("stops a running attempt whose folder is revoked, in the same transaction and then for real", function()
            local request = native_fixture.launch({"sh", "-c", "sleep 8"}, "process_group")
            local attempt_id = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request)).attempt_id
            test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = attempt_id})).execution_state, "running")
            native_fixture.resource_call("revoke", {grant_id = attempt_id .. ":folder:1"})
            local db = assert(store.open())
            local row = assert(store.row(db, attempt_id))
            db:release()
            test.is_true(row.execution_state == "stopping" or row.execution_state == "exited", tostring(row.execution_state))
            test.is_true(tostring(row.stop_reason):find("access to folder project was revoked", 1, true) ~= nil, tostring(row.stop_reason))
            if not native_fixture.wait_for(function()
                return (native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = attempt_id})).attempt).execution_state == "exited"
            end, 8000) then error("revocation did not end the child: " .. table.concat(native_fixture.kinds(attempt_id), ",")) end
        end)
        test.it("does not infer agent activity from native descendants", function()
            local function started(argv: {string}): string
                local request = native_fixture.launch(argv, "direct_process")
                local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
                test.eq(native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id})).execution_state, "running")
                return prepared.attempt_id
            end
            local quiet = started({"sleep", "8"})
            local busy = started({"sh", "-c", "sleep 8 & sleep 8"})
            for _, attempt_id in ipairs({quiet, busy}) do
                local reply = native_fixture.call(native_fixture.OWNER, "activity", {attempt_id = attempt_id})
                test.is_false(reply.ok)
                test.eq(reply.error and reply.error.code, "UNSUPPORTED_CAPABILITY")
            end
            for _, attempt_id in ipairs({quiet, busy}) do
                native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = attempt_id, mode = "forced"}))
            end
        end)
    end)
end


return {output = native_fixture.suite(output_tests)}

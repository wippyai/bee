-- MIT.
local test = require("test")
local process = require("process")
local channel = require("channel")
local time = require("time")
local sql = require("sql")
local point_count = require("point_count")

local function next_value(listener: process.Listener, within: string): unknown
    local event = channel.select({listener:case_receive(), time.after(within):case_receive()})
    if not (event.ok and event.channel == listener) then return nil end
    return event.value:payload():data()
end

local function define_tests()
    test.describe("Worker loop", function()
        test.it("passes at start and on wake, retries a pass that asked for it, and ends when cancelled", function()
            local passes = assert(process.listen("bee.test.probe_pass", {message = true}))
            local done = assert(process.listen("bee.test.probe_done", {message = true}))
            local pid = assert(process.spawn("bee.tests.process:probe_worker", "bee:workers", tostring(process.pid())))
            test.eq(next_value(passes, "5s"), 1)
            local registered = process.registry.lookup("bee.test.probe_worker")
            test.eq(tostring(registered), tostring(pid))
            process.send(tostring(pid), "bee.test.probe_wake", {})
            test.eq(next_value(passes, "5s"), 2)
            test.eq(next_value(passes, "5s"), 3)
            process.cancel(tostring(pid), "test done")
            test.eq(next_value(done, "5s"), 3)
            process.unlisten(passes)
            process.unlisten(done)
        end)
        test.it("follows commits again after more of them than it can hold behind a busy pass", function()
            local passes = assert(process.listen("bee.test.probe_changes.pass", {message = true}))
            local db = assert(sql.get("bee:db"))
            assert(db:execute("CREATE TABLE IF NOT EXISTS bee_test_probe_changes (id INTEGER PRIMARY KEY)"))
            local function commit() assert(db:execute("INSERT INTO bee_test_probe_changes DEFAULT VALUES")) end
            local pid = assert(process.spawn_monitored("bee.tests.process:probe_changes_worker", "bee:workers", tostring(process.pid())))
            test.eq(next_value(passes, "5s"), 1)
            commit()
            test.eq(next_value(passes, "5s"), 2)
            for _ = 1, 3000 do commit() end
            process.send(tostring(pid), "bee.test.probe_changes.release", {})
            test.eq(next_value(passes, "20s"), 3)
            while next_value(passes, "1s") ~= nil do end
            commit()
            test.not_nil(next_value(passes, "5s"))
            process.cancel(tostring(pid), "test done")
            assert(db:execute("DROP TABLE bee_test_probe_changes"))
            db:release()
            process.unlisten(passes)
        end)
        test.it("retries a failed pass while commits it does not pass for keep arriving", function()
            local passes = assert(process.listen("bee.test.probe_skipped.pass", {message = true}))
            local db = assert(sql.get("bee:db"))
            assert(db:execute("CREATE TABLE IF NOT EXISTS bee_test_probe_skipped (id INTEGER PRIMARY KEY)"))
            local pid = assert(process.spawn("bee.tests.process:probe_skipped_worker", "bee:workers", tostring(process.pid())))
            test.eq(next_value(passes, "5s"), 1)
            local retried: unknown = nil
            for _ = 1, 30 do
                assert(db:execute("INSERT INTO bee_test_probe_skipped DEFAULT VALUES"))
                local event = channel.select({passes:case_receive(), time.after("100ms"):case_receive()})
                if event.ok and event.channel == passes then
                    retried = event.value:payload():data()
                    break
                end
            end
            process.cancel(tostring(pid), "test done")
            assert(db:execute("DROP TABLE bee_test_probe_skipped"))
            db:release()
            process.unlisten(passes)
            test.eq(retried, 2)
        end)
        test.it("fails visibly when work is still due after its pass", function()
            local events = assert(process.events())
            local pid = assert(process.spawn_monitored("bee.tests.process:probe_due_worker", "bee:workers", "", true))
            while true do
                local selected = channel.select({events:case_receive(), time.after("5s"):case_receive()})
                assert(selected.channel == events, "the worker neither ended nor failed")
                local event = selected.value
                if event.kind == process.event.EXIT and tostring(event.from) == tostring(pid) then
                    test.eq(tostring(event.result and event.result.error):find("still due after its pass", 1, true) ~= nil, true)
                    break
                end
            end
        end)
        test.it("arms one wake for the instant its work falls due and none once nothing is due", function()
            local armed = point_count.open("bee.test.probe_due.armed")
            local passes = assert(process.listen("bee.test.probe_pass", {message = true}))
            local done = assert(process.listen("bee.test.probe_done", {message = true}))
            local pid = assert(process.spawn("bee.tests.process:probe_due_worker", "bee:workers", tostring(process.pid())))
            test.eq(next_value(passes, "5s"), 1)
            process.send(tostring(pid), "bee.test.probe_due.fire", {})
            test.eq(next_value(passes, "5s"), 2)
            process.send(tostring(pid), "bee.test.probe_wake", {})
            test.eq(next_value(passes, "5s"), 3)
            test.eq(armed:count(), 1)
            process.cancel(tostring(pid), "test done")
            test.eq(next_value(done, "5s"), 3)
            armed:close()
            process.unlisten(passes)
            process.unlisten(done)
        end)
    end)
end
return test.run_cases(define_tests)

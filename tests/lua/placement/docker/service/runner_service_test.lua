-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local channel = require("channel")
local time = require("time")
local registry = require("registry")
local bounds = require("bounds")
local attempts = require("attempts")
local function requires(id: string): {[string]: boolean}
    local entry = assert(registry.get(id))
    local lifecycle = assert(bounds.object(assert(bounds.object(entry.data)).lifecycle))
    local set: {[string]: boolean} = {}
    for _, ref in ipairs(assert(bounds.ids(lifecycle.requires))) do set[ref] = true end
    return set
end
local function next_event(listener: channel.Channel<any>): any
    local selected = channel.select({listener:case_receive(), time.after("5s"):case_receive()})
    test.eq(selected.channel, listener)
    return selected.value
end
local function define_tests()
    test.describe("Runner service", function()
        test.it("stops before the Docker owner and the Hive supervisor, as the session windows do", function()
            for _, holder in ipairs({"bee.placement.native.service:runners_service", "bee.harness.service:presentation_service"}) do
                local declared = requires(holder)
                test.is_true(declared["bee.placement.docker.service:image_owner_service"] == true, holder .. " requires the Docker owner")
                test.is_true(declared["bee.hive.service:supervisor_service"] == true, holder .. " requires the Hive supervisor")
            end
            local owner = assert(registry.get("bee.placement.docker.service:image_owner_service"))
            local lifecycle = assert(bounds.object(assert(bounds.object(owner.data)).lifecycle))
            test.eq(lifecycle.auto_start, true)
        end)
        test.it("cancels every adopted runner and stops only after they have all exited", function()
            local adopted = assert(process.listen("bee.test.runner.adopted", {message = true}))
            local cancelled = assert(process.listen("bee.test.runner.cancelled", {message = true}))
            local events = assert(process.events())
            local service = assert(process.spawn_monitored("bee.tests.placement.docker.service:runner_service_fixture", "bee:workers"))
            local runners_running: {string} = {}
            local called, problem = pcall(function()
                for index = 1, 2 do
                    local pid = assert(process.spawn_monitored("bee.tests.placement.docker.service:runner_fixture", "bee:workers", tostring(process.pid()), tostring(service), "attempt-" .. tostring(index)))
                    runners_running[index] = tostring(pid)
                    local value = assert(bounds.object(next_event(adopted):payload():data()))
                    test.eq(value.adopted, true)
                end
                process.cancel(tostring(service), "node stopping")
                for _ = 1, 2 do next_event(cancelled) end
                -- The service is still running: each runner exits first.
                for _, pid in ipairs(runners_running) do assert(process.send(pid, "bee.test.runner.release", {})) end
                local order: {string} = {}
                while #order < 3 do
                    local event = next_event(events)
                    if event.kind == process.event.EXIT then order[#order + 1] = tostring(event.from) end
                end
                test.eq(order[3], tostring(service))
                runners_running = {}
            end)
            for _, pid in ipairs(runners_running) do process.cancel(pid, "fixture ends") end
            process.cancel(tostring(service), "fixture ends")
            process.unlisten(adopted); process.unlisten(cancelled)
            if not called then error(tostring(problem)) end
        end)
        test.it("settles the attempt of a runner that crashed, with the cause of its end", function()
            local adopted = assert(process.listen("bee.test.runner.adopted", {message = true}))
            local ended = assert(process.listen("bee.test.runner.ended", {message = true}))
            assert(process.registry.register(attempts.WATCHER))
            local service = assert(process.spawn_monitored("bee.tests.placement.docker.service:runner_service_fixture", "bee:workers"))
            local pid = tostring(assert(process.spawn("bee.tests.placement.docker.service:runner_fixture", "bee:workers", tostring(process.pid()), tostring(service), "crashed")))
            local called, problem = pcall(function()
                next_event(adopted)
                assert(process.send(pid, "bee.test.runner.release", {crash = true}))
                local settled = assert(bounds.object(next_event(ended):payload():data()))
                test.eq(settled.attempt_id, "crashed")
                test.eq(settled.runner, pid)
                test.contains(tostring(settled.cause), "fixture runner crashed")
                test.is_false(settled.cancelled)
            end)
            process.cancel(tostring(service), "fixture ends")
            process.registry.unregister(attempts.WATCHER)
            process.unlisten(adopted); process.unlisten(ended)
            if not called then error(tostring(problem)) end
        end)
    end)
end
return test.run_cases(define_tests)

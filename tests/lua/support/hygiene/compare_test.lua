local test = require("test")
local owner = require("owner")
local process = require("process")
local channel = require("channel")
local events = require("events")
local system = require("system")
local demand = require("demand")
local owner_observer = require("owner_observer")
local OWNER_SERVICE = "bee.gov.service:activation_service"
local OWNER = "bee.gov.activation_worker"
local function requester()
    local events = assert(process.events())
    assert(assert(events:receive()).kind == process.event.CANCEL)
end
local function responder(expired: string, live: string)
    owner.reply(expired, {})
    owner.reply(live, {})
end
local function define_tests()
    test.describe("Suite hygiene", function()
        test.it("keeps the inspector alive when a cancelled requester cannot receive its reply", function()
            local events = assert(process.events())
            local expired = tostring(assert(process.spawn_monitored("bee.tests.support.hygiene:requester", "bee:workers")))
            assert(process.cancel(expired, "suite cancelled"))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == expired then break end
            end
            local replies = assert(process.listen("bee.test.hygiene.reply", {message = true}))
            local inspector = tostring(assert(process.spawn_monitored("bee.tests.support.hygiene:responder", "bee:workers", expired, tostring(process.pid()))))
            local answered, exited = false, false
            while not answered or not exited do
                local selected = channel.select({replies:case_receive(), events:case_receive()})
                assert(selected.ok)
                if selected.channel == replies then
                    test.eq(tostring(selected.value:from()), inspector)
                    answered = true
                elseif selected.value.kind == process.event.EXIT and tostring(selected.value.from) == inspector then
                    test.is_nil(selected.value.result and selected.value.result.error)
                    exited = true
                end
            end
            process.unlisten(replies)
        end)
        test.it("reports every resource class that exceeds the shard baseline", function()
            local before: owner.Snapshot = {processes = {resident = {source = "resident"}},
                names = {}, entries = {}, pending = {}, owners = {}}
            local after: owner.Snapshot = {processes = {resident = {source = "resident"},
                    child = {source = "fixture.child"}}, names = {fixture = "child"}, entries = {fixture = true},
                pending = {fixture = true}, owners = {fixture = true}}
            local leaks = owner.compare(before, after)
            test.eq(#leaks, 5)
            test.eq(table.concat(leaks, "\n"), "demand owner fixture\nname fixture\npending fixture\nprocess fixture.child child\nregistry fixture")
            test.eq(#owner.compare(before, before), 0)
            test.eq(#owner.compare(after, before), 0)
        end)
        test.it("accepts a replaced baseline service and rejects a second instance", function()
            local before: owner.Snapshot = {processes = {old = {source = "service", parent = "supervisor"}}, names = {}, entries = {}, pending = {}, owners = {}}
            local after: owner.Snapshot = {processes = {replacement = {source = "service", parent = "supervisor"}}, names = {}, entries = {}, pending = {}, owners = {}}
            test.eq(#owner.compare(before, after), 0)
            after.processes.extra = {source = "service", parent = "supervisor"}
            test.eq(#owner.compare(before, after), 1)
            after.processes = {replacement = {source = "service", parent = "foreign"}}
            test.eq(#owner.compare(before, after), 1)
            before.services = {service = true}
            test.eq(#owner.compare(before, after), 0)
            after.processes.extra = {source = "service", parent = "foreign"}
            test.eq(#owner.compare(before, after), 1)
        end)
        test.it("charges a retained leak once, but detects new and returning resources", function()
            local baseline: owner.Snapshot = {processes = {}, names = {}, entries = {}, pending = {}, owners = {}}
            local leaked: owner.Snapshot = {processes = {child = {source = "fixture.child"}},
                names = {fixture = "child"}, entries = {fixture = true}, pending = {fixture = true}, owners = {fixture = true}}
            local reported: {[string]: boolean} = {}
            test.eq(#owner.compare(baseline, leaked, reported), 5)
            test.eq(#owner.compare(baseline, leaked, reported), 0)
            leaked.processes.other = {source = "fixture.other"}
            test.eq(table.concat(owner.compare(baseline, leaked, reported)), "process fixture.other other")
            test.eq(#owner.compare(baseline, baseline, reported), 0)
            test.eq(#owner.compare(baseline, leaked, reported), 6)
        end)
        test.it("names a shared row a suite rewrites, not one it adds or removes", function()
            local before = {a = "100|{}", b = "200|{}"}
            test.eq(#owner.rewritten(before, before), 0)
            test.eq(#owner.rewritten(before, {a = "100|{}", b = "200|{}", c = "300|{}"}), 0)
            test.eq(#owner.rewritten(before, {a = "100|{}"}), 0)
            local changed = owner.rewritten(before, {a = "1|{}", b = "200|{}"})
            test.eq(#changed, 1)
            test.eq(changed[1], "rewritten a")
        end)
        test.it("names a demand owner's process a host still lists whatever its service reports", function()
            local before = {kept = {source = "owner:worker", parent = "root"}}
            local after = {kept = {source = "owner:worker", parent = "root"}, fresh = {source = "owner:worker", parent = "root"}, other = {source = "other:worker", parent = "root"}}
            local pids = owner.owner_processes(before, after, {["owner:worker"] = true})
            test.eq(#pids, 1)
            test.eq(pids[1], "fresh")
        end)
        test.it("reads the shard again when a snapshot catches a demand owner by its service or only by its name", function()
            local names = {service = "worker"}
            local before: owner.Snapshot = {processes = {}, names = {}, entries = {}, pending = {}, owners = {}}
            local running: owner.Snapshot = {processes = {}, names = {}, entries = {}, pending = {}, owners = {service = true}}
            local stopping: owner.Snapshot = {processes = {}, names = {worker = "pid", other = "pid"}, entries = {}, pending = {}, owners = {}}
            test.is_true(owner.caught_owner(before, running, {}, names))
            test.is_true(owner.caught_owner(before, stopping, {}, names))
            test.is_false(owner.caught_owner(stopping, stopping, {}, names))
            test.is_false(owner.caught_owner(before, stopping, {["name worker"] = true}, names))
            test.is_false(owner.caught_owner(before, {processes = {}, names = {other = "pid"}, entries = {}, pending = {}, owners = {}}, {}, names))
        end)
        test.it("waits for a process to end before it returns", function()
            local fixture = tostring(assert(process.spawn("bee.tests.support.hygiene:requester", "bee:workers")))
            local started = channel.new(1)
            local settled = channel.new(1)
            coroutine.spawn(function()
                started:send(true)
                owner.await_exit({fixture})
                settled:send(true)
            end)
            assert((started:receive()))
            local early = channel.select({settled:case_receive(), default = true})
            test.is_true(early.default == true, "returned while the process lives")
            assert(process.cancel(fixture, "suite cancelled"))
            assert((settled:receive()))
            owner.await_exit({fixture})
        end)
        test.it("retires a demand owner only once the Hive supervisor acknowledges it absent, not while a start it commanded is in flight", function()
            local updates = assert(events.subscribe("supervisor", "service.update"))
            owner_observer.stopped(OWNER_SERVICE, OWNER, updates)
            local baseline = owner.snapshot()
            local commanding = assert(process.listen("bee.test.hive.commanding", {message = true}))
            assert(process.registry.register("bee.test.hive.commanding"))
            local ok, problem = pcall(function()
                assert(demand.wake(OWNER))
                local held = assert((commanding:receive()))
                process.registry.unregister("bee.test.hive.commanding")
                local asking = channel.new(1)
                local settled = channel.new(1)
                local started = assert(system.supervisor.state(OWNER_SERVICE)).started_at
                coroutine.spawn(function()
                    local asked = false
                    owner.retire(baseline, {}, updates, function()
                        if not asked then asked = true; asking:send(true) end
                    end)
                    settled:send(true)
                end)
                local first = channel.select({asking:case_receive(), settled:case_receive()})
                test.eq(first.channel, asking, "hygiene retired the owner while the Hive supervisor's start was in flight")
                assert(process.send(tostring(held:from()), "bee.test.hive.command", {}))
                assert((settled:receive()))
                test.is_nil((process.registry.lookup(OWNER, process.registry.LOCAL)))
                local state = assert(system.supervisor.state(OWNER_SERVICE))
                test.is_true(state.started_at ~= started, "the commanded start ran before hygiene settled")
                test.eq(state.desired, "stopped")
            end)
            process.registry.unregister("bee.test.hive.commanding")
            process.unlisten(commanding)
            updates:close()
            assert(ok, tostring(problem))
        end)
    end)
end
return {run = test.run_cases(define_tests), requester = requester, responder = responder}

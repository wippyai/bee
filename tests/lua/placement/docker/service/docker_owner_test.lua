-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local channel = require("channel")
local time = require("time")
local image = require("image")
local function receive(listener: channel.Channel<process.Message<unknown>>)
    local selected = channel.select({listener:case_receive(), time.after("5s"):case_receive()})
    test.eq(selected.channel, listener)
    test.eq(selected.ok, true)
end
-- stop cancels an owner and returns once it has exited, so no owner outlives its case.
local function stop(owner: string)
    local events = assert(process.events())
    if not process.monitor(owner) then return end
    process.cancel(owner, "fixture ends")
    while true do
        local event = assert((events:receive()))
        if event.kind == process.event.EXIT and tostring(event.from) == owner then break end
    end
    process.unmonitor(owner)
end
local function define_tests()
    test.describe("Docker owner supervision", function()
        test.it("supervises on a container event while the serial Docker operation is blocked", function()
            local blocked = assert(process.listen("bee.test.docker.blocked", {message = true}))
            local stopped = assert(process.listen("bee.test.docker.stopped", {message = true}))
            local replies = assert(process.listen(image.REPLY, {message = true}))
            local watching = assert(process.listen("bee.test.docker.watching", {message = true}))
            assert(process.registry.register("bee.test.docker.watching"))
            assert(process.registry.register("bee.test.docker.attempt"))
            local owner = assert(process.spawn("bee.tests.placement.docker.service:docker_owner_fixture", "bee:workers"))
            local called, problem = pcall(function()
                assert(process.send(tostring(owner), image.REQUEST, {version = 1, request_id = "aaaa"}))
                receive(blocked)
                receive(watching)
                assert(process.registry.register("bee.test.docker.revoked"))
                assert(process.send(tostring(owner), "bee.test.docker.event", {}))
                receive(stopped)
                process.registry.unregister("bee.test.docker.attempt")
                assert(process.send(tostring(owner), "bee.test.docker.release", {}))
                receive(replies)
            end)
            stop(tostring(owner))
            process.registry.unregister("bee.test.docker.attempt")
            process.registry.unregister("bee.test.docker.revoked")
            process.registry.unregister("bee.test.docker.watching")
            process.unlisten(blocked); process.unlisten(stopped); process.unlisten(replies); process.unlisten(watching)
            if not called then error(tostring(problem)) end
        end)
        test.it("supervises again once its ended event stream reopens", function()
            local reports = assert(process.listen("bee.test.docker.stopped", {message = true}))
            assert(process.registry.register("bee.test.docker.revoked"))
            assert(process.registry.register("bee.test.docker.attempt"))
            local owner: string? = nil
            local function next_report(): boolean
                local selected = channel.select({reports:case_receive(), time.after("5s"):case_receive()})
                test.eq(selected.channel, reports)
                local value = selected.value:payload():data()
                return type(value) == "table" and value.opened == true
            end
            local called, problem = pcall(function()
                owner = tostring(assert(process.spawn("bee.tests.placement.docker.service:docker_owner_fixture", "bee:workers")))
                while not next_report() do end
                assert(process.send(assert(owner), "bee.test.docker.event", {ended = true}))
                -- A container that exits while the stream is down announces
                -- nothing; the pass after the reopened stream observes it.
                while not next_report() do end
                test.is_false(next_report())
            end)
            if owner then stop(owner) end
            process.registry.unregister("bee.test.docker.attempt")
            process.registry.unregister("bee.test.docker.revoked")
            process.unlisten(reports)
            if not called then error(tostring(problem)) end
        end)
        test.it("arms no event stream and runs no pass while no attempt is live", function()
            local blocked = assert(process.listen("bee.test.docker.blocked", {message = true}))
            local replies = assert(process.listen(image.REPLY, {message = true}))
            local watching = assert(process.listen("bee.test.docker.watching", {message = true}))
            local passes = assert(process.listen("bee.test.docker.pass", {message = true}))
            assert(process.registry.register("bee.test.docker.watching"))
            assert(process.registry.register("bee.test.docker.passes"))
            local owner = assert(process.spawn("bee.tests.placement.docker.service:docker_owner_fixture", "bee:workers"))
            local called, problem = pcall(function()
                -- The owner handles the request in a later iteration than any
                -- stream it would open or pass it would start, and reports
                -- from one process arrive in order.
                assert(process.send(tostring(owner), image.REQUEST, {version = 1, request_id = "bbbb"}))
                receive(blocked)
                test.is_true(channel.select({watching:case_receive(), default = true}).default, "a quiet owner opened the event stream")
                test.is_true(channel.select({passes:case_receive(), default = true}).default, "a quiet owner ran a supervision pass")
                assert(process.send(tostring(owner), "bee.test.docker.release", {}))
                receive(replies)
                test.is_true(channel.select({watching:case_receive(), default = true}).default, "a quiet owner opened the event stream")
                test.is_true(channel.select({passes:case_receive(), default = true}).default, "a quiet owner ran a supervision pass")
            end)
            stop(tostring(owner))
            process.registry.unregister("bee.test.docker.watching")
            process.registry.unregister("bee.test.docker.passes")
            process.unlisten(blocked); process.unlisten(replies); process.unlisten(watching); process.unlisten(passes)
            if not called then error(tostring(problem)) end
        end)
        test.it("settles live attempts in one last pass before it stops", function()
            local passes = assert(process.listen("bee.test.docker.pass", {message = true}))
            local events = assert(process.events())
            assert(process.registry.register("bee.test.docker.attempt"))
            assert(process.registry.register("bee.test.docker.sweep_hold"))
            local owner: string? = nil
            local called, problem = pcall(function()
                owner = tostring(assert(process.spawn_monitored("bee.tests.placement.docker.service:docker_owner_fixture", "bee:workers")))
                -- The startup pass is held; the owner is cancelled under it.
                local held = assert((passes:receive()))
                process.cancel(assert(owner), "node stopping")
                assert(process.send(tostring(held:from()), "bee.test.docker.pass.release", {}))
                local selected = channel.select({passes:case_receive(), events:case_receive(), time.after("5s"):case_receive()})
                test.eq(selected.channel, passes)
                process.registry.unregister("bee.test.docker.sweep_hold")
                assert(process.send(tostring(selected.value:from()), "bee.test.docker.pass.release", {}))
                while true do
                    local ended = channel.select({events:case_receive(), time.after("5s"):case_receive()})
                    test.eq(ended.channel, events)
                    if ended.value.kind == process.event.EXIT and tostring(ended.value.from) == owner then break end
                end
                owner = nil
            end)
            process.registry.unregister("bee.test.docker.sweep_hold")
            process.registry.unregister("bee.test.docker.attempt")
            if owner then stop(owner) end
            process.unlisten(passes)
            if not called then error(tostring(problem)) end
        end)
    end)
end
return test.run_cases(define_tests)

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
            process.cancel(tostring(owner), "fixture ends")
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
            if owner then process.cancel(owner, "fixture ends") end
            process.registry.unregister("bee.test.docker.attempt")
            process.registry.unregister("bee.test.docker.revoked")
            process.unlisten(reports)
            if not called then error(tostring(problem)) end
        end)
    end)
end
return test.run_cases(define_tests)

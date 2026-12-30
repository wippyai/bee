-- SPDX-License-Identifier: MIT
local test = require("test")
local events = require("events")
local system = require("system")
local funcs = require("funcs")
local authority = require("authority")
local bounds = require("bounds")
local transitions = require("transitions")
local person = require("person")
local node_scan = require("node_scan")

local SENTINEL = "sk-bee-sentinel-service-9d2e"
local FAILING = "bee.tests.diagnostics:failing"
local FINISHING = "bee.tests.diagnostics:finishing"
local TITLED = "bee.tests.diagnostics:titled_failing"

local function state(status: string, details: string?): transitions.State
    return {id = "test:service", status = status, details = details}
end

-- Starts the service and waits on supervisor updates for a status that follows
-- its last attempt. Between attempts a service runs without error details.
local function settled(id: string, status: string, retries: integer)
    local subscription = assert(events.subscribe("supervisor", "service.update"))
    local updates = subscription:channel()
    assert(events.send("supervisor", "service.start", id))
    while true do
        local current = system.supervisor.state(id)
        if current and current.status == status and current.retry_count == retries then break end
        local _, open = updates:receive()
        assert(open, "supervisor updates ended")
    end
    subscription:close()
end

local function define_tests()
    test.describe("service failures", function()
        test.it("keeps and announces an error reached from a running or starting service", function()
            local seen: transitions.Seen = {}
            test.eq(transitions.observe(seen, state("starting")).record, false)
            local failed = transitions.observe(seen, state("failed", "boom"))
            test.eq(failed.record, true)
            test.eq(failed.announce, true)
            test.eq(transitions.observe(seen, state("failed", "boom")).record, false)
            test.eq(transitions.observe(seen, state("starting")).record, false)
            test.eq(transitions.observe(seen, state("running")).record, false)
            local exited = transitions.observe(seen, state("exited", "boom"))
            test.eq(exited.record, true)
            test.eq(exited.announce, true)
        end)
        test.it("treats an exit without an error as done", function()
            local seen: transitions.Seen = {}
            transitions.observe(seen, state("running"))
            local done = transitions.observe(seen, state("exited"))
            test.eq(done.record, false)
            test.eq(done.announce, false)
        end)
        test.it("keeps an error of a stopping service without announcing it", function()
            local seen: transitions.Seen = {}
            transitions.observe(seen, state("stopping"))
            local failed = transitions.observe(seen, state("failed", "stop refused"))
            test.eq(failed.record, true)
            test.eq(failed.announce, false)
        end)
        test.it("announces a failure reached after a missed update, and a new run's failure", function()
            local seen: transitions.Seen = {}
            transitions.observe(seen, {id = "test:missed", status = "exited", run = "1:0"})
            local missed = transitions.observe(seen, {id = "test:missed", status = "failed", details = "boom", run = "2:0"})
            test.eq(missed.record, true)
            test.eq(missed.announce, true)
            local again = transitions.observe(seen, {id = "test:missed", status = "failed", details = "boom", run = "3:0"})
            test.eq(again.record, true)
            test.eq(again.announce, true)
        end)
        test.it("decides from the update it received, though the service has already moved on", function()
            local subscription = assert(events.subscribe("bee.attention", "service.failed"))
            local attention = subscription:channel()
            local id = "test:restarted-before-read"
            assert(events.send("supervisor", "service.update", id, {id = id, status = "failed",
                details = "refused " .. SENTINEL, started_at = 1, retry_count = 1}))
            assert(events.send("supervisor", "service.update", id, {id = id, status = "running", started_at = 2, retry_count = 2}))
            local announced = ""
            while announced ~= id do
                local event, open = attention:receive()
                assert(open, "attention events ended")
                announced = tostring(assert(bounds.object(event.data)).service)
            end
            subscription:close()
            local held = assert(person.entry("service", id), "the failure that passed is not kept")
            test.contains(held.cause, SENTINEL)
        end)
        test.it("holds no error text of a service, and forgets a removed one", function()
            local seen: transitions.Seen = {}
            transitions.observe(seen, {id = "test:held", status = "failed", details = string.rep(SENTINEL, 1000), run = "1:0"})
            local observed = assert(seen["test:held"])
            for _, field in pairs(observed) do
                test.is_true(#tostring(field) <= 64)
                test.is_nil((tostring(field):find(SENTINEL, 1, true)))
            end

            local subscription = assert(events.subscribe("bee.attention", "service.failed"))
            local attention = subscription:channel()
            local id = "test:removed-and-installed-again"
            local function fails()
                assert(events.send("supervisor", "service.update", id, {id = id, status = "failed", details = SENTINEL,
                    started_at = 1, retry_count = 0}))
            end
            local function announced()
                local heard = ""
                while heard ~= id do
                    local event, open = attention:receive()
                    assert(open, "attention events ended")
                    heard = tostring(assert(bounds.object(event.data)).service)
                end
            end
            fails()
            announced()
            assert(events.send("supervisor", "service.remove", id))
            fails()
            announced()
            subscription:close()
        end)
        test.it("reads removals and failures in the order the supervisor reports them", function()
            local subscription = assert(events.subscribe("bee.attention", "service.failed"))
            local attention = subscription:channel()
            local id, last = "test:removed-in-turn", "test:sent-last"
            local function fails(service: string)
                assert(events.send("supervisor", "service.update", service, {id = service, status = "failed",
                    details = SENTINEL, started_at = 1, retry_count = 0}))
            end
            local installs = 8
            for _ = 1, installs do
                fails(id)
                assert(events.send("supervisor", "service.remove", id))
            end
            fails(last)
            local heard = 0
            while true do
                local event, open = attention:receive()
                assert(open, "attention events ended")
                local service = tostring(assert(bounds.object(event.data)).service)
                if service == last then break end
                if service == id then heard = heard + 1 end
            end
            subscription:close()
            test.eq(heard, installs)
        end)
        test.it("lists services to the holder of the Processes permission alone, though any function may be called", function()
            local reply, problem = funcs.new():with_scope(authority.scope({"bee.tests.diagnostics:caller_policy"}))
                :call("bee.apps.processes:services", {})
            assert(not problem, tostring(problem))
            local answered = assert(bounds.object(reply))
            test.is_nil(answered.states)
            test.eq(answered.problem, "the service list is not allowed to this caller")
        end)
        test.it("keeps a failed service's text for the person, announces it and leaves a finished one be", function()
            local subscription = assert(events.subscribe("bee.attention", "service.failed"))
            local attention = subscription:channel()
            settled(FINISHING, "exited", 0)
            settled(FAILING, "failed", 2)
            local announced = ""
            while announced ~= FAILING do
                local event, open = attention:receive()
                assert(open, "attention events ended")
                local data = assert(bounds.object(event.data))
                test.is_nil((tostring(data.service):find(SENTINEL, 1, true)))
                test.is_true(data.service ~= FINISHING)
                announced = tostring(data.service)
            end
            subscription:close()
            local held = assert(person.entry("service", FAILING), "the service's error is not kept")
            test.contains(held.cause, SENTINEL)
            test.eq(held.label, FAILING)
            test.eq(held.reason, "the supervisor reports it " .. held.stage)
            test.is_nil((held.label:find(SENTINEL, 1, true)))
            test.eq(person.entry("service", FINISHING), nil)
            test.eq(node_scan.holding(SENTINEL), nil)
            local listed, list_error = funcs.call("bee.apps.processes:services", {})
            assert(not list_error, tostring(list_error))
            local found = false
            for _, value in ipairs(assert(bounds.array(assert(bounds.object(listed)).states, 1024))) do
                local row = assert(bounds.object(value))
                if row.id == FAILING then found = true; test.eq(row.details, true) end
                for _, field in pairs(row) do test.is_nil((tostring(field):find(SENTINEL, 1, true))) end
            end
            test.is_true(found)
        end)
        test.it("names a failed service by its title without invisible formatting characters", function()
            local subscription = assert(events.subscribe("bee.attention", "service.failed"))
            local attention = subscription:channel()
            settled(TITLED, "failed", 2)
            local announced = ""
            while announced ~= TITLED do
                local event, open = attention:receive()
                assert(open, "attention events ended")
                announced = tostring(assert(bounds.object(event.data)).service)
            end
            subscription:close()
            local held = assert(person.entry("service", TITLED), "the service's error is not kept")
            test.eq(held.label, "Relay of the hive")
        end)
    end)
end

return {run = test.run_cases(define_tests)}

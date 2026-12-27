local history_values = require("history_values")
local test = require("test")
local security = require("security")
local probe = require("probe")
local viz = require("viz")

local function snapshot(executed: integer?, hosts: {[string]: integer}, heap: integer?, queue: integer?): probe.Snapshot
    return {
        processes = {},
        services = {},
        heap = heap,
        heap_objects = 8,
        reserved = 256,
        gc_cycles = 2,
        goroutines = 4,
        queue = queue,
        executed = executed,
        host_executed = hosts,
        error = "",
    }
end

local function define_tests()
    test.describe("Process sampler history", function()
        test.it("carries declared ownership into service samples", function()
            local sample = probe.sample_with({
                hosts = function(): (unknown,unknown?) return {},nil end,
                processes = function(id: string): (unknown,unknown?) return {},nil end,
                services = function(): (unknown,unknown?) return {{id = "extension:worker",status = "running",desired = "running",retry_count = 0}},nil end,
                declarations = function(): ({[string]: {title: string?,owner: string?}}?,string?)
                    return {["extension:worker"] = {title = "Worker",owner = "bee/bee"}},nil
                end,
                memory = function(): (unknown,unknown?) return {heap_alloc = 1,heap_objects = 1,sys = 1,num_gc = 1},nil end,
                goroutines = function(): (unknown,unknown?) return 1,nil end,
            })
            test.eq(sample.services[1].owner,"bee/bee")
            test.eq(sample.services[1].title,"Worker")
        end)
        test.it("may read the declaration that titles a service", function()
            local policy = assert(security.policy("bee.apps.processes:service_titles"))
            local app = assert(security.new_actor("bee.application:w:processes"))
            for _, action in ipairs({"registry.snapshot", "registry.get"}) do
                test.eq(policy:evaluate(app, action, "bee.threads.service:service"), "allow", action)
            end
        end)
        test.it("records the first sample as a rate gap", function()
            local history = history_values.new_history()
            history_values.append(history, snapshot(10, {main = 10}, 128, 2), nil, 0)

            test.eq(#viz.values(history.heap), 1)
            test.eq(viz.values(history.heap)[1], 128)
            test.eq(viz.values(history.queue)[1], 2)
            test.is_true(viz.is_gap(viz.values(history.rate)[1]))
        end)

        test.it("computes scheduler rate from stable host counters", function()
            local history = history_values.new_history()
            local previous = snapshot(10, {main = 10}, 128, 2)
            local current = snapshot(16, {main = 16}, 144, 3)
            history_values.append(history, current, previous, 2)

            test.eq(viz.values(history.rate)[1], 3)
            test.eq(viz.values(history.heap)[1], 144)
            test.eq(viz.values(history.queue)[1], 3)
        end)

        test.it("leaves an explicit gap for resets and host changes", function()
            local history = history_values.new_history()
            local previous = snapshot(16, {main = 16}, 144, 3)
            history_values.append(history, snapshot(2, {main = 2}, 160, 4), previous, 1)
            history_values.append(history, snapshot(3, {main = 3, worker = 1}, 176, 5), previous, 1)

            test.is_true(viz.is_gap(viz.values(history.rate)[1]))
            test.is_true(viz.is_gap(viz.values(history.rate)[2]))
        end)

        test.it("keeps missing metrics as gaps instead of zeroes", function()
            local history = history_values.new_history()
            history_values.append(history, snapshot(nil, {}, nil, nil), nil, 1)

            test.is_true(viz.is_gap(viz.values(history.heap)[1]))
            test.is_true(viz.is_gap(viz.values(history.queue)[1]))
            test.is_true(viz.is_gap(viz.values(history.rate)[1]))
            local unavailable = snapshot(nil, {}, nil, nil)
            history_values.append(history, unavailable, unavailable, 1)
            test.is_true(viz.is_gap(viz.values(history.rate)[2]))
            history_values.append(history, snapshot(0, {}, 0, 0), snapshot(0, {}, 0, 0), math.huge)
            test.is_true(viz.is_gap(viz.values(history.rate)[3]))
        end)

        test.it("bounds every series to the same sixty samples", function()
            local history = history_values.new_history()
            local previous: probe.Snapshot? = nil
            for value = 1, 65 do
                local current = snapshot(value, {main = value}, value, value)
                history_values.append(history, current, previous, 1)
                previous = current
            end

            test.eq(#viz.values(history.heap), 60)
            test.eq(#viz.values(history.rate), 60)
            test.eq(#viz.values(history.queue), 60)
            test.eq(viz.values(history.heap)[1], 6)
            test.eq(viz.values(history.rate)[1], 1)
            test.eq(viz.latest(history.queue), 65)
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local system = require("system")
local time = require("time")
local bounds = require("bounds")
local RESIDENT = {
    ["bee.hive.service:supervisor"] = "bee.hive.supervisor",
    ["bee.node.service:owner"] = "bee.node",
    ["bee.threads.service:threads"] = "bee.threads",
    ["bee.sync.service:sync"] = "bee.sync",
    ["bee.placement.docker.service:image_owner"] = "bee.placement.docker/image",
    ["bee.placement.native.service:runner_service"] = "bee.placement.runners",
}
local DEMAND = {
    ["bee.gateway.service:external"] = true,
    ["bee.gov.service:activation_worker"] = true,
    ["bee.node.service:tests"] = true,
    ["bee.placement.native.service:sweeper"] = true,
    ["bee.gateway.service:worker"] = true,
    ["bee.gateway.service:publication_worker"] = true,
}
local LISTENER = "bee.diagnostics.service:listener"

-- steps answers how many times the one process running source was scheduled.
local function steps(source: string): integer
    local found: {integer} = {}
    for _, raw in ipairs(assert(system.hosts.list())) do
        local id = assert(bounds.id(assert(bounds.object(raw)).id))
        for _, record in ipairs(assert(system.hosts.processes(id))) do
            local item = assert(bounds.object(record))
            if item.source == source then found[#found + 1] = assert(bounds.count(item.steps)) end
        end
    end
    test.eq(#found, 1, source)
    return found[1]
end

local function define_tests()
    test.describe("Idle node service residency", function()
        test.it("runs exactly Hive, Node, Threads, Sync, the Docker owner and the runner service within the audited set", function()
            local counts: {[string]: integer} = {}
            for _, raw in ipairs(assert(system.hosts.list())) do
                local host = assert(bounds.object(raw))
                local id = assert(bounds.id(host.id))
                for _, record in ipairs(assert(system.hosts.processes(id))) do
                    local item = assert(bounds.object(record))
                    local source = bounds.id(item.source) or ""
                    test.eq(DEMAND[source], nil, "idle owner: " .. source)
                    if RESIDENT[source] then counts[source] = (counts[source] or 0) + 1 end
                end
            end
            for source, name in pairs(RESIDENT) do
                test.eq(counts[source], 1, source)
                test.is_true(process.registry.lookup(name, process.registry.LOCAL) ~= nil, name)
            end
        end)
        test.it("leaves the diagnostics listener unscheduled while no service changes", function()
            local before = steps(LISTENER)
            time.sleep("1s")
            test.eq(steps(LISTENER), before)
        end)
    end)
end
return test.run_cases(define_tests)

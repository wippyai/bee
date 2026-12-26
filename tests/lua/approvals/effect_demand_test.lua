-- SPDX-License-Identifier: MIT
local test = require("test")
local sql = require("sql")
local process = require("process")
local events = require("events")
local channel = require("channel")
local time = require("time")
local system = require("system")
local bounds = require("bounds")
local demand = require("demand")
local function stopped(id: string, updates: events.Subscription)
    local deadline = time.after("10s")
    while true do
        local owner = assert(system.supervisor.state(id))
        if owner.desired == "stopped" and (owner.status == "stopped" or owner.status == "exited") then return end
        local selected = channel.select({updates:channel():case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "owner does not stop: " .. tostring(owner.status))
    end
end
local function define_tests()
    test.describe("Owner demand", function()
        test.it("retains completed boot gates across repeated demand for every owner", function()
            local updates = assert(events.subscribe("supervisor", "service.update"))
            local accepted = assert(process.listen(demand.ACCEPTED, {message = true}))
            local db = assert(sql.get("bee:db"))
            local function starts(): integer
                local rows = assert(db:query("SELECT COUNT(*) AS count FROM bee_test_recovery_starts"))
                return assert(bounds.integer(rows[1].count))
            end
            local before = starts()
            local boot = assert(system.supervisor.state("wippy.bootloader:bootloader.service")).started_at
            test.is_true(before > 0)
            local ok, failure = pcall(function()
                for _, target in ipairs({
                    {name = "bee.gov.activation_worker", service = "bee.gov.service:activation_service"},
                    {name = "bee.node.tests", service = "bee.node.service:tests_service"},
                    {name = "bee.gateway.external", service = "bee.gateway.service:external_service"},
                    {name = "bee.placement.sweeper", service = "bee.placement.native.service:sweeper_service"},
                }) do
                    for index = 1, 3 do
                        assert(demand.dispatch(target.name, {request_id = "boot-gate-" .. tostring(index)}))
                        local selected = channel.select({accepted:case_receive(), time.after("10s"):case_receive()})
                        test.eq(selected.channel, accepted, target.name)
                        stopped(target.service, updates)
                        test.eq(starts(), before, target.name .. " demand reruns boot restoration")
                        test.eq(assert(system.supervisor.state("wippy.bootloader:bootloader.service")).started_at, boot,
                            target.name .. " demand reruns the bootloader")
                        test.eq(assert(system.supervisor.state("bee:changes")).status, "running")
                    end
                end
            end)
            db:release(); process.unlisten(accepted); updates:close()
            if not ok then error(tostring(failure)) end
        end)
    end)
end
return test.run_cases(define_tests)

local test = require("test")
local setup = require("setup")
local point_count = require("point_count")
local resolution = require("resolution")
local catalog = require("catalog")
local registry = require("registry")
type Plan = {choice: resolution.Choice, mode: string, placement_kind: string, catalog_generation: integer}
local POLICY = "bee.driver.muse.security:launch_policy_muse_window"
-- with_muse runs a case on a host that has Muse, whatever this one has.
local function with_muse(body: () -> ())
    local original, installed = assert(registry.get(POLICY)), assert(registry.get(POLICY))
    installed.data.executables, installed.data.executable_env = {muse = "/bin/true"}, nil
    local changes = assert(registry.snapshot()):changes()
    changes:update(installed)
    assert(changes:apply())
    local ok, failure = pcall(body)
    local restore = assert(registry.snapshot()):changes()
    restore:update(original)
    assert(restore:apply())
    if not ok then error(tostring(failure)) end
end
local function plan(mode: string): Plan
    local choice, fault = resolution.choose(assert(catalog.pin()), {binding_ref = "bee.drivers.muse.binding:binding", policy_ref = POLICY, profile_id = "window"})
    if not choice then error(tostring(fault and fault.message)) end
    return {choice = choice, mode = mode, placement_kind = "native", catalog_generation = 1}
end
local function cases()
    test.describe("Driver configuration preview", function()
        test.it("lists Muse configuration consent before a native attempt exists", function() with_muse(function()
            local requirements, err = setup.requirements(plan("window"))
            test.is_nil(err)
            test.not_nil(requirements)
            test.eq(assert(requirements)[1].provider, "muse")
        end) end)
        test.it("reuses a configuration delivery for identical inputs and builds a new one when an input changes", function() with_muse(function()
            local memo = setup.new_memo()
            local deliveries = point_count.open("bee.test.configuration.delivered")
            local ok, failure = pcall(function()
                assert(setup.requirements(plan("window"), memo))
                test.eq(deliveries:count(), 1)
                assert(setup.requirements(plan("window"), memo))
                test.eq(deliveries:count(), 0, "identical inputs built the delivery again")
                assert(setup.requirements(plan("session"), memo))
                test.eq(deliveries:count(), 1, "a changed input reused the delivery")
                assert(setup.requirements(plan("window"), setup.new_memo()))
                test.eq(deliveries:count(), 1, "a new memo reused a delivery")
            end)
            deliveries:close()
            if not ok then error(tostring(failure)) end
        end) end)
    end)
end
return test.run_cases(cases)

local test = require("test")
local setup = require("setup")
local point_count = require("point_count")
local function cases()
    test.describe("Driver configuration preview", function()
        test.it("lists Muse configuration consent before a native attempt exists", function()
            local requirements, err = setup.requirements({binding_ref = "bee.drivers.muse.binding:binding",
                policy_ref = "bee.driver.muse.security:launch_policy_muse_window", profile_id = "window",
                mode = "window", effective_profile = nil})
            test.is_nil(err)
            test.not_nil(requirements)
            test.eq(assert(requirements)[1].provider, "muse")
        end)
        test.it("reuses a configuration delivery for identical inputs and builds a new one when an input changes", function()
            local function plan(mode: string): {binding_ref: string, policy_ref: string, profile_id: string, mode: string, effective_profile: unknown}
                return {binding_ref = "bee.drivers.muse.binding:binding", policy_ref = "bee.driver.muse.security:launch_policy_muse_window",
                    profile_id = "window", mode = mode, effective_profile = nil}
            end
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
        end)
    end)
end
return test.run_cases(cases)

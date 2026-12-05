-- SPDX-License-Identifier: MIT
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local principals = require("principals")
local policy = require("policy")
local definitions = require("definitions")
local function define_tests()
    test.describe("Pi host wiring", function()
        test.it("activates the Pi binding", function()
            local data = assert(bounds.object(assert(registry.get("bee.harness.launch:harness_activation")).data))
            local found = false
            for _, binding in ipairs(principals.items(data.bindings)) do if binding == "bee.drivers.pi.binding:binding" then found = true end end
            test.is_true(found)
        end)
        test.it("declares a window and a research batch definition over decodable policies without hooks", function()
            local expected = {
                ["bee.driver.pi.profiles:default_window"] = {policy = "bee.driver.pi.security:launch_policy_pi_window", menu = true, mode = "window", profile = "window"},
                ["bee.driver.pi.profiles:research_batch"] = {policy = "bee.driver.pi.security:launch_policy_pi_batch", menu = false, mode = "batch", profile = "batch"},
            }
            for ref, want in pairs(expected) do
                local definition, definition_error = definitions.decode(ref, assert(registry.get(ref)))
                if not definition then error(tostring(definition_error)) end
                test.eq(definition.policy_ref, want.policy)
                test.eq(definition.default_mode, want.mode)
                test.eq(definition.profile_id, want.profile)
                test.eq(definition.presentation.start_menu, want.menu)
                test.eq(table.concat(definition.credentials, ","), "pi_anthropic_key,pi_openai_key")
                local entry = assert(registry.get(want.policy))
                local decoded, policy_error = policy.decode(want.policy, entry, function(_: string): (string?, string?) return "/usr/bin/pi", nil end)
                if not decoded then error(tostring(policy_error)) end
                test.eq(#principals.items(assert(bounds.object(entry.data)).gateway_hooks), 0)
            end
        end)
    end)
end
return test.run_cases(define_tests)

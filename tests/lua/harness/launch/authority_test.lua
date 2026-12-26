-- MIT. When a later start of a session needs the person again: only when it
-- may do more than the start they last approved.
local test = require("test")
local authority = require("authority")
local resolution = require("resolution")
local WORKSPACE = string.rep("a", 32)
local DEFINITION = "bee.driver.claude.profiles:default_window"
local function held(change: ((resolution.Plan) -> ())?): authority.Authority
    local plan = assert((resolution.resolve(DEFINITION, "window", WORKSPACE)))
    if change then change(plan) end
    return resolution.session_admission(plan).authority
end
local function define_tests()
    test.describe("Restart authority", function()
        test.it("asks nothing of the same start, of less, or of changed measurements", function()
            local approved = held()
            test.eq(#authority.wider(approved, held()), 0)
            test.eq(#authority.wider(approved, held(function(plan)
                table.remove(plan.choice.policy.gateway_tools)
                plan.definition.credentials = {}
            end)), 0)
            test.eq(#authority.wider(approved, held(function(plan)
                plan.binding_digest, plan.policy_digest, plan.saved_profile_revision = string.rep("1", 64), string.rep("2", 64), 9
            end)), 0)
        end)
        test.it("names each power a policy, profile or driver change adds", function()
            local approved = held()
            local more = authority.wider(approved, held(function(plan)
                local policy = plan.choice.policy
                policy.executables.claude = "/tmp/other/claude"
                policy.gateway_tools[#policy.gateway_tools + 1] = "workspace_remove"
                policy.environment.NEW_VARIABLE = "value"
                plan.effective_profile.provider.permission_mode = "everything"
                plan.effective_profile.bee.files = {{workspace_id = WORKSPACE, resource = "notes", subpath = "", access = "write"}}
            end))
            local text = table.concat(more, "\n")
            for _, power in ipairs({"run claude /tmp/other/claude", "use the Bee tool workspace_remove", "set the variable NEW_VARIABLE value",
                "run in the permission mode everything", "read the folder", "write the folder"}) do
                test.is_true(text:find(power, 1, true) ~= nil, power .. " in " .. text)
            end
            test.eq(#more, 6, text)
        end)
        test.it("asks about everything when the session records no approved start", function()
            test.is_true(#authority.wider(nil, held()) > 0)
        end)
    end)
end
return test.run_cases(define_tests)

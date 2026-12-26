local test = require("test")
local bounds = require("bounds")
local direct = require("direct")
local part_request = require("part_request")
local WORKSPACE = "0123456789abcdef0123456789abcdef"
type Object = {[string]: unknown}
local function request(): part_request.Request
    return {request_id = "resume-1", definition_ref = "bee.driver.claude.profiles:default_window", workspace_id = WORKSPACE,
        brief = "", mode = "window", saved_profile_id = "saved", overrides = {name = "fixture"}, session_key = "window-session:origin",
        continuation = {origin_request_id = "origin", previous_attempt_id = "attempt:origin", thread_id = "thread:origin"}}
end
return test.run_cases(function()
    test.describe("Agent window start", function()
        test.it("asks the start entry for exactly what the window was asked, and gives its refusal", function()
            local heard: {{target: string, input: Object}} = {}
            local _, refused = direct.start(request(), function(target: string, input: unknown): (unknown, string?)
                heard[#heard + 1] = {target = target, input = assert(bounds.object(input))}
                return {ok = false, error = {code = "CONFLICT", message = "fixture stops here"}}, nil
            end)
            test.eq(#heard, 1)
            test.eq(heard[1].target, "bee.harness.launch:start")
            test.eq(heard[1].input.request_id, "resume-1")
            test.eq(heard[1].input.session_key, "window-session:origin")
            test.eq(heard[1].input.saved_profile_id, "saved")
            test.eq(refused and refused.error and refused.error.message, "fixture stops here")
        end)
    end)
end)

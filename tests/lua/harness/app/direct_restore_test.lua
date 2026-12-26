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
-- host answers setup with one reply and refuses the start it hears.
local function host(setup: Object): ((string, unknown) -> (unknown, string?), {{target: string, input: Object}})
    local heard: {{target: string, input: Object}} = {}
    return function(target: string, input: unknown): (unknown, string?)
        heard[#heard + 1] = {target = target, input = assert(bounds.object(input))}
        if target == "bee.harness.binding:setup" then return setup, nil end
        return {ok = false, error = {code = "CONFLICT", message = "fixture stops here"}}, nil
    end, heard
end
return test.run_cases(function()
    test.describe("Agent window restore", function()
        test.it("runs the host setup of the saved launch before it starts its continuation", function()
            local call, heard = host({ok = true, resources = {"session"}, credentials = {}})
            local _, refused = direct.run(request(), nil, call)
            test.eq(#heard, 2)
            test.eq(heard[1].target, "bee.harness.binding:setup")
            test.eq(heard[2].target, "bee.harness.launch:start")
            test.eq(heard[2].input.request_id, "resume-1")
            test.eq(heard[2].input.session_key, "window-session:origin")
            test.eq(refused and refused.error and refused.error.message, "fixture stops here")
            local sent = heard[1].input
            test.eq(sent.workspace_id, WORKSPACE)
            test.eq(sent.definition_ref, "bee.driver.claude.profiles:default_window")
            test.eq(sent.mode, "window")
            test.eq(sent.saved_profile_id, "saved")
            test.eq((assert(bounds.object(sent.overrides))).name, "fixture")
        end)
        test.it("refuses the continuation with the setup's reason and starts nothing", function()
            local call, heard = host({ok = false, error = "host setup has no root for session"})
            local started, refused = direct.run(request(), nil, call)
            test.is_nil(started)
            test.eq(#heard, 1)
            test.eq(refused and refused.error and refused.error.message, "host setup has no root for session")
        end)
        test.it("starts in the working folder setup names and refuses a path in its place", function()
            local call, heard = host({ok = true, resources = {"project", "session"}, credentials = {}, workdir = "folder-0123456789abcdef"})
            direct.run(request(), nil, call)
            test.eq(heard[2].input.workdir, "folder-0123456789abcdef")
            local other, other_heard = host({ok = true, resources = {"project"}, credentials = {}, workdir = "/etc/passwd"})
            local _, refused = direct.run(request(), nil, other)
            test.eq(#other_heard, 1)
            test.eq(refused and refused.error and refused.error.code, "UNAVAILABLE")
        end)
    end)
end)

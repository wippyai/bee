-- MIT. A start key answers for the attempt it made, whatever changed since.
-- It fails while a start resolves its plan before it looks for its key; the
-- plan is os-design/part3-contract.md, step 3.
local test = require("test")
local fixture = require("fixture")
local call, value = fixture.call, fixture.value

local function define_tests()
    test.describe("Start key", function()
        local workspace = fixture.prepare()
        test.it("L1 answers a retried start with its attempt after the launch policy changed", function()
            local request = {request_id = fixture.fresh("request"), definition_ref = fixture.DEFINITION, workspace_id = workspace, brief = "ping"}
            local started = value(call("bee.tests.harness.launch:start", request))
            test.eq(fixture.await_settled(tostring(started.thread_id), tostring(started.attempt_id)).answer, "pong")
            fixture.with_entry(fixture.POLICY, function(data) data.executables, data.executable_env = {}, {} end, function()
                test.eq(value(call("bee.tests.harness.launch:start", request)).attempt_id, started.attempt_id)
            end)
        end)
        fixture.restore_host()
    end)
end
return test.run_cases(define_tests)

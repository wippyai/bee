-- SPDX-License-Identifier: MIT
-- A placement admits no working folder and no profile file in Bee's state.
local test = require("test")
local env = require("env")
local exec = require("exec")
local quote = require("quote")
local uuid = require("uuid")
local spec_fixture = require("spec_fixture")
local environment = require("environment")
local types = require("types")

local MACHINE = "bee.node:machine"

local function shell(command: string): string
    local executor = assert(exec.get("bee.node:path_executor"))
    local proc = assert(executor:exec(quote.line({"sh", "-c", command})))
    local stdout = assert(proc:stdout_stream())
    assert(proc:start())
    local output = stdout:read(8192)
    stdout:close()
    local code = proc:wait()
    executor:release()
    assert(code == 0, "fixture command failed: " .. command)
    return (tostring(output or ""):gsub("\n$", ""))
end

local function request(worked: string, file: string?): types.Spec
    local id = "private-" .. assert(uuid.v7())
    local grants = {}
    if file then
        grants[1] = {workspace_id = "workspace-1", name = "notes", root_ref = MACHINE, subpath = (file:gsub("^/", "")), access = "read"}
    end
    return spec_fixture.spec({idempotency_key = id, owner_id = "bee.test", owner_incarnation = 1, action_id = id, attempt_id = id,
        binding_ref = "bee.tests.placement.native:fixture_agent_binding", policy_ref = "bee.tests.placement.native:test_launch_policy_without_provider",
        launch = {executable = "sh", argv = {}, environment = {}, working_directory_ref = "project", readiness = "none"},
        resources = {{name = "project", root_ref = MACHINE, subpath = (worked:gsub("^/", "")), access = "write", purpose = "project"}},
        profile_grants = grants})
end

local function define_tests()
    test.describe("placement folders and Bee's private state", function()
        test.it("refuses the state folder as a working folder or profile file and keeps the project", function()
            local database = assert(env.get("bee:db_path"))
            local state = shell("cd -P -- " .. quote.posix(database:match("^(.*)/[^/]*$") or ".") .. " && pwd -P")
            local project = assert(state:match("^(.*)/[^/]+$"))
            local scratch = project .. "/private-placement"
            shell("mkdir -p " .. quote.posix(scratch) .. " && ln -sfn " .. quote.line({state, scratch .. "/link"}))
            for _, worked in ipairs({state, scratch .. "/link"}) do
                local code, reason = environment.record_folders(request(worked))
                test.eq(code, "DENIED", worked)
                test.contains(tostring(reason), "private state")
            end
            local code, reason = environment.record_folders(request(scratch, state))
            test.eq(code, "DENIED")
            test.contains(tostring(reason), "private state")
            test.is_nil((environment.record_folders(request(project))))
            test.is_nil((environment.record_folders(request(scratch, project))))
        end)
    end)
end

return test.run_cases(define_tests)

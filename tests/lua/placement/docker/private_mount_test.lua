-- SPDX-License-Identifier: MIT
-- A container given a folder that holds a state folder cannot read it.
local test = require("test")
local exec = require("exec")
local quote = require("quote")
local uuid = require("uuid")
local private_paths = require("private_paths")
local private_check = require("private_check")

local CONTAINERS = "bee.tests.placement.docker:mount_executor"

local function run(executor_ref: string, command: string, options: {[string]: unknown}?): (integer, string)
    local executor = assert(exec.get(executor_ref))
    local proc = assert(executor:exec(command, options))
    local stdout = nil
    if executor_ref == CONTAINERS then
        assert(proc:start())
        stdout = assert(proc:stdout_stream())
    else
        stdout = assert(proc:stdout_stream())
        assert(proc:start())
    end
    local chunks: {string} = {}
    while true do
        local chunk = stdout:read(4096)
        if not chunk or chunk == "" then break end
        chunks[#chunks + 1] = tostring(chunk)
    end
    stdout:close()
    local code = proc:wait()
    executor:release()
    return math.floor(tonumber(code) or -1), table.concat(chunks)
end

local function shell(command: string): string
    local code, output = run(private_paths.EXECUTOR, quote.line({"sh", "-c", command}))
    assert(code == 0, "fixture command failed: " .. command)
    return (output:gsub("\n$", ""))
end

local function define_tests()
    test.describe("Docker mounts and Bee's private state", function()
        for _, state in ipairs({".bee", ".wippy"}) do
            test.it("hides the state folder " .. state .. " inside the mounted project", function()
                local base = shell("pwd -P") .. "/private-mount/" .. assert(uuid.v7())
                local root, empty = base .. "/project", base .. "/empty"
                shell("mkdir -p -m 755 " .. quote.line({root .. "/" .. state, empty}))
                shell("printf project-file > " .. quote.posix(root .. "/readme") .. " && printf bee-secret > " .. quote.posix(root .. "/" .. state .. "/bee.db"))
                local mounts = {{source = root, target = "/workspace", read_only = false}}
                local answers = {assert(private_paths.answer(root, {root .. "/" .. state}, "mask", private_paths.EXECUTOR))}
                local planned = {mounts[1], table.unpack(assert(private_check.masked(mounts, answers, empty)))}
                local _, output = run(CONTAINERS, quote.line({"sh", "-c",
                    "exec 2>&1; cat /workspace/readme; cat /workspace/" .. state .. "/bee.db; touch /workspace/" .. state .. "/planted; echo \" $?\""}),
                    {mounts = planned})
                test.contains(output, "project-file")
                test.is_nil(output:find("bee-secret", 1, true), "the state folder is not readable from the container")
                test.contains(output, " 1")
            end)
        end
    end)
end

return test.run_cases(define_tests)

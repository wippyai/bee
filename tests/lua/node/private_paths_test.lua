-- SPDX-License-Identifier: MIT
-- A state folder, whatever its name, is recognised from every spelling that
-- leads to it or around it.
local test = require("test")
local exec = require("exec")
local env = require("env")
local uuid = require("uuid")
local quote = require("quote")
local private_paths = require("private_paths")
local private_check = require("private_check")

local function shell(command: string): string
    local executor = assert(exec.get(private_paths.EXECUTOR))
    local proc = assert(executor:exec(quote.line({"sh", "-c", command})))
    local stdout = assert(proc:stdout_stream())
    assert(proc:start())
    local output = stdout:read(8192)
    stdout:close()
    local code = proc:wait()
    executor:release()
    assert(code == 0, "fixture command failed: " .. command)
    return tostring(output or "")
end

-- A project folder holding a state folder, with links that lead into it.
local function project(state: string): string
    local base = shell("pwd -P"):gsub("\n$", "") .. "/private-paths/" .. assert(uuid.v7())
    local root = base .. "/project"
    shell("mkdir -p " .. quote.line({root .. "/" .. state .. "/sessions", root .. "/src", root .. "/" .. state .. "-notes", base .. "/elsewhere"}))
    shell("printf secret > " .. quote.posix(root .. "/" .. state .. "/bee.db"))
    shell("ln -s " .. quote.line({state, root .. "/link"}))
    shell("ln -s " .. quote.line({"../" .. state .. "/bee.db", root .. "/src/database"}))
    shell("ln -s " .. quote.line({root .. "/" .. state .. "/absent", root .. "/dangling"}))
    shell("ln -s " .. quote.line({root, base .. "/elsewhere/project"}))
    return root
end

local function define_tests()
    test.describe("Bee's private folders", function()
        for _, state in ipairs({".bee", ".wippy"}) do
            test.it("recognises the state folder " .. state .. ", what lies in it and what holds it", function()
                local root = project(state)
                local folder = root .. "/" .. state
                local function relation(path: string): private_paths.Relation
                    return assert(private_paths.relation(path, {folder}, private_paths.EXECUTOR))
                end
                for _, path in ipairs({folder, folder .. "/bee.db", folder .. "/sessions", folder .. "/not-yet", root .. "/link",
                    root .. "/link/sessions", root .. "/src/database", root .. "/dangling", root .. "/src/../" .. state}) do
                    test.eq(relation(path).inside, folder, path)
                end
                for _, path in ipairs({root .. "/src", root .. "/" .. state .. "-notes"}) do
                    local found = relation(path)
                    test.is_nil(found.inside, path)
                    test.eq(#found.contains, 0, path)
                end
                local held = relation(root)
                test.is_nil(held.inside)
                test.eq(table.concat(held.contains, ","), state)
                local linked = relation((root:gsub("/project$", "/elsewhere/project")))
                test.eq(table.concat(linked.contains, ","), state)
                local above = relation((root:gsub("/project$", "")))
                test.eq(table.concat(above.contains, ","), "project/" .. state)
            end)
            test.it("plans a container mount that hides the state folder " .. state, function()
                local root = project(state)
                local folder = root .. "/" .. state
                local mounts = {{source = root, target = "/workspace", read_only = false}}
                local relations = {assert(private_paths.relation(root, {folder, folder .. "/sessions"}, private_paths.EXECUTOR))}
                local planned = assert(private_check.masked(mounts, relations, "/empty"))
                test.eq(#planned, 2)
                test.eq(planned[2].source, "/empty")
                test.eq(planned[2].target, "/workspace/" .. state)
                test.is_true(planned[2].read_only)
                local refused, reason = private_check.masked({{source = folder, target = "/workspace", read_only = true}},
                    {assert(private_paths.relation(folder, {folder}, private_paths.EXECUTOR))}, "/empty")
                test.is_nil(refused)
                test.contains(tostring(reason), "private state")
            end)
        end
        test.it("takes the node's private folders from where its state is configured", function()
            local private = assert(private_paths.node())
            local cwd = shell("pwd -P"):gsub("\n$", "")
            local database = assert(env.get("bee:db_path"))
            local state = private_paths.absolute(database, cwd):gsub("/[^/]*$", "")
            local found = false
            for _, folder in ipairs(private) do found = found or folder == state end
            test.is_true(found, "the database's folder is private")
            local answered = assert(private_check.relations({database, "."}))
            test.not_nil(answered[1].inside)
            test.is_true(#answered[2].contains > 0, "the folder the node runs in holds private state")
        end)
    end)
end

return test.run_cases(define_tests)

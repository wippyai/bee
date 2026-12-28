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
            test.it("plans a mask only at Bee's own first folder below a mount, " .. state, function()
                local root = project(state)
                local folder = root .. "/" .. state
                local function plan(path: string, private: {string}): private_paths.Answer
                    return assert(private_paths.answer(path, private, "mask", private_paths.EXECUTOR))
                end
                local held = plan(root, {folder, folder .. "/sessions"})
                test.is_true(held.allowed)
                test.eq(table.concat(assert(held.masks), ","), state)
                -- A private folder deeper inside Bee's own folder is hidden with it.
                local deeper = plan(root, {folder .. "/sessions"})
                test.eq(table.concat(assert(deeper.masks), ","), state)
                -- A private folder under a folder of the person's moves with it.
                local nested = plan((root:gsub("/project$", "")), {folder})
                test.is_false(nested.allowed)
                test.contains(tostring(nested.reason), "cannot be hidden")
                test.is_false(plan(folder, {folder}).allowed)
                test.is_false(plan(root .. "/src", {root .. "/src/absent/config"}).allowed)
                local absent = plan(root, {root .. "/absent-state"})
                test.is_false(absent.allowed, "a private folder that does not exist has nothing to mask")
                test.eq(shell("ls -a " .. quote.posix(root)):find("absent-state", 1, true), nil, "planning creates nothing")
            end)
            test.it("puts the empty folder over each mask, read-only, " .. state, function()
                local mounts = {{source = "/project", target = "/workspace/", read_only = false}, {source = "/other", target = "/other", read_only = true}}
                local masks = assert(private_check.masked(mounts, {{allowed = true, masks = {state}}, {allowed = true}}, "/empty"))
                test.eq(#masks, 1)
                test.eq(masks[1].source, "/empty")
                test.eq(masks[1].target, "/workspace/" .. state)
                test.is_true(masks[1].read_only)
                local refused, reason = private_check.masked({mounts[1]}, {{allowed = false, reason = private_paths.INSIDE}}, "/empty")
                test.is_nil(refused)
                test.contains(tostring(reason), "private state")
            end)
        end
        test.it("names both machine configuration folders and the macOS one, whatever is set", function()
            local function listed(home: string?, config: string?): string
                return table.concat(assert(private_paths.machine_config(home, config)), ",")
            end
            test.eq(listed("/h", nil), "/h/.config/bee,/h/Library/Application Support/bee")
            test.eq(listed("/h", ""), "/h/.config/bee,/h/Library/Application Support/bee")
            test.eq(listed("/h", "/x"), "/x/bee,/h/.config/bee,/h/Library/Application Support/bee")
            for _, case in ipairs({{nil, "/x", "HOME"}, {"", nil, "HOME"}, {"relative", nil, "HOME"}, {"/h", "relative", "XDG_CONFIG_HOME"}}) do
                local folders, reason = private_paths.machine_config(case[1], case[2])
                test.is_nil(folders)
                test.contains(tostring(reason), assert(case[3]))
            end
        end)
        test.it("takes the node's private folders from the state directory the host names and from its configuration", function()
            local private = assert(private_paths.node())
            local cwd = shell("pwd -P"):gsub("\n$", "")
            local function listed(folder: string): boolean
                for _, item in ipairs(private) do if item == folder then return true end end
                return false
            end
            test.is_true(listed(assert(env.get("bee.env:state_dir"))), "the announced state directory")
            local database = assert(env.get("bee:db_path"))
            test.is_true(listed(private_paths.absolute(database, cwd)), "the database file")
            test.is_true(listed(private_paths.absolute(database, cwd) .. "-wal"), "the database's write-ahead log")
            test.is_true(listed(assert(env.get("bee.env:machine_home")) .. "/.config/bee"))
            test.is_nil(private_check.ready())
            test.eq(private_check.inside(database), private_paths.INSIDE)
            test.is_nil(private_check.inside("."))
            test.eq(private_check.reaches("."), private_paths.REACHES)
        end)
        test.it("answers allowed or refused and never names a private folder", function()
            local cwd = shell("pwd -P"):gsub("\n$", "")
            for _, mode in ipairs({"inside", "tree", "mask"}) do
                local answers = assert(private_check.answers({assert(env.get("bee:db_path")), cwd}, mode))
                for _, answer in ipairs(answers) do
                    for key, value in pairs(answer) do
                        test.is_true(key == "allowed" or key == "reason" or key == "masks", key)
                        if key == "masks" then
                            for _, mask in ipairs(value :: {string}) do test.is_nil(mask:find("/", 1, true), mask) end
                        else
                            test.is_nil(tostring(value):find(cwd, 1, true), tostring(value))
                        end
                    end
                end
            end
        end)
    end)
end

return test.run_cases(define_tests)

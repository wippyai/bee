-- SPDX-License-Identifier: MIT
-- A file grant never reaches Bee's own state, by a link into it or through a
-- folder that holds it.
local test = require("test")
local bounds = require("bounds")
local json = require("json")
local env = require("env")
local fs = require("fs")
local exec = require("exec")
local quote = require("quote")
local registry = require("registry")
local harness = require("harness")
local guide = require("guide")
local files = require("capabilities")
local materialize = require("materialize")
local test_fixtures = require("test_fixtures")
type Object = {[string]: unknown}

local OVERLAY = "privategrant"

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

local function state_folder(): string
    local database = assert(env.get("bee:db_path"))
    return shell("cd -P -- " .. quote.posix(database:match("^(.*)/[^/]*$") or ".") .. " && pwd -P")
end

local function entries(): {Object}
    local bytes = assert(json.encode(guide.example())):gsub("app%.hello", "app." .. OVERLAY)
    local pack = assert(json.decode(bytes)) :: {Object}
    local application = assert(bounds.object((assert(bounds.object(pack[1].meta))).application))
    application.capabilities = {{capability = "workspace.files.read",
        parameters = {subpath = "cmd"}, reason = "Read the commands"}}
    return pack
end

local function refusal(folder: Object, subpath: string, writable: boolean): string?
    local volume = assert(files.volume("app.notes:app", folder, subpath, writable))
    return materialize.private_refusal({volume}, {})
end

local function define_tests()
    test.describe("file grants and Bee's private state", function()
        test.after_all(test_fixtures.registry_cleanup(true))
        test.it("refuses a volume in the state folder, through a link and around it", function()
            local state = state_folder()
            local project = assert(state:match("^(.*)/[^/]+$"))
            -- The folder the node runs in holds the state folder.
            local holder = {data = {directory = project}}
            test.contains(tostring(materialize.private_refusal({holder}, {})), "private state")
            shell("mkdir -p " .. quote.posix(project .. "/private-grant/notes")
                .. " && ln -sfn " .. quote.line({state, project .. "/private-grant/link"}))
            local folder = {root_ref = "bee.env:workspace_root", directory = ".", base = "project", subpath = "private-grant"}
            test.is_nil(refusal(folder, "notes", true))
            for _, subpath in ipairs({"link", "link/app-db", "link/absent"}) do
                for _, writable in ipairs({false, true}) do
                    test.contains(tostring(refusal(folder, subpath, writable)), "private state", subpath)
                end
            end
            local executor = assert(files.executor("owner", folder, "link", "make"))
            test.contains(tostring(materialize.private_refusal({}, {executor})), "private state")
            test.is_nil(materialize.private_refusal({}, {{data = {default_work_dir = project}}}))
        end)
        test.it("installs no application whose granted folder leads into the state folder", function()
            local state = state_folder()
            local workspace, path = harness.isolated(OVERLAY, "/tmp")
            -- A relative link stays inside the machine root, so only the
            -- private folder rule stands between the volume and the state.
            local climb = path:gsub("/[^/]+", "../"):gsub("%.%./$", "..")
            shell("mkdir -p " .. quote.posix(path) .. " && ln -s " .. quote.line({climb .. state, path .. "/cmd"}))
            local author = harness.author(workspace, OVERLAY)
            local before = harness.running()
            local requested = harness.value(harness.deliver(author, OVERLAY, workspace, entries(), "1"))
            local settled, problem = pcall(harness.settle, author, OVERLAY, workspace, requested, "1")
            harness.close_presented(before)
            test.is_false(settled)
            print("refusal: " .. tostring(problem))
            test.contains(tostring(problem), "private state", tostring(problem))
            test.is_nil((registry.get("app." .. OVERLAY .. ":cmd")), "no volume reaches the state folder")
            local volume = fs.get("app." .. OVERLAY .. ":cmd")
            test.is_nil(volume, "the database cannot be read through a granted folder")
            shell("rm " .. quote.posix(path .. "/cmd") .. " && rmdir " .. quote.posix(path))
        end)
    end)
end

return test.run_cases(define_tests)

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
local admission = require("admission")
local store = require("store")
local security = require("security")
local process = require("process")
local system = require("system")
local client = require("client")
local desktops = require("desktops")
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

local function entries(capability: string?, parameters: Object?): {Object}
    local bytes = assert(json.encode(guide.example())):gsub("app%.hello", "app." .. OVERLAY)
    local pack = assert(json.decode(bytes)) :: {Object}
    local application = assert(bounds.object((assert(bounds.object(pack[1].meta))).application))
    application.capabilities = {{capability = capability or "workspace.files.read",
        parameters = parameters or {subpath = "cmd"}, reason = "Read the commands"}}
    return pack
end

local function refusal(folder: Object, subpath: string, writable: boolean): string?
    local volume = assert(files.volume("app.notes:app", folder, subpath, writable))
    return materialize.private_refusal({volume}, {})
end

-- remove drops a case's workspace folder, and the folder beside the suites
-- once it holds no other.
local function remove(path: string, beside: string)
    shell("rm -rf " .. quote.posix(path) .. " && { rmdir " .. quote.posix(beside) .. " 2>/dev/null || true; }")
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
        test.it("adds no workspace whose path leads into private state before it is normalised", function()
            local state = state_folder()
            local beside = assert(shell("pwd -P"):match("^(.-)/%.wippy/")) .. "/fixture-folders"
            local folder = beside .. "/physical-" .. tostring(process.pid()):gsub("[^%w]", "")
            shell("mkdir -p " .. quote.posix(folder) .. " && ln -sfn " .. quote.line({state .. "/placement", folder .. "/inner"}))
            -- On this machine the path names the state folder; read lexically
            -- it names the folder that holds the link.
            local added, refused = client.call(assert(system.node.id()), "workspace_add", {path = folder .. "/inner/..", label = "physical"})
            remove(folder, beside)
            test.is_nil(added)
            test.contains(tostring(refused), "private state")
        end)
        test.it("admits no package that names a path reaching private state, before anyone is asked", function()
            local state = state_folder()
            local above = assert(state:match("^(.*)/[^/]+$"))
            local resident: {unknown} = {}
            for _, entry in ipairs(assert(assert(registry.snapshot()):state()).entries) do resident[#resident + 1] = entry end
            local function admit(kind: string, data: Object): (unknown, admission.Refusal?)
                local package: any = {component = "acme/paths", version = "1.0.0", digest = string.rep("a", 64), dependencies = {},
                    entries = {{id = "acme.paths:named", kind = kind, meta = {}, data = data}}}
                return admission.libraries(resident, {package}, {["acme/paths"] = "install"}, "acme/paths")
            end
            for _, case in ipairs({
                {"fs.directory", {directory = state}}, {"fs.directory", {directory = above}},
                {"fs.directory", {directory = ".wippy", base = "project"}}, {"fs.directory", {directory = "../.."}},
                {"fs.directory", {directory = "${env:bee:db_path}"}}, {"fs.directory", {directory_env = "bee:db_path"}},
                {"env.storage.file", {file_path = state .. "/bee.env"}}, {"db.sql.sqlite", {file = state .. "/bee.db"}},
            }) do
                local broad, refused = admit(tostring(case[1]), case[2] :: Object)
                local shown = tostring(case[1]) .. " " .. assert(json.encode(case[2]))
                test.is_nil(broad, shown)
                test.contains(assert(refused).message, "private state", shown)
            end
            test.not_nil((admit("fs.directory", {directory = "./public"})), "a folder of the package's own")
        end)
        test.it("starts no installed application whose granted folder reaches private state after the approval", function()
            local state = state_folder()
            local beside = assert(shell("pwd -P"):match("^(.-)/%.wippy/")) .. "/fixture-folders"
            local workspace, path = harness.isolated(OVERLAY, beside)
            shell("mkdir -p " .. quote.posix(path .. "/cmd"))
            local author = harness.author(workspace, OVERLAY)
            local before = harness.running()
            local requested = harness.value(harness.deliver(author, OVERLAY, workspace, entries(), "1"))
            test.eq(harness.settle(author, OVERLAY, workspace, requested, "1").phase, "installed")
            harness.close_presented(before)
            local owner = assert(admission.overlay_owner(workspace, OVERLAY))
            test.not_nil((registry.get("app." .. OVERLAY .. ":cmd")))
            local climb = path:gsub("/[^/]+", "../"):gsub("%.%./$", "..")
            shell("rmdir " .. quote.posix(path .. "/cmd") .. " && ln -s " .. quote.line({climb .. state, path .. "/cmd"}))
            local refused = harness.restart({owner})
            test.eq(#refused, 1, "the application is left out at node start")
            test.contains(tostring(refused[1]), "private state")
            test.is_nil((registry.get("app." .. OVERLAY .. ":cmd")), "its volume is not materialized")
            test.is_nil((registry.get("app." .. OVERLAY .. ":app")), "the application is not started")
            harness.value(harness.library(workspace, {operation = "remove", slot = OVERLAY}))
            remove(path, beside)
        end)
        test.it("starts no window of an installed application whose granted folder has come to reach private state", function()
            local state = state_folder()
            local beside = assert(shell("pwd -P"):match("^(.-)/%.wippy/")) .. "/fixture-folders"
            local workspace, path = harness.isolated(OVERLAY, beside)
            shell("mkdir -p " .. quote.posix(path .. "/cmd"))
            local author = harness.author(workspace, OVERLAY)
            local before = harness.running()
            local requested = harness.value(harness.deliver(author, OVERLAY, workspace, entries(), "1"))
            test.eq(harness.settle(author, OVERLAY, workspace, requested, "1").phase, "installed")
            harness.close_presented(before)
            local node = assert(system.node.id())
            local listed = assert(client.call(node, "list", {}))
            local desktop: string? = nil
            for _, raw in ipairs(assert(bounds.array(listed.desktops, 256))) do
                local found = assert(bounds.object(raw))
                if found.workspace == workspace then desktop = tostring(found.id) end
            end
            local created = desktop == nil
            if not desktop then
                desktop = tostring(assert(client.call(node, "desktop_create", {workspace = workspace, title = "private"})).desktop)
            end
            local function open(): ({[string]: unknown}?, string?)
                return client.call(node, "open", {app = "app." .. OVERLAY .. ":app", desktop = desktop})
            end
            local opened = assert(open())
            assert(client.call(node, "close", {id = opened.id, force = true}))
            local climb = path:gsub("/[^/]+", "../"):gsub("%.%./$", "..")
            shell("rmdir " .. quote.posix(path .. "/cmd") .. " && ln -s " .. quote.line({climb .. state, path .. "/cmd"}))
            local again, refused = open()
            harness.close_presented(before)
            harness.value(harness.library(workspace, {operation = "remove", slot = OVERLAY}))
            if created then
                -- The node's desktops are as the case found them.
                assert(client.call(node, "watch", {}))
                assert(desktops.close(assert(desktop)))
                assert(client.call(node, "leave", {}))
            end
            remove(path, beside)
            test.is_nil(again, "the application is not started")
            test.contains(tostring(refused), "private state")
        end)
        test.it("reverts an application with a granted command folder through the headless command's own security", function()
            local beside = assert(shell("pwd -P"):match("^(.-)/%.wippy/")) .. "/fixture-folders"
            local workspace, path = harness.isolated(OVERLAY, beside)
            shell("mkdir -p " .. quote.posix(path .. "/cmd"))
            local author = harness.author(workspace, OVERLAY)
            local before = harness.running()
            local requested = harness.value(harness.deliver(author, OVERLAY, workspace,
                entries("process.exec", {command = "make", directory = "cmd"}), "1"))
            test.eq(harness.settle(author, OVERLAY, workspace, requested, "1").phase, "installed")
            harness.close_presented(before)
            -- The installed version is also the one to go back to, so the
            -- command admits it again against its command folder.
            local slot: admission.Slot = {workspace = workspace, name = OVERLAY}
            local installed = assert((store.get_install(slot)))
            local first = assert(installed.applied_digest)
            assert((store.cas_install(slot, installed.generation, {
                previous_digest = first, set_previous = true,
                previous_review = assert(installed.applied_review), set_previous_review = true,
                bump_generation = false,
            })))
            local command = assert(bounds.object(assert(bounds.object(assert(registry.get("bee.gov.service:recovery_cli")).meta)).command))
            local declared = assert(bounds.object(command.security))
            local policies: {security.Policy} = {}
            for _, id in ipairs(assert(bounds.array(declared.policies, 16))) do
                policies[#policies + 1] = assert(security.policy(tostring(id)))
            end
            local actor = assert(security.new_actor(tostring(assert(bounds.object(declared.actor)).id)))
            local events = assert(process.events())
            local pid = assert(process.with_context({}):with_actor(actor):with_scope(security.new_scope(policies))
                :spawn_monitored("bee.gov.service:recovery_cli", "bee:workers", {"revert", workspace .. "/" .. OVERLAY}))
            while true do
                local event = assert((events:receive()))
                if event.kind == process.event.EXIT and tostring(event.from) == tostring(pid) then break end
            end
            local row = assert((store.get_install(slot)))
            test.eq(row.applied_digest, first, "the command went back: " .. tostring(row.problem and row.problem.message))
            harness.value(harness.library(workspace, {operation = "remove", slot = OVERLAY}))
            remove(path, beside)
        end)
        test.it("asks no approval for an application whose granted folder leads into the state folder", function()
            local state = state_folder()
            -- A workspace folder outside every state folder, beside the suites.
            local beside = assert(shell("pwd -P"):match("^(.-)/%.wippy/")) .. "/fixture-folders"
            local workspace, path = harness.isolated(OVERLAY, beside)
            -- A relative link stays inside the machine root, so only the
            -- private folder rule stands between the volume and the state.
            local climb = path:gsub("/[^/]+", "../"):gsub("%.%./$", "..")
            shell("mkdir -p " .. quote.posix(path) .. " && ln -s " .. quote.line({climb .. state, path .. "/cmd"}))
            local author = harness.author(workspace, OVERLAY)
            local before = harness.running()
            local delivered = harness.deliver(author, OVERLAY, workspace, entries(), "1")
            harness.close_presented(before)
            local value = harness.value(delivered)
            test.is_false(value.ready, "admission refuses before the person is asked")
            test.is_nil(value.approval_id)
            local diagnostic = assert(bounds.object((assert(bounds.array(value.diagnostics, 4)))[1]))
            test.contains(tostring(diagnostic.message), "private state")
            test.is_nil((registry.get("app." .. OVERLAY .. ":cmd")), "no volume reaches the state folder")
            local volume = fs.get("app." .. OVERLAY .. ":cmd")
            test.is_nil(volume, "the database cannot be read through a granted folder")
            remove(path, beside)
        end)
    end)
end

return test.run_cases(define_tests)

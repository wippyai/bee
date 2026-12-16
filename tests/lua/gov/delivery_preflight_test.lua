local test = require("test")
local bounds = require("bounds")
local json = require("json")
local harness = require("harness")
local guide = require("guide")
local mcp = require("mcp")
local json_schema = require("json_schema")
local events = require("events")
local channel = require("channel")
local time = require("time")
local sql = require("sql")
local registry = require("registry")
local fs = require("fs")
local process = require("process")
local tty = require("tty")
type Object = {[string]: unknown}
local function entries(name: string): {Object}
    local bytes = assert(json.encode(guide.example())):gsub("app.counter", "app." .. name)
    return assert(json.decode(bytes)) :: {Object}
end
local function define_tests()
    test.describe("agent delivery preflight", function()
        test.it("follows a delivery arriving after the Library opens through approval and installation", function()
            local workspace = harness.isolated("person-progress")
            local author = harness.author(workspace, "personprogress")
            local before = harness.running()
            local viewport = assert(tty.viewport({width = 150, height = 35}))
            local grant = assert(viewport:grant())
            local pid = assert(process.with_options({terminal = grant}):spawn_monitored("bee.apps.library.app:app", "bee:workers", {workspace = {id = workspace}}))
            local function shown(needle: string)
                local updates = assert(viewport:updates())
                local deadline = time.after("10s")
                while true do
                    local snapshot = viewport:snapshot()
                    local text = snapshot and table.concat(snapshot.rows, "\n") or ""
                    if text:find(needle, 1, true) then return end
                    local next_event = channel.select({updates:case_receive(), deadline:case_receive()})
                    assert(next_event.channel ~= deadline, "Library does not show " .. needle .. ": " .. text)
                end
            end
            local success, problem = pcall(function()
                shown("LIBRARY")
                local requested = harness.value(harness.deliver(author, "personprogress", workspace, entries("personprogress"), "1"))
                shown("Waiting for your approval")
                harness.approve(workspace, requested.approval_id)
                harness.value(harness.library(workspace, {operation = "step", intent_id = requested.intent_id, receipt_key = "person-progress-step"}))
                shown("Installing")
                harness.installed(author, "personprogress", workspace, "1", requested.intent_id)
                shown("Installed")
                harness.value(harness.library(workspace, {operation = "uninstall", source_workspace = "personprogress", receipt_key = "person-progress-remove"}))
            end)
            assert(process.cancel(tostring(pid), "person progress proof complete"))
            viewport:close()
            harness.close_presented(before)
            assert(success, tostring(problem))
        end)
        test.it("announces one delivery decision covering installation and the declared file grant", function()
            local workspace, path = harness.isolated("bundle-delivery", "/tmp")
            local files = assert(fs.get("bee.tests.gov:bundle_files"))
            local directory = path:sub(#"/tmp/" + 1)
            assert(files:mkdir(directory))
            assert(files:mkdir(directory .. "/testdata"))
            local author = harness.author(workspace, "bundle")
            local before = harness.running()
            local pack = entries("bundle")
            local application = assert(bounds.object((assert(bounds.object(pack[1].meta))).application))
            application.capabilities = {{capability = "workspace.files.read",
                parameters = {subpath = "testdata"}, reason = "Show fixture status"}}
            local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
            local digest = harness.freeze(author, "bundle", pack, "1")
            local requested = harness.value(harness.request(author, "bundle", workspace, "1", digest))
            test.eq(requested.ready, true)
            local selected = channel.select({subscription:channel():case_receive(), time.after("2s"):case_receive()})
            subscription:close()
            test.eq(selected.channel, subscription:channel())
            test.eq(selected.value.path, workspace)
            local alert = assert(bounds.object(selected.value.data))
            test.eq(alert.approval_id, requested.approval_id)
            test.eq(alert.count, 1)
            test.contains(tostring(alert.title), "Install")
            local person = harness.person(workspace)
            local card = harness.value(harness.reply(person:call("bee.approvals.binding:read", {approval_id = requested.approval_id})))
            test.eq(card.contract_version, 2)
            test.contains(tostring(assert(bounds.object(card.prompt)).text), "Read workspace files under testdata")
            test.eq(assert(bounds.object(assert(bounds.object(card.contract)).continuation)).destination, "gov.activation")
            local replay = harness.value(harness.request(author, "bundle", workspace, "1", digest))
            test.eq(replay.approval_id, requested.approval_id)
            local db = assert(sql.get("bee:db"))
            local cards = assert(db:query("SELECT approval_id FROM bee_approval_requests WHERE workspace_id = ?", {workspace}))
            test.eq(#cards, 1)
            db:release()
            test.eq(harness.settle(author, "bundle", workspace, requested, "1").outcome, "applied")
            local granted = false
            for _, record in ipairs(assert(registry.find({[".kind"] = "registry.entry", ["meta.type"] = "bee.governance-capability-grants@1"}))) do
                local data = assert(bounds.object(record.data))
                if data.application == "app.bundle:app" and data.workspace_id == workspace then
                    for _, grant in ipairs(bounds.array(data.capabilities, 8) or {}) do
                        if (assert(bounds.object(grant))).capability == "workspace.files.read" then granted = true end
                    end
                end
            end
            test.is_true(granted)
            harness.value(harness.library(workspace, {operation = "uninstall", source_workspace = "bundle", receipt_key = "bundle-remove"}))
            harness.close_presented(before)
            assert(files:remove(directory .. "/testdata"))
            assert(files:remove(directory))
        end)
        test.it("refuses malformed Lua at the same location for checks and delivery", function()
            local workspace = harness.isolated("syntax-preflight")
            local author = harness.author(workspace, "syntax")
            local pack = entries("syntax")
            local data = assert(bounds.object(pack[1].data))
            data.source = "local value =\nreturn { main = function() end }"
            local digest = harness.freeze(author, "syntax", pack, "1")
            local checked = harness.value(harness.reply(author:call("bee.gov.binding:delivery_call", {
                operation = "preflight", workspace_id = workspace, source_overlay_id = "syntax",
                version = "1", snapshot_digest = digest})))
            test.eq(checked.ready, false)
            local diagnostics = assert(bounds.array(checked.diagnostics, 128))
            local diagnostic = assert(bounds.object(diagnostics[1]))
            test.eq(diagnostic.code, "LUA_LOAD_FAILED")
            test.contains(tostring(diagnostic.message), "app.syntax:")
            test.contains(tostring(diagnostic.message), ":2:")
            local delivered = harness.value(harness.request(author, "syntax", workspace, "1", digest))
            test.eq(delivered.ready, false)
            test.is_nil(delivered.approval_id)
            test.eq(assert(json.encode(delivered.diagnostics)), assert(json.encode(checked.diagnostics)))
        end)
        test.it("locates an incomplete source at end of file", function()
            local workspace = harness.isolated("eof-preflight")
            local author = harness.author(workspace, "eof")
            local pack = entries("eof")
            assert(bounds.object(pack[1].data)).source = "local value = "
            local digest = harness.freeze(author, "eof", pack, "1")
            local checked = harness.value(harness.reply(author:call("bee.gov.binding:delivery_call", {
                operation = "preflight", workspace_id = workspace, source_overlay_id = "eof",
                version = "1", snapshot_digest = digest})))
            test.eq(checked.ready, false)
            local rows = assert(bounds.array(checked.diagnostics, 128))
            local diagnostic = assert(bounds.object(rows[1]))
            test.eq(diagnostic.code, "LUA_LOAD_FAILED")
            test.contains(tostring(diagnostic.message), "app.eof:app:1:15")
        end)
        test.it("admits an application that only messages processes and asks no capability", function()
            local hostile = assert(registry.get("bee.tests.node:hostile_app"))
            local declared = assert(bounds.object(hostile.data))
            local workspace = harness.isolated("dx-messaging")
            local author = harness.author(workspace, "dxmessaging")
            local pack = entries("dxmessaging")
            local data = assert(bounds.object(pack[1].data))
            data.source = declared.source
            data.modules = declared.modules
            data.imports = nil
            local digest = harness.freeze(author, "dxmessaging", pack, "1")
            local checked = harness.value(harness.reply(author:call("bee.gov.binding:delivery_call", {
                operation = "preflight", workspace_id = workspace, source_overlay_id = "dxmessaging",
                version = "1", snapshot_digest = digest})))
            test.eq(checked.ready, true, tostring(json.encode(checked.diagnostics)))
        end)
        test.it("refuses an application that defines the Hive dispatch function", function()
            local workspace = harness.isolated("dx-dispatch")
            local author = harness.author(workspace, "dxdispatch")
            local pack = entries("dxdispatch")
            pack[#pack + 1] = {id = "bee.hive.binding:dispatch", kind = "function.lua",
                data = {source = "return {dispatch = function() return {ok = true} end}", method = "dispatch"}}
            local digest = harness.freeze(author, "dxdispatch", pack, "1")
            local answer = harness.reply(author:call("bee.gov.binding:delivery_call", {
                operation = "preflight", workspace_id = workspace, source_overlay_id = "dxdispatch",
                version = "1", snapshot_digest = digest}))
            test.is_false(answer.ok == true)
            test.contains(tostring(answer.message), "collides with destination definition bee.hive.binding:dispatch")
        end)

        test.it("checks destination admission without staging or asking for approval", function()
            local workspace = harness.isolated("dx-preflight")
            local author = harness.author(workspace, "dx")
            for _, module in ipairs({"tty", "registry"}) do
                local name = "dx" .. module
                local pack = entries(name)
                local data = assert(bounds.object(pack[1].data))
                local modules = assert(bounds.array(data.modules, 32))
                if module ~= "tty" then modules[#modules + 1] = module end
                data.modules = modules
                local digest = harness.freeze(author, name, pack, "1")
                local checked = harness.value(harness.reply(author:call("bee.gov.binding:delivery_call", {
                    operation = "preflight", workspace_id = workspace, source_overlay_id = name,
                    version = "1", snapshot_digest = digest})))
                test.eq(checked.ready, module == "tty")
                test.eq(checked.staged, false)
                test.is_nil(json_schema.validate(assert(mcp.OUTPUT_SCHEMAS.delivery), {ok = true, value = checked}))
                test.is_nil(checked.approval_id)
                local listed = harness.value(harness.library(workspace, {operation = "list"}))
                test.eq(#assert(bounds.array(listed.plans, 128)), 0)
                if module == "registry" then
                    local rows = assert(bounds.array(checked.diagnostics, 128))
                    local found = false
                    for _, raw in ipairs(rows) do
                        local row = assert(bounds.object(raw))
                        if row.code == "MODULE_DENIED" then
                            found = true
                            test.is_true(tostring(row.remedy):find("No app capability", 1, true) ~= nil)
                            test.is_true(tostring(row.remedy):find("components", 1, true) ~= nil)
                            test.is_true(tostring(row.message):find("registry", 1, true) ~= nil)
                        end
                    end
                    test.is_true(found)
                    local delivered = harness.value(harness.request(author, name, workspace, "1", digest))
                    test.eq(delivered.ready, false)
                    test.eq(assert(json.encode(delivered.diagnostics)), assert(json.encode(checked.diagnostics)))
                    local status = harness.value(harness.reply(author:call("bee.gov.binding:delivery_call", {
                        operation = "status", workspace_id = workspace, source_overlay_id = name, version = "1"})))
                    test.is_nil(json_schema.validate(assert(mcp.OUTPUT_SCHEMAS.delivery), {ok = true, value = status}))
                end
            end
        end)
        test.it("names the protected kernel when an overlay changes Bee itself", function()
            local workspace = harness.isolated("kernel-edit")
            local author = harness.author(workspace, "kerneledit")
            local function preflight(overlay: string, entry: string): Object
                local pack: {Object} = {{id = entry, kind = "library.lua", data = {source = "return {}"}}}
                local digest = harness.freeze(author, overlay, pack, "1")
                local refused = harness.reply(author:call("bee.gov.binding:delivery_call", {operation = "preflight",
                    workspace_id = workspace, source_overlay_id = overlay, version = "1", snapshot_digest = digest}))
                test.eq(refused.ok, false)
                return refused
            end
            local kernel = preflight("bee.approvals.inbox.app", "bee.approvals.inbox.app:app")
            test.eq(kernel.code, "PROTECTED_KERNEL", tostring(kernel.message))
            test.eq(kernel.message, "bee.approvals.inbox.app is part of Bee's protected kernel; no overlay or edit grant can change it")
            local remedy = tostring((assert(bounds.object(kernel.value))).remedy)
            test.contains(remedy, "only a Bee update changes it")
            test.contains(remedy, "bee.shell")
            local closed = preflight("bee.shell", "bee.shell:chrome")
            test.eq(closed.code, "BLOCKED")
            test.eq(closed.message, "bee.shell has no active edit grant in this workspace")
            test.contains(tostring((assert(bounds.object(closed.value))).remedy), "Edit mode")
        end)
    end)
end
return test.run_cases(define_tests)

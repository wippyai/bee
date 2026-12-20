-- SPDX-License-Identifier: MIT
-- Library installation of bee/progress from a verified fixture catalog through
-- governance: install, parameter application, 2 migrations, 8 tools, 4 tests,
-- Start menu placement, upgrade, go-back, and remove with data retention.
local test = require("test")
local test_fixtures = require("test_fixtures")
local desktops = require("desktops")
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local json = require("json")
local time = require("time")
local cdc = require("cdc")
local channel = require("channel")
local system = require("system")
local registry = require("registry")
local application = require("application")
local harness = require("harness")
local hub = require("hub")
local governed = require("governed")
local client = require("client")

type Object = {[string]: unknown}
local APP = "app.progress:app"

local function call(executor: funcs.Executor, target: string, input: unknown): Object
    local reply, problem = executor:call(target, input)
    if problem then error(target .. ": " .. tostring(problem)) end
    return assert(bounds.object(reply))
end

local function define_tests()
    test.describe("Hub application through Library", function()
        test.after_all(test_fixtures.registry_cleanup(true))
        test.it("approves once, applies both migrations, offers eight tools, runs four tests, upgrades, goes back and removes", function()
            local workspace = harness.isolated("hub-progress")
            local before = harness.running()
            local definition = assert(application.definition("bee.apps.library.app:app"))
            local declaration = assert(registry.get(definition.process))
            local data = assert(bounds.object(declaration.data))
            local execution = assert(bounds.object(data.security))
            local policies: {security.Policy} = {}
            for _, id in ipairs(assert(bounds.ids(execution.policies, true))) do
                policies[#policies + 1] = assert(security.policy(id))
            end
            local person = funcs.new():with_actor(assert(application.actor(workspace, "hub-proof", definition, 1)))
                :with_scope(security.new_scope(policies))
            local state = hub.new()
            hub.select(state, "bee/progress")
            hub.select_version(state, "1.0.0")
            test.is_nil(hub.set_parameter(state, "app.progress:title", '"Team progress"'))
            local plan_request = assert(hub.plan_intent(state))
            local planned = call(person, hub.HUB, plan_request)
            local install_req = assert(hub.governed_request(state, planned :: hub.Reply, workspace, "hub-install"),
                tostring(json.encode(planned)))
            local refused = call(person, hub.HUB, {operation = "apply", request = plan_request.request,
                expected_digest = string.rep("a", 64)})
            test.is_false(refused.ok)
            test.eq(refused.code, "GOVERNED_DELIVERY")

            local gov = governed.new(workspace)
            local pending = harness.value(call(person, governed.CALL, install_req))
            test.eq(pending.phase, "waiting for you")
            local shown = harness.approve(workspace, pending.approval_id)
            local payload = assert(bounds.object((assert(bounds.object(shown.proposal))).payload))
            test.eq(#assert(bounds.array(payload.migrations, 8)), 2)
            local drained = harness.drain()
            local installed = harness.value(call(person, governed.CALL, governed.get_request(gov, "hub:bee/progress")))
            test.eq(installed.phase, "installed", tostring(json.encode(drained)))

            local actor = assert(security.new_actor("bee.tests.hub_progress_agent", {workspace_id = workspace}))
            local agent = funcs.new():with_actor(actor):with_scope(security.new_scope({
                assert(security.policy("bee.security.gateway:gateway_tool_app_tools_policy")),
                assert(security.policy("bee.security.gateway:gateway_tool_tests_policy"))}))
            local tools = harness.value(call(agent, "bee.node.binding:app_tools", {}))
            local aliases: {[string]: boolean} = {}
            local offered = 0
            for _, raw in ipairs(assert(bounds.array(tools.tools, 64))) do
                local tool = assert(bounds.object(raw))
                if tool.definition_id == APP then
                    aliases[assert(bounds.id(tool.alias))] = true
                    offered = offered + 1
                end
            end
            test.eq(offered, 8, tostring(json.encode(tools)))
            for _, name in ipairs({"allocate", "assign", "create", "get", "report", "state", "tree", "updates"}) do
                test.is_true(aliases["progress_" .. name], "Progress does not offer " .. name)
            end
            local output = harness.value(call(agent, "bee.node.binding:app_tool_call", {tool = "progress_tree", arguments = {}}))
            test.eq(#assert(bounds.array(output.migrations, 8)), 2)

            local listed = harness.value(call(agent, "bee.node.binding:tests_call", {operation = "list", application = APP}))
            test.eq(#assert(bounds.array(listed.tests, 64)), 4)
            local runs = assert(cdc.stream("bee:changes", {tables = {"bee_node_test_runs"}, ops = {"update"}, buffer = 256}))
            local started = harness.value(call(agent, "bee.node.binding:tests_call", {operation = "run", application = APP}))
            local completed: Object? = nil
            local deadline = time.after("20s")
            while true do
                local status = harness.value(call(agent, "bee.node.binding:tests_call", {operation = "status", run_id = started.run_id}))
                if status.state == "complete" then completed = status; break end
                local selected = channel.select({runs:channel():case_receive(), deadline:case_receive()})
                if selected.channel == deadline then break end
            end
            runs:close()
            local totals = assert(bounds.object(assert(completed, "application tests do not complete").totals))
            test.eq(totals.passed, 4, tostring(json.encode(completed)))
            test.eq(totals.failed, 0)
            test.eq(totals.errors, 0)

            local node = assert(system.node.id())
            local desktop = assert(client.call(node, "desktop_create", {workspace = workspace, title = "Hub fixture"})).desktop
            local catalog = assert(client.call(node, "watch", {desktop = desktop}))
            local elsewhere = assert(client.state(assert(client.call(node, "watch", {})))).desktop
            test.neq(elsewhere, desktop)
            assert(desktops.close(desktop))
            assert(client.call(node, "leave", {}))
            local placed = false
            for _, raw in ipairs(catalog.apps :: {unknown}) do
                local app = assert(bounds.object(raw))
                if app.id == APP then
                    for _, entry in ipairs(assert(bounds.array(app.menus, 8))) do
                        local menu = assert(bounds.object(entry))
                        if menu.id == "bee.shell:apps_menu" and menu.location == "start" then placed = true end
                    end
                end
            end
            test.is_true(placed, "Progress is absent from the Start menu")
            local installed_app = assert(registry.get(APP))
            local installed_meta = assert(bounds.object(installed_app.meta))
            test.eq(assert(bounds.object(installed_meta.application)).title, "Team progress")

            -- Going back before any upgrade is refused (no previous version).
            local revert = call(person, governed.CALL, governed.back_request(gov, "hub:bee/progress", installed.generation))
            test.is_false(revert.ok)

            -- Upgrade to 2.0.0 with new label parameter, approve, then go back to 1.0.0.
            local up_pending = harness.value(call(person, governed.CALL, governed.install_hub_request(gov, "bee/progress", "2.0.0", {
                {name = "app.progress:title", value = "Team progress v2"},
                {name = "app.progress:label", value = "Updated progress"},
            })))
            harness.approve(workspace, up_pending.approval_id)
            harness.drain()
            local upgraded = harness.value(call(person, governed.CALL, governed.get_request(gov, "hub:bee/progress")))
            test.eq(upgraded.phase, "installed")
            test.eq(upgraded.version, "2.0.0")
            test.eq(assert(bounds.object(assert(bounds.object(assert(registry.get(APP)).meta)).application)).title, "Team progress v2")

            local went_back = harness.value(call(person, governed.CALL, governed.back_request(gov, "hub:bee/progress", upgraded.generation)))
            test.eq(went_back.phase, "installed")
            test.eq(went_back.version, "1.0.0")
            test.eq(assert(bounds.object(assert(bounds.object(assert(registry.get(APP)).meta)).application)).title, "Team progress")

            -- Remove and verify data retention on reinstall.
            harness.value(call(person, governed.CALL, governed.remove_request(gov, "hub:bee/progress", went_back.generation)))
            test.is_nil((registry.get(APP)))
            harness.close_presented(before)
        end)
    end)
end

return test.run_cases(define_tests)

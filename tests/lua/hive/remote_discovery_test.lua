-- MIT
local test = require("test")
local registry = require("registry")
local process = require("process")
local system = require("system")
local protocol = require("protocol")
local bounds = require("bounds")
local grants = require("grants")
local funcs = require("funcs")
local point_count = require("point_count")
local workspaces = require("workspaces")

local WORKSPACE = "012345678901234567890123456789ab"
local APP = "remote.discovery:app"
local ADMISSION = "bee.tests.hive:remote_discovery_admission"
local GRANT = "bee.tests.hive:remote_discovery_grant"

local function declare(owner: string)
    local changes = assert(registry.snapshot()):changes()
    changes:create({id = GRANT, kind = "registry.entry", meta = {type = grants.SCHEMA},
        data = {schema_revision = grants.SCHEMA, overlay_owner = owner, workspace_id = WORKSPACE, application = APP}})
    assert(changes:apply())
end

local function withdraw()
    if not registry.get(GRANT) then return end
    local changes = assert(registry.snapshot()):changes()
    changes:delete(GRANT)
    assert(changes:apply())
end

local SESSIONS = "bee.harness.app:app"
local SCOPES = {
    none = {},
    list = {"catalog", "get", "history", "list"},
    message = {"await", "catalog", "get", "history", "join", "list", "send"},
    open = {"await", "cancel", "catalog", "close", "get", "history", "join", "list", "open", "remove", "run", "send"},
}

local function allow(node: string, workspace: string, scope: string)
    local raw, err = funcs.call("bee.threads.sessions.binding:allowance", {operation = "grant", peer = node,
        workspace_id = workspace, scope = scope, duration_ms = 3600000})
    assert(not err, tostring(err))
    assert(assert(bounds.object(raw)).ok == true)
end

local function withdraw_allowance(node: string, workspace: string)
    assert(funcs.call("bee.threads.sessions.binding:allowance", {operation = "revoke", peer = node, workspace_id = workspace}))
end

local function session_operations(reply: protocol.Reply): {string}
    local found: {string} = {}
    for _, raw in ipairs(assert(bounds.array(assert(bounds.object(reply.value)).tools, 64))) do
        local tool = assert(bounds.object(raw))
        if tool.definition_id == SESSIONS and tool.service == "sessions" then found[#found + 1] = tostring(tool.operation) end
    end
    table.sort(found)
    return found
end

local function define_tests()
    test.describe("Hive remote discovery authorization", function()
        for _, scope in ipairs({"none", "list", "message", "open"}) do
            test.it("lists the sessions operations the " .. scope .. " allowance permits and authorizes the caller once", function()
                local node = assert(system.node.id())
                local workspace = assert(workspaces.ensure(system.process.cwd(), "discovery")).id
                if scope ~= "none" then allow(node, workspace, scope) end
                local authorizations = point_count.open("bee.test.hive.authorizer_called")
                local reply = assert(protocol.call(node, "application.discover", {}, "20s", true))
                local calls = authorizations:count()
                authorizations:close()
                if scope ~= "none" then withdraw_allowance(node, workspace) end
                test.is_true(reply.ok, tostring(reply.error))
                test.eq(table.concat(session_operations(reply), ","), table.concat(SCOPES[scope], ","))
                test.eq(calls, 1)
            end)
        end
    end)
    test.describe("Hive remote discovery failures", function()
        test.it("fails discovery when an application admission cannot be read instead of listing no tools", function()
            declare("bee.tests.hive:remote_discovery_owner")
            local changes = assert(registry.snapshot()):changes()
            changes:create({id = ADMISSION, kind = "registry.entry", meta = {type = "bee.node.application_admission"},
                data = {bindings = "unreadable"}})
            assert(changes:apply())
            local reply = assert(protocol.call(assert(system.node.id()), "application.discover", {}, "5s", true))
            changes = assert(registry.snapshot()):changes()
            changes:delete(ADMISSION)
            assert(changes:apply())
            withdraw()
            test.is_false(reply.ok)
            test.contains(tostring(reply.error), "discovery")
        end)
        test.it("fails discovery when the application grants cannot be read", function()
            assert(process.registry.register("bee.test.hive.find_failure"))
            local reply = assert(protocol.call(assert(system.node.id()), "application.discover", {}, "5s", true))
            process.registry.unregister("bee.test.hive.find_failure")
            test.is_false(reply.ok)
            test.contains(tostring(reply.error), "application grants cannot be read")
        end)
        test.it("fails a test plan when the application's overlay cannot be opened", function()
            declare("bee.tests.hive:remote_discovery_owner")
            assert(process.registry.register("bee.test.hive.overlay_failure"))
            local reply = assert(protocol.call(assert(system.node.id()), "application.tests",
                {operation = "list", application = APP}, "5s", true))
            process.registry.unregister("bee.test.hive.overlay_failure")
            withdraw()
            test.is_true(reply.ok, tostring(reply.error))
            local answer = assert(bounds.object(assert(reply.value).reply))
            test.is_false(answer.ok)
            test.contains(tostring(assert(bounds.object(answer.error)).message), "cannot be opened")
        end)
    end)
end

return test.run_cases(define_tests)

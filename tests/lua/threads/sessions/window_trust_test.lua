-- SPDX-License-Identifier: MIT
-- Opens a saved agy window profile the way the Agents app does, with the
-- app's own principal and policies, down to the settings file the CLI reads.
local test = require("test")
local funcs = require("funcs")
local security = require("security")
local registry = require("registry")
local process = require("process")
local channel = require("channel")
local time = require("time")
local system = require("system")
local uuid = require("uuid")
local env = require("env")
local exec = require("exec")
local events = require("events")
local json = require("json")
local bounds = require("bounds")
local folders = require("folders")
local configuration = require("configuration")
local node_client = require("node_client")
local application = require("application")
type Object = {[string]: unknown}
local DEFINITION = "bee.driver.agy.profiles:default_window"
local POLICY = "bee.driver.agy.security:launch_policy_agy_window"
local OTHERS = {"claude", "codex"}
local BINDING = "bee.drivers.agy.binding:binding"
local ROOT = "bee.tests.harness:project_fixture"

local function object(value: unknown): Object return assert(bounds.object(value)) end
local function list(value: unknown): {unknown} return assert(bounds.array(value, 64)) end
local function fresh(prefix: string): string return prefix .. "-" .. assert(uuid.v7()) end
local function scope_of(names: {string}): security.Scope
    local policies: {security.Policy} = {}
    for _, name in ipairs(names) do policies[#policies + 1] = assert(security.policy(name)) end
    return security.new_scope(policies)
end
-- The scope the node gives an Agents app process: the application group its
-- admission selects with that group's boundaries, as the node composes it, and
-- the policies the app's process entry declares, which the runtime adds.
local function app_scope(workspace: string, removed: string?): security.Scope
    local definition = assert(application.definition("bee.harness.app:app"))
    local scope = assert(application.scope(definition, workspace))
    local entry = assert(registry.get("bee.harness.app:app"))
    local declared = object(object(entry.data).security)
    for _, name in ipairs(assert(bounds.ids(declared.policies, true))) do
        if name ~= removed then scope = scope:with(assert(security.policy(name))) end
    end
    return scope
end

local function shell(script: string): string
    local executor = assert(exec.get("bee.placement.native.env:placement_executor"))
    local proc = assert(executor:exec(script))
    local stdout = proc:stdout_stream()
    assert(proc:start())
    local content = ""
    while true do
        local chunk: unknown = stdout:read(8192)
        if type(chunk) ~= "string" or chunk == "" then break end
        content = content .. chunk
    end
    proc:wait(); stdout:close(); executor:release()
    return content
end

local function define_tests()
    test.describe("Agents window start of a saved agy profile with folder trust", function()
        -- Every case is one person in a workspace of its own.
        local workspace, actor, inbox, own
        test.before_each(function()
            local directory = assert(folders.directory(ROOT)) .. "/" .. fresh("window-trust-workspace")
            shell("sh -c 'mkdir -p " .. directory .. "/.git'")
            own = directory
            local added, add_error = node_client.call(assert(system.node.id()), "workspace_add", {path = directory, label = fresh("window-trust")})
            assert(added, tostring(add_error))
            workspace = tostring(added.workspace)
            actor = assert(security.new_actor("bee.application:" .. workspace .. ":window-trust",
                {workspace_id = workspace, definition_id = "bee.harness.app:app"}))
            inbox = assert(security.new_actor("bee.application:" .. workspace .. ":window-trust-inbox",
                {workspace_id = workspace, definition_id = "bee.approvals.inbox.app:app"}))
        end)
        local function person(removed: string?): funcs.Executor
            return funcs.new():with_actor(actor):with_scope(app_scope(workspace, removed))
                :with_context({["bee.workspace_id"] = workspace})
        end
        local function decider(): funcs.Executor
            return funcs.new():with_actor(inbox):with_scope(scope_of({"bee.tests.approvals:client_test_policy", "bee.security.approvals:approval_decide_policy"}))
        end
        local function reply_of(raw: unknown, err: unknown): Object
            if err then error(tostring(err)) end
            return object(raw)
        end
        local function pending(): {Object}
            local reply = reply_of(decider():call("bee.approvals.binding:inbox", {workspace_id = workspace, limit = 64}))
            assert(reply.ok == true, tostring(reply.error and object(reply.error).message))
            local rows: {Object} = {}
            for _, raw in ipairs(assert(bounds.array(object(reply.value).changes, 64))) do
                local row = object(object(raw).request or raw)
                if row.state == "pending" then rows[#rows + 1] = row end
            end
            return rows
        end
        local function folder(name: string): (string, string)
            local path = fresh(name)
            local absolute = assert(folders.directory(ROOT)) .. "/" .. path
            shell("sh -c 'mkdir -p " .. absolute .. "/.git'")
            return path, absolute
        end
        local function save_profile(trust: string?, driver: string?, model_provider: string?): string
            local id = fresh("window-trust-profile")
            local saved = reply_of(person():call("bee.harness.binding:call", {operation = "put", workspace_id = workspace,
                profile_id = id, expected_revision = 0, idempotency_key = fresh("put"), profile = {schema_revision = "bee.agent-profile@3",
                    name = fresh("Trusted agent"), definition_ref = driver and "bee.driver." .. driver .. ".profiles:default_window" or DEFINITION,
                    driver_binding_ref = driver and "bee.drivers." .. driver .. ".binding:binding" or BINDING,
                    provider = {options = {folder_trust = trust or "approved-workdir", model_provider = model_provider}}, bee = {permission_answers = "provider",
                        mcp = {{tool = "thread_read", scope = {}}, {tool = "session_open", scope = {}}}},
                    placement = {kind = "native", home = "private"}}}))
            assert(saved.ok == true, tostring(json.encode(saved)))
            return id
        end
        -- Without a path the session works in its workspace's own folder.
        local function request(profile: string, path: string?, key: string, definition: string?): Object
            return {operation_key = key, spec = {definition = definition or DEFINITION, profile = {id = profile, revision = 1},
                workdir = path and {root_ref = ROOT, path = path} or nil}}
        end
        local function open(executor: funcs.Executor, profile: string, path: string?, definition: string?)
            return assert(executor:async("bee.threads.sessions.binding:open", request(profile, path, fresh("open"), definition)))
        end
        local function result(future: any): Object
            local deadline = time.after("30s")
            local event = channel.select({future:response():case_receive(), deadline:case_receive()})
            assert(event.channel == future:response(), "the start did not answer")
            local payload, err = future:result()
            assert(not err, tostring(err))
            return object(assert(payload):data())
        end
        -- answer waits for the start's Needs you question and decides it.
        local function answer(subscription: any, decision: string, future: any): Object
            local deadline = time.after("20s")
            while true do
                for _, row in ipairs(pending()) do
                    local decided = reply_of(decider():call("bee.approvals.binding:decide", {approval_id = row.approval_id,
                        decision = decision, expected_revision = row.revision, proposal_digest = row.proposal_digest}))
                    assert(decided.ok == true, tostring(decided.error and object(decided.error).message))
                    return row
                end
                local event = channel.select({subscription:channel():case_receive(), future:response():case_receive(), deadline:case_receive()})
                if event.channel == future:response() then
                    error("Needs you raised no folder trust question; the start answered " .. tostring(json.encode(result(future))))
                end
                assert(event.ok and event.channel ~= deadline, "Needs you raised no folder trust question")
            end
        end
        local function started(reply: Object): string
            assert(reply.ok == true, tostring(reply.error and object(reply.error).message))
            return assert(bounds.id(object(reply.value).session))
        end
        -- The terminal starts the way the app starts it when the person opens it.
        local function settings(session: string, absolute: string): Object
            local raw, err = person():call("bee.harness.binding:present_restore", {session = session})
            local restored = reply_of(raw, err)
            assert(restored.ok == true, tostring(restored.error and object(restored.error).message))
            local deadline = time.after("30s")
            while true do
                local content = shell("sh -c 'cat " .. absolute .. "/.agy-seen.json 2>/dev/null || true'")
                if content ~= "" then
                    local listed = object((json.decode(shell("sh -c 'cat " .. absolute .. "/.agy-served.json'"))))
                    shell("sh -c 'rm -f " .. absolute .. "/.agy-seen.json " .. absolute .. "/.agy-served.json'")
                    local seen = object((json.decode(content)))
                    local expected: {string} = {}
                    for _, tool in ipairs(list(object(listed.result).tools)) do
                        expected[#expected + 1] = "mcp(bee/" .. tostring(object(tool).name) .. ")"
                    end
                    table.sort(expected)
                    assert(#expected > 2, "the endpoint listed no tools: " .. tostring(json.encode(listed)))
                    local allowed: {string} = {}
                    for _, entry in ipairs(list(object(seen.permissions).allow)) do allowed[#allowed + 1] = tostring(entry) end
                    test.eq(table.concat(allowed, "\n"), table.concat(expected, "\n"))
                    test.not_nil(bounds.member("mcp(bee/thread_read)", allowed))
                    test.not_nil(bounds.member("mcp(bee/session_open)", allowed))
                    test.is_nil(bounds.member("mcp(bee/thread_message)", allowed))
                    test.is_nil(bounds.member("mcp(other/search)", allowed))
                    return seen
                end
                local event = channel.select({time.after("50ms"):case_receive(), deadline:case_receive()})
                assert(event.ok and event.channel ~= deadline, "the agent did not start")
            end
        end
        local function stop(session: string)
            local lifecycle = assert(process.events())
            local owner = process.registry.lookup("bee.session.window/" .. session)
            if not owner or not process.monitor(owner) then return end
            process.terminate(owner)
            local deadline = time.after("10s")
            while true do
                local event = channel.select({lifecycle:case_receive(), deadline:case_receive()})
                assert(event.ok and event.channel == lifecycle, "the window owner did not exit")
                if event.value.kind == process.event.EXIT and tostring(event.value.from) == tostring(owner) then break end
            end
        end
        -- with_host binds each driver's window to a fixture executable and admits
        -- the fixture folders.
        local function with_host(body: () -> ())
            local bin = assert(bounds.text(env.get("bee.tests.harness:fixture_bin")))
            local originals: {registry.Entry} = {}
            local changes = assert(registry.snapshot()):changes()
            for _, driver in ipairs({"agy", "claude", "codex"}) do
                local id = "bee.driver." .. driver .. ".security:launch_policy_" .. driver .. "_window"
                originals[#originals + 1] = assert(registry.get(id))
                local changed = assert(registry.get(id))
                local data = object(changed.data)
                data.fixture = true
                data.executable_env = {}
                data.executables = {[driver] = bin .. "/" .. driver}
                assert(changes:update(changed))
            end
            originals[#originals + 1] = assert(registry.get("bee.node:folder_roots"))
            local listed = assert(registry.get("bee.node:folder_roots"))
            local roots = object(listed.data).roots :: {unknown}
            roots[#roots + 1] = {root_ref = ROOT, access = "write"}
            assert(changes:update(listed)); assert(changes:apply())
            local manage = funcs.new():with_actor(assert(security.new_actor("window-trust-host")))
                :with_scope(scope_of({"bee.tests.harness:gateway_client_policy", "bee.tests.support:gateway_manage_policy"}))
            local opened = reply_of(manage:call("bee.gateway.binding:open", {address = assert(configuration.endpoint())}))
            assert(opened.ok == true, tostring(opened.error and object(opened.error).message))
            local ok, failure = pcall(body)
            local restore = assert(registry.snapshot()):changes()
            for _, original in ipairs(originals) do assert(restore:update(original)) end
            assert(restore:apply())
            assert(ok, tostring(failure))
        end

        test.it("asks the person once, trusts the folder, and reuses the grant for later starts", function()
            with_host(function()
                local profile = save_profile()
                local path, absolute = nil, own
                local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                local first = open(person(), profile, path)
                local row = answer(subscription, "approved", first)
                subscription:close()
                local session = started(result(first))
                local seen = settings(session, absolute)
                test.eq(list(seen.trustedWorkspaces)[1], absolute)
                stop(session)
                -- The same session starts again over the home the agent wrote to.
                test.eq(list(settings(session, absolute).trustedWorkspaces)[1], absolute)
                stop(session)

                local second = started(result(open(person(), profile, path)))
                test.eq(#pending(), 0)
                test.eq(list(settings(second, absolute).trustedWorkspaces)[1], absolute)
                stop(second)

                -- An agent's start through the gateway reuses the live grant.
                local agent = funcs.new():with_actor(actor):with_scope(app_scope(workspace))
                    :with_context({["bee.workspace_id"] = workspace, ["bee.gateway.binding"] = {binding_id = "agent-binding"}})
                local peer = started(result(open(agent, profile, path)))
                test.eq(#pending(), 0)
                test.eq(list(settings(peer, absolute).trustedWorkspaces)[1], absolute)
                stop(peer)

                -- Without a grant it starts untrusted and asks nothing.
                local other, other_absolute = folder("ungranted")
                local untrusted = started(result(open(agent, profile, other)))
                test.eq(#pending(), 0)
                test.is_nil(settings(untrusted, other_absolute).trustedWorkspaces)
                stop(untrusted)
            end)
        end)
        test.it("starts the definition without a saved profile", function()
            with_host(function()
                local reply = result(assert(person():async("bee.threads.sessions.binding:open",
                    {operation_key = fresh("open"), spec = {definition = DEFINITION}})))
                test.eq(#pending(), 0)
                stop(started(reply))
            end)
        end)
        test.it("asks nothing for a profile that leaves trust to the agent", function()
            with_host(function()
                local profile = save_profile("ask")
                local path, absolute = folder("own-trust")
                local session = started(result(open(person(), profile, path)))
                test.eq(#pending(), 0)
                test.is_nil(settings(session, absolute).trustedWorkspaces)
                stop(session)
            end)
        end)
        test.it("keeps the delivered model provider beside the allowed tools", function()
            with_host(function()
                local profile = save_profile("ask", nil, "gemini")
                local path, absolute = folder("provider")
                local session = started(result(open(person(), profile, path)))
                test.eq(settings(session, absolute).modelProvider, "gemini")
                stop(session)
            end)
        end)
        test.it("asks for every driver that trusts an approved folder", function()
            with_host(function()
                for _, driver in ipairs(OTHERS) do
                    local profile = save_profile(nil, driver)
                    local path = folder(driver)
                    local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                    local future = open(person(), profile, path, "bee.driver." .. driver .. ".profiles:default_window")
                    local row = answer(subscription, "denied", future)
                    subscription:close()
                    test.contains(tostring(object(row.prompt).text), "Trust this folder for " .. driver)
                    test.contains(tostring(object(result(future).error).message), "Folder trust was not approved")
                end
            end)
        end)
        test.it("refuses the start when the person declines", function()
            with_host(function()
                local profile = save_profile()
                local path = folder("declined")
                local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                local future = open(person(), profile, path)
                answer(subscription, "denied", future)
                subscription:close()
                local reply = result(future)
                test.eq(reply.ok, false)
                test.contains(tostring(object(reply.error).message), "Folder trust was not approved")
            end)
        end)
        test.it("says why when the person's app cannot ask for trust", function()
            with_host(function()
                local profile = save_profile()
                local path = folder("unable")
                local reply = result(open(person("bee.security.approvals:confirmation_authority"), profile, path))
                test.eq(reply.ok, false)
                test.contains(tostring(object(reply.error).message), "Folder trust needs your approval")
                test.eq(#pending(), 0)
            end)
        end)
    end)
end
return test.run_cases(define_tests)

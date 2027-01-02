-- SPDX-License-Identifier: MIT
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
local hash = require("hash")
local peer_route = require("peer_route")
local bounds = require("bounds")
local folders = require("folders")
local configuration = require("configuration")
local node_client = require("node_client")
local application = require("application")
local quote = require("quote")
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

local function opened(reply: Object): string
    assert(reply.ok == true, tostring(json.encode(reply)))
    return assert(bounds.id(object(reply.value).session))
end

local function run(argv: {string}): string
    local executor = assert(exec.get("bee.placement.native.env:placement_executor"))
    local proc = assert(executor:exec(quote.line(argv)))
    local stdout = proc:stdout_stream()
    assert(proc:start())
    local chunks: {string} = {}
    while true do
        local chunk: unknown = stdout:read(8192)
        if type(chunk) ~= "string" or chunk == "" then break end
        chunks[#chunks + 1] = chunk
    end
    proc:wait(); stdout:close(); executor:release()
    return table.concat(chunks)
end

local function define_tests()
    test.describe("Agents window start of a saved agy profile with folder trust", function()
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
        local function answer(subscription: any, decision: string, future: any, before: (() -> ())?): Object
            local deadline = time.after("20s")
            while true do
                for _, row in ipairs(pending()) do
                    if before then before() end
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
        local function ended(session: string)
            local lifecycle = assert(process.events())
            local owner = process.registry.lookup("bee.session.window/" .. session)
            if not owner or not process.monitor(owner) then return end
            local deadline = time.after("10s")
            while true do
                local event = channel.select({lifecycle:case_receive(), deadline:case_receive()})
                assert(event.ok and event.channel == lifecycle, "the agent still runs under the replaced approval")
                if event.value.kind == process.event.EXIT and tostring(event.value.from) == tostring(owner) then break end
            end
        end
        local function id_of_tools(): string
            local id = fresh("window-trust-caller")
            local tools: {Object} = {}
            for _, name in ipairs({"thread_read", "session_open", "session_run", "session_send", "session_await", "session_list", "question"}) do
                tools[#tools + 1] = {tool = name, scope = {}}
            end
            local saved = reply_of(person():call("bee.harness.binding:call", {operation = "put", workspace_id = workspace,
                profile_id = id, expected_revision = 0, idempotency_key = fresh("put"), profile = {schema_revision = "bee.agent-profile@3",
                    name = fresh("Calling agent"), definition_ref = DEFINITION, driver_binding_ref = BINDING,
                    provider = {options = {folder_trust = "ask"}}, bee = {permission_answers = "provider", mcp = tools},
                    placement = {kind = "native", home = "private"}}}))
            assert(saved.ok == true, tostring(json.encode(saved)))
            return id
        end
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
            assert(changes:update(listed))
            originals[#originals + 1] = assert(registry.get("bee.tests.threads.sessions:fake_owner"))
            local synthetic = assert(registry.get("bee.tests.threads.sessions:fake_owner"))
            for _, implemented in ipairs(list(object(synthetic.data).contracts)) do object(implemented).default = false end
            assert(changes:update(synthetic)); assert(changes:apply())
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

        local function agent(): (string, (string, Object) -> Object)
            local profile = id_of_tools()
            local session = started(result(open(person(), profile, nil)))
            settings(session, own)
            local config = object((json.decode(shell("sh -c 'cat " .. own .. "/.agy-config.json'"))))
            local server = object(object(config.mcpServers).bee)
            local authorization = tostring(object(server.headers).Authorization)
            local function tool(name: string, arguments: Object): Object
                local body = assert(json.encode({jsonrpc = "2.0", id = 1, method = "tools/call",
                    params = {name = name, arguments = arguments}}))
                local output = run({"curl", "-s", "-X", "POST", "-H", "Authorization: " .. authorization,
                    "-H", "Content-Type: application/json", "-H", "Accept: application/json, text/event-stream",
                    "-d", body, tostring(server.serverUrl)})
                local response = object((json.decode(output)))
                local answered = object(response.result)
                assert(answered.structuredContent ~= nil, output)
                return object(answered.structuredContent)
            end
            return session, tool
        end
        local function started_in(absolute: string)
            local deadline = time.after("30s")
            while shell("sh -c 'cat " .. absolute .. "/.agy-seen.json 2>/dev/null || true'") == "" do
                local event = channel.select({time.after("50ms"):case_receive(), deadline:case_receive()})
                assert(event.ok and event.channel ~= deadline, "no agent started in " .. absolute)
            end
            shell("sh -c 'rm -f " .. absolute .. "/.agy-seen.json " .. absolute .. "/.agy-served.json " .. absolute .. "/.agy-config.json'")
        end
        local function sessions_of_workspace(): integer
            local reply = reply_of(person():call("bee.threads.sessions.binding:list", {filter = {workspace = workspace}}))
            assert(reply.ok == true, tostring(json.encode(reply)))
            return #list(object(reply.value).items)
        end
        local function outside(reply: Object)
            test.eq(reply.ok, false, tostring(json.encode(reply)))
            local fault = object(reply.error)
            test.eq(fault.code, "FORBIDDEN")
            test.contains(tostring(fault.message), "folder /usr is not in a folder agents work in on this host")
            test.contains(tostring(fault.message), assert(folders.directory("bee.env:workspace_root")))
        end

        local function write(path: string, content: string)
            run({"sh", "-c", 'mkdir -p "${1%/*}" && printf %s "$2" > "$1"', "write", path, content})
        end
        local HOOKS = ".agents/hooks.json"
        local function hooks(command: string): string
            return '{\n  "guard": {\n    "PreToolUse": [{"command": "' .. command .. '"}]\n  }\n}\n'
        end
        local function asked(decision: string, profile: string, path: string, definition: string?, before: (() -> ())?): (Object, any)
            local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
            local future = open(person(), profile, path, definition)
            local row = answer(subscription, decision, future, before)
            subscription:close()
            return object(object(row.proposal).payload), future
        end
        local function recorded(absolute: string): {Object}
            local reply = reply_of(decider():call("bee.approvals.binding:grant", {operation = "list", workspace_id = workspace, domain = "profile_choices"}))
            assert(reply.ok == true, tostring(json.encode(reply)))
            local live: {Object} = {}
            for _, raw in ipairs(list(object(reply.value).grants)) do
                local grant = object(raw)
                local parameters = object(object(grant.scope).parameters)
                if grant.state == "active" and parameters.canonical_workdir == absolute then live[#live + 1] = parameters end
            end
            return live
        end
        local function shown(payload: Object): (Object, integer)
            local files = list(payload.project_config)
            return files[1] and object(files[1]) or {}, #files
        end
        local function refused(reply: Object, reason: string)
            test.eq(reply.ok, false, tostring(json.encode(reply)))
            test.contains(tostring(object(reply.error).message), reason)
        end
        test.it("refuses an agent a folder outside the admitted folders when it opens the session", function()
            with_host(function()
                local parent, tool = agent()
                local before = sessions_of_workspace()
                local state = assert(env.get("bee.env:state_dir"))
                local private = tool("session_open", {spec = {definition = DEFINITION,
                    workdir = {root_ref = "bee.node:machine", path = state:sub(2)}}, operation_key = fresh("open")})
                test.eq(private.ok, false, tostring(json.encode(private)))
                test.eq(object(private.error).code, "DENIED")
                test.contains(tostring(object(private.error).message), "private state")
                for _, workdir in ipairs({{root_ref = "bee.node:machine", path = "usr"}}) do
                    outside(tool("session_open", {spec = {definition = DEFINITION, workdir = workdir}, operation_key = fresh("open")}))
                    outside(tool("session_run", {spec = {definition = DEFINITION, workdir = workdir}, input = "hello", operation_key = fresh("run")}))
                end
                test.eq(sessions_of_workspace(), before)
                stop(parent)
            end)
        end)
        test.it("starts an agent's peer in a folder inside an admitted one, by either path form", function()
            with_host(function()
                local parent, tool = agent()
                local _, absolute = folder("by-absolute-path")
                local _, other = folder("by-relative-path")
                local root = assert(folders.directory("bee.env:workspace_root"))
                assert(other:sub(1, #root + 1) == root .. "/", other .. " is not under " .. root)
                for _, case in ipairs({
                    {folder = absolute, workdir = {root_ref = "bee.node:machine", path = absolute:sub(2)}},
                    {folder = other, workdir = {root_ref = "bee.env:workspace_root", path = other:sub(#root + 2)}},
                }) do
                    local peer = opened(tool("session_open", {spec = {definition = DEFINITION, workdir = case.workdir}, operation_key = fresh("open")}))
                    local sent = tool("session_send", {session = peer, input = "hello", operation_key = fresh("send")})
                    test.eq(sent.ok, true, tostring(json.encode(sent)))
                    started_in(case.folder)
                    stop(peer)
                end
                stop(parent)
            end)
        end)
        test.it("starts an agent's peer without a folder in the workspace's own folder", function()
            with_host(function()
                local parent, tool = agent()
                local peer = opened(tool("session_open", {spec = {definition = DEFINITION}, operation_key = fresh("open")}))
                local sent = tool("session_send", {session = peer, input = "hello", operation_key = fresh("send")})
                test.eq(sent.ok, true, tostring(json.encode(sent)))
                started_in(own)
                stop(peer)
                stop(parent)
            end)
        end)
        test.it("answers the sender's await with the failure of a peer that cannot start", function()
            with_host(function()
                local parent, tool = agent()
                local missing = own .. "/" .. fresh("missing")
                local peer = opened(tool("session_open", {spec = {definition = DEFINITION,
                    workdir = {root_ref = "bee.node:machine", path = missing:sub(2)}}, operation_key = fresh("open")}))
                for _ = 1, 2 do
                    local sent = tool("session_send", {session = peer, input = "hello", operation_key = fresh("send")})
                    test.eq(sent.ok, true, tostring(json.encode(sent)))
                    local work = assert(bounds.id(object(sent.value).work))
                    local awaited = tool("session_await", {subject = work, timeout_ms = 30000})
                    test.eq(awaited.ok, true, tostring(json.encode(awaited)))
                    local observation = object(awaited.value)
                    test.eq(observation.tag, "ready", tostring(json.encode(awaited)))
                    local settled = object(observation.result)
                    test.eq(settled.outcome, "failed")
                    test.eq(object(settled.error).code, "START_FAILED")
                    test.contains(tostring(object(settled.error).message), missing)
                end
                local listed = reply_of(person():call("bee.threads.sessions.binding:list", {filter = {workspace = workspace}}))
                local row: Object? = nil
                for _, raw in ipairs(list(object(listed.value).items)) do
                    if object(raw).session == peer then row = object(raw) end
                end
                local last = object(assert(row).last_result)
                test.eq(last.outcome, "failed")
                test.contains(tostring(last.summary), missing)
                local ring = reply_of(funcs.new():with_actor(assert(security.new_actor("window-trust-shell")))
                    :with_scope(scope_of({"bee.shell:diagnostics"})):call("bee.diagnostics:recent", {}))
                test.eq(ring.ok, true, tostring(json.encode(ring)))
                local kept = false
                for _, raw in ipairs(assert(bounds.array(ring.entries, 256))) do
                    kept = kept or tostring(object(raw).cause):find(missing, 1, true) ~= nil
                end
                test.is_true(kept, "the ring does not hold the cause")
                stop(peer)
                stop(parent)
            end)
        end)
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
                test.eq(list(settings(session, absolute).trustedWorkspaces)[1], absolute)
                stop(session)

                local second = started(result(open(person(), profile, path)))
                test.eq(#pending(), 0)
                test.eq(list(settings(second, absolute).trustedWorkspaces)[1], absolute)
                stop(second)

                local agent = funcs.new():with_actor(actor):with_scope(app_scope(workspace))
                    :with_context({["bee.workspace_id"] = workspace, ["bee.gateway.binding"] = {binding_id = "agent-binding"}})
                local peer = started(result(open(agent, profile, path)))
                test.eq(#pending(), 0)
                test.eq(list(settings(peer, absolute).trustedWorkspaces)[1], absolute)
                stop(peer)

                local other, other_absolute = folder("ungranted")
                local untrusted = started(result(open(agent, profile, other)))
                test.eq(#pending(), 0)
                test.is_nil(settings(untrusted, other_absolute).trustedWorkspaces)
                stop(untrusted)
            end)
        end)
        test.it("shows the folder's agent configuration and binds the approval to exactly it", function()
            with_host(function()
                local profile = save_profile()
                local path, absolute = folder("configured")
                write(absolute .. "/" .. HOOKS, hooks("./guard.sh"))

                local payload, first = asked("approved", profile, path)
                local file, count = shown(payload)
                test.eq(count, 1)
                test.eq(file.path, HOOKS)
                test.eq(file.content, hooks("./guard.sh"))
                test.is_nil(payload.project_config_changes)
                local session = started(result(first))
                test.eq(list(settings(session, absolute).trustedWorkspaces)[1], absolute)
                stop(session)
                local grants = recorded(absolute)
                test.eq(#grants, 1)
                local bound = object(list(grants[1].project_config)[1])
                test.eq(bound.path, HOOKS)
                test.eq(bound.sha256, assert(hash.sha256(hooks("./guard.sh"))))
                test.is_nil(bound.content)

                local second = started(result(open(person(), profile, path)))
                test.eq(#pending(), 0)
                test.eq(list(settings(second, absolute).trustedWorkspaces)[1], absolute)

                write(absolute .. "/" .. HOOKS, hooks("./other.sh"))
                local changed, third = asked("approved", profile, path)
                local change = object(list(changed.project_config_changes)[1])
                test.eq(change.path, HOOKS)
                test.eq(change.change, "changed")
                test.eq((shown(changed)).content, hooks("./other.sh"))
                stop(started(result(third)))
                test.eq(#recorded(absolute), 1)
                ended(second)

                write(absolute .. "/" .. HOOKS, hooks("./guard.sh"))
                local _, reverted = asked("denied", profile, path)
                refused(result(reverted), "Folder trust was not approved")
                refused(result(reverted), "set the profile's folder trust to ask")

                shell("sh -c 'rm " .. absolute .. "/" .. HOOKS .. "'")
                local removed, fourth = asked("approved", profile, path)
                local gone = object(list(removed.project_config_changes)[1])
                test.eq(gone.change, "removed")
                test.is_nil(removed.project_config)
                stop(started(result(fourth)))
                local after = recorded(absolute)
                test.eq(#after, 1)
                test.eq(#list(after[1].project_config), 0)
            end)
        end)
        test.it("keeps one approval when two waiting starts approve the same configuration", function()
            with_host(function()
                local profile = save_profile()
                local path, absolute = folder("twice")
                write(absolute .. "/" .. HOOKS, hooks("./guard.sh"))
                local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                local futures = {open(person(), profile, path), open(person(), profile, path)}
                local deadline = time.after("20s")
                while #pending() < 2 do
                    local event = channel.select({subscription:channel():case_receive(), deadline:case_receive()})
                    assert(event.ok and event.channel ~= deadline, "Needs you did not raise both questions")
                end
                for _, row in ipairs(pending()) do
                    local decided = reply_of(decider():call("bee.approvals.binding:decide", {approval_id = row.approval_id,
                        decision = "approved", expected_revision = row.revision, proposal_digest = row.proposal_digest}))
                    assert(decided.ok == true, tostring(json.encode(decided)))
                end
                subscription:close()
                local sessions = {started(result(futures[1])), started(result(futures[2]))}
                test.eq(#recorded(absolute), 1)
                for _, session in ipairs(sessions) do stop(session) end
            end)
        end)
        test.it("asks again for a configuration file added beside an approved one", function()
            with_host(function()
                local profile = save_profile(nil, "claude")
                local definition = "bee.driver.claude.profiles:default_window"
                local path, absolute = folder("two-files")
                write(absolute .. "/.claude/settings.json", "{}\n")
                local _, first = asked("approved", profile, path, definition)
                stop(started(result(first)))
                write(absolute .. "/.mcp.json", '{"mcpServers": {}}\n')
                local payload, second = asked("denied", profile, path, definition)
                test.eq(#list(payload.project_config), 2)
                local change = object(list(payload.project_config_changes)[1])
                test.eq(change.path, ".mcp.json")
                test.eq(change.change, "added")
                refused(result(second), "Folder trust was not approved")
            end)
        end)
        test.it("refuses a start that cannot ask once the configuration differs", function()
            with_host(function()
                local profile = save_profile()
                local path, absolute = folder("cannot-ask")
                write(absolute .. "/" .. HOOKS, hooks("./guard.sh"))
                local _, first = asked("approved", profile, path)
                stop(started(result(first)))
                write(absolute .. "/" .. HOOKS, hooks("./other.sh"))
                local reply = result(open(person("bee.security.approvals:confirmation_authority"), profile, path))
                refused(reply, "the folder's agent configuration changed since you approved it: " .. HOOKS)
                refused(reply, "Start it from Agents to review it again, or set the profile's folder trust to ask")
                test.eq(#pending(), 0)
            end)
        end)
        local function start_failure(executor: funcs.Executor, session: string): string
            local sent = reply_of(executor:call("bee.threads.sessions.binding:send", {session = session, input = "hello", operation_key = fresh("send")}))
            assert(sent.ok == true, tostring(json.encode(sent)))
            local awaited = reply_of(executor:call("bee.threads.sessions.binding:await", {subject = object(sent.value).work, timeout_ms = 30000}))
            local settled = object(object(awaited.value).result)
            test.eq(settled.outcome, "failed", tostring(json.encode(awaited)))
            return tostring(object(settled.error).message)
        end
        test.it("refuses the start when the file changes between the question and the approval", function()
            with_host(function()
                local profile = save_profile()
                local path, absolute = folder("raced")
                write(absolute .. "/" .. HOOKS, hooks("./guard.sh"))
                local _, future = asked("approved", profile, path, nil, function() write(absolute .. "/" .. HOOKS, hooks("./other.sh")) end)
                local session = started(result(future))
                test.contains(start_failure(person(), session), "the folder's agent configuration changed since you approved it: " .. HOOKS)
                test.eq(shell("sh -c 'cat " .. absolute .. "/.agy-seen.json 2>/dev/null || true'"), "")
                stop(session)
            end)
        end)
        test.it("fails an agent's start of a profile whose folder configuration differs from the approved one", function()
            with_host(function()
                local profile = save_profile()
                local path, absolute = folder("peer")
                write(absolute .. "/" .. HOOKS, hooks("./guard.sh"))
                local _, first = asked("approved", profile, path)
                stop(started(result(first)))
                write(absolute .. "/" .. HOOKS, hooks("./other.sh"))
                shell("sh -c 'rm -f " .. absolute .. "/.agy-seen.json'")
                local agent = funcs.new():with_actor(actor):with_scope(app_scope(workspace))
                    :with_context({["bee.workspace_id"] = workspace, ["bee.gateway.binding"] = {binding_id = "agent-binding"}})
                local peer = started(result(open(agent, profile, path)))
                test.contains(start_failure(agent, peer), "the folder's agent configuration changed since you approved it: " .. HOOKS)
                test.eq(shell("sh -c 'cat " .. absolute .. "/.agy-seen.json 2>/dev/null || true'"), "")
                stop(peer)
            end)
        end)
        test.it("refuses configuration it cannot show the person", function()
            with_host(function()
                local profile = save_profile()
                local cases = {
                    {'printf {} > "$1/real"; ln -s ../real "$1/.agents/hooks.json"', "it is a symbolic link"},
                    {'rmdir "$1/.agents"; mkdir "$1/real"; printf {} > "$1/real/hooks.json"; ln -s real "$1/.agents"', ".agents is a symbolic link"},
                    {'printf {} > "$1/.agents/hooks.json"; chmod 000 "$1/.agents/hooks.json"', "it cannot be read"},
                    {'head -c 7000 /dev/zero | tr "\\0" a > "$1/.agents/hooks.json"', "more than Needs you can show"},
                    {'mkdir "$1/.agents/hooks.json"', "it is not a regular file"},
                }
                for _, case in ipairs(cases) do
                    local path, absolute = folder("unshowable")
                    run({"sh", "-c", 'mkdir -p "$1/.agents" && ' .. case[1], "setup", absolute})
                    local reply = result(open(person(), profile, path))
                    refused(reply, case[2])
                    refused(reply, "set the profile's folder trust to ask")
                    test.eq(#pending(), 0)
                end
            end)
        end)
        -- What another bee of the hive gets over the approvals route.
        local function peer(op: string, args: Object): (string, Object)
            local served = object(peer_route.serve({peer = "window-trust-peer", op = op, args = args}))
            assert(served.ok == true, tostring(json.encode(served)))
            return assert(json.encode(served.value)), object(served.value)
        end
        local function lacks(text: string, marker: string, where: string)
            test.is_nil((text:find(marker, 1, true)), where .. " carries the file's content")
        end
        local MARKER = "guard-only-on-this-bee"
        test.it("keeps the folder's configuration with this bee's own Needs you", function()
            with_host(function()
                local parent, tool = agent()
                local profile = save_profile()
                local path, absolute = folder("local-only")
                write(absolute .. "/" .. HOOKS, hooks("./" .. MARKER .. ".sh"))
                local announced = assert(events.subscribe("bee.attention"))
                local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                local future = open(person(), profile, path)
                local asked_row: Object? = nil
                local row = answer(subscription, "approved", future, function()
                    local waiting = pending()[1]
                    asked_row = waiting
                    local id = waiting.approval_id
                    -- The record holds no thread, so no thread record is written.
                    test.is_nil(waiting.thread_id)
                    test.is_nil(waiting.binding)

                    local snapshot, page = peer("feed_snapshot", {workspace_id = workspace, limit = 64})
                    lacks(snapshot, MARKER, "the approval feed")
                    local listed = object(page.value)
                    test.eq(#list(listed.items), 0)
                    local events_page = peer("feed_read_after", {workspace_id = workspace, cursor = 0, limit = 64,
                        expected_scope_revision = listed.scope_revision})
                    lacks(events_page, MARKER, "the approval feed's changes")
                    local read, refused_read = peer("read", {approval_id = id})
                    lacks(read, MARKER, "a peer's read")
                    test.eq(object(refused_read.error).code, "DENIED")
                    local decided, refused_decide = peer("decide", {approval_id = id, expected_revision = waiting.revision,
                        proposal_digest = waiting.proposal_digest, decision = "approved"})
                    lacks(decided, MARKER, "a peer's decision")
                    test.eq(object(refused_decide.error).code, "DENIED")

                    local asked = tool("question", {operation = "read", approval_id = id})
                    test.eq(asked.ok, false, tostring(json.encode(asked)))
                    lacks(assert(json.encode(asked)), MARKER, "the agent's question tool")
                end)
                subscription:close()
                test.contains(assert(json.encode(object(row.proposal).payload)), MARKER)
                local session = started(result(future))
                local kept = reply_of(decider():call("bee.approvals.binding:grant", {operation = "list", workspace_id = workspace}))
                lacks(assert(json.encode(kept)), MARKER, "the grant")
                local read = peer("read", {approval_id = row.approval_id})
                lacks(read, MARKER, "a peer's read of the decided request")
                local ring = reply_of(funcs.new():with_actor(assert(security.new_actor("window-trust-shell")))
                    :with_scope(scope_of({"bee.shell:diagnostics"})):call("bee.diagnostics:recent", {}))
                lacks(assert(json.encode(ring)), MARKER, "the diagnostics ring")
                local seen = 0
                while true do
                    local event = channel.select({announced:channel():case_receive(), default = true})
                    if event.default then break end
                    seen = seen + 1
                    lacks(assert(json.encode(event.value)), MARKER, "an announcement")
                end
                announced:close()
                test.is_true(seen > 0)
                test.not_nil(asked_row)
                stop(session)
                stop(parent)
            end)
        end)
        test.it("lets a hive peer see a folder trust question that holds no file content", function()
            with_host(function()
                local profile = save_profile()
                local path = folder("shared")
                local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                local future = open(person(), profile, path)
                local row = answer(subscription, "denied", future, function()
                    local snapshot = peer("feed_snapshot", {workspace_id = workspace, limit = 64})
                    test.contains(snapshot, tostring(pending()[1].approval_id))
                end)
                subscription:close()
                test.eq(row.policy, "configuration-setup")
                result(future)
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
                    local path, absolute = folder(driver)
                    local configured = driver == "codex" and ".codex/config.toml" or ".claude/settings.json"
                    write(absolute .. "/" .. configured, "\n")
                    local subscription = assert(events.subscribe("bee.attention", "approval.requested"))
                    local future = open(person(), profile, path, "bee.driver." .. driver .. ".profiles:default_window")
                    local row = answer(subscription, "denied", future)
                    subscription:close()
                    test.contains(tostring(object(row.prompt).text), " for " .. driver .. " · ")
                    test.eq((shown(object(object(row.proposal).payload))).path, configured)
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

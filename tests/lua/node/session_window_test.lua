-- MIT. Authoritative session-to-desktop workspace enforcement at the node
-- owner: real managed-actor Agents window visibility and --session routing,
-- mismatch denial before opening with clear remedy, idempotency, existing
-- session window reuse/surfacing, stale desktop/window moves, terminal
-- presentation attachment, and preserved remote Hive workspace allowances.
local test = require("test")
local json = require("json")
local system = require("system")
local uuid = require("uuid")
local channel = require("channel")
local time = require("time")
local sql = require("sql")
local registry = require("registry")
local process = require("process")
local tty = require("tty")
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local client = require("client")
local desktops = require("desktops")
local harness = require("harness")
local thread_harness = require("thread_harness")
local sessions = require("stock_session")
local external = require("external")
local context = require("context")
local workspace_remote = require("workspace_remote")

type Object = {[string]: unknown}
type Session = {url: string, token: string, thread_id: string}

local AGENTS = "bee.harness.app:app"
local INBOX = "bee.approvals.inbox.app:app"
local REMOTE_APP = "bee.gateway.app:app"

local function node(): string return assert(system.node.id()) end

local function node_call(op: string, args: Object): Object
    local value, err = client.call(node(), op, args)
    if not value then error(op .. ": " .. tostring(err)) end
    return value
end

local function home_workspace(): string
    return tostring(assert(bounds.id(node_call("list", {}).home)))
end

local function refusal(answer: Object): string
    local result = bounds.object(answer.result)
    if result and result.isError == true then return tostring(json.encode(result.structuredContent)) end
    local fault = bounds.object(answer.error)
    return fault and tostring(fault.message) or tostring(json.encode(answer))
end

local function running_count(): integer
    return #assert(bounds.array(node_call("list", {}).running, 4096))
end

local function running_window(id: string): Object?
    for _, raw in ipairs(assert(bounds.array(node_call("list", {}).running, 4096))) do
        local item = assert(bounds.object(raw))
        if item.id == id then return item end
    end
    return nil
end

local function wait_closed(id: string)
    local deadline = time.after("10s")
    while running_window(id) ~= nil do
        local selected = channel.select({time.after("50ms"):case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "window " .. id .. " did not close")
    end
end

local function close_desktops(ids: {string})
    local skip: {[string]: boolean} = {}
    for _, id in ipairs(ids) do skip[id] = true end
    local keeper: string? = nil
    for _, raw in ipairs(assert(bounds.array(node_call("list", {}).desktops, 4096))) do
        local id = tostring(assert(bounds.object(raw)).id)
        if not skip[id] then keeper = id; break end
    end
    node_call("watch", {desktop = keeper})
    for _, id in ipairs(ids) do assert(desktops.close(id)) end
    node_call("leave", {})
end

local function approve_workspace(workspace: string, session: Session, key: string)
    local requested = sessions.structured(sessions.tool_call(session, "session", {operation = "request_access",
        idempotency_key = key, traits = {"bee.node:workspace"}, reason = "Arrange desktops and windows"}))
    harness.approve(workspace, requested.approval_id)
    test.eq(sessions.structured(sessions.tool_call(session, "session", {operation = "access_status",
        approval_id = requested.approval_id})).status, "granted")
end

-- await_screen waits until viewport shows every needle and omits absent.
local function await_screen(viewport: tty.Viewport, needles: {string}, absent: string?): string
    local updates = assert(viewport:updates())
    local deadline = time.after("15s")
    while true do
        local snapshot = viewport:snapshot()
        local shown = snapshot and tty.text.plain(table.concat(snapshot.rows, "\n")) or ""
        local flat = shown:gsub("%s+", " ")
        local ok = absent == nil or flat:find(absent, 1, true) == nil
        if ok then
            for _, needle in ipairs(needles) do
                if not flat:find(needle, 1, true) then ok = false; break end
            end
        end
        if ok then return flat end
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "viewport did not show expected session text:\n" .. shown)
    end
end

local function await_title(id: string, expected: string): string
    local deadline = time.after("10s")
    while true do
        local item = running_window(id)
        if item and type(item.title) == "string" and item.title:find(expected, 1, true) ~= nil then return item.title end
        local selected = channel.select({time.after("50ms"):case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "window " .. id .. " title stayed " .. tostring(item and item.title))
    end
end

local function next_attention(events: channel.Channel<process.Message>, id: string): Object
    local deadline = time.after("10s")
    while true do
        local selected = channel.select({events:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "did not receive attention event for " .. id)
        local data = bounds.object(selected.value:payload():data())
        if data and data.kind == "attention" and data.id == id then return data end
    end
end

local function create_session(workspace: string, title: string, input: string?, route: Object?): string
    local journal = thread_harness.session_owner(workspace)
    local created = thread_harness.value(journal:call("session_create", {
        operation_key = "sw-create-" .. tostring(uuid.v7()), title = title, route = route or {}}))
    local ref = tostring(assert(created.session))
    if input ~= nil then
        thread_harness.value(journal:call("work_send", {
            session = ref, input = input, operation_key = "sw-send-" .. tostring(uuid.v7())}))
    end
    return ref
end

local function inbox_call(target_ws: string, method: string, request: Object): Object
    local actor = assert(security.new_actor("bee.application:" .. target_ws .. ":needs-you",
        {workspace_id = target_ws, definition_id = INBOX}))
    local raw, err = funcs.new():with_actor(actor):call("bee.approvals.binding:" .. method, request)
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end

local function supervisor_pending(target_ws: string, subject: string, binding_id: string): Object
    local actor = assert(security.new_actor(workspace_remote.SUPERVISOR))
    local raw, err = funcs.new():with_actor(actor):call("bee.approvals.binding:list", {
        workspace_id = target_ws, policy = workspace_remote.POLICY, ref = workspace_remote.REF,
        states = {"pending"}, live_pending = true,
        payload_match = {subject = subject, target_workspace = target_ws, binding_id = binding_id}, limit = 8})
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    assert(reply.ok == true, assert(json.encode(reply)))
    local rows = assert(bounds.array(assert(bounds.object(reply.value)).requests, 8))
    assert(#rows == 1, "expected 1 pending workspace request, got " .. tostring(#rows))
    return assert(bounds.object(rows[1]))
end

local function revoke_workspace_grants(target_ws: string, subject: string)
    local reply = inbox_call(target_ws, "grant", {operation = "list", workspace_id = target_ws})
    assert(reply.ok == true, assert(json.encode(reply)))
    for _, raw in ipairs(assert(bounds.array(assert(bounds.object(reply.value)).grants, 64))) do
        local grant = assert(bounds.object(raw))
        local meta = bounds.object(grant.metadata)
        if grant.domain == "approval_window" and grant.state == "active" and meta and meta.policy == workspace_remote.POLICY then
            local view_reply = inbox_call(target_ws, "read", {approval_id = grant.approval_id})
            local payload = assert(bounds.object(assert(bounds.object(assert(bounds.object(view_reply.value)).proposal)).payload))
            if payload.subject == subject then
                assert(inbox_call(target_ws, "grant", {operation = "revoke", workspace_id = target_ws,
                    grant_id = grant.grant_id, expected_revision = grant.revision}).ok == true)
            end
        end
    end
end

local function remote_executor(subject: string, source_ws: string, binding_id: string): funcs.Executor
    local actor = assert(security.new_actor(subject, {workspace_id = source_ws}))
    local attributed = assert(context.bind({}, {binding_id = binding_id, thread_id = "thread-" .. binding_id,
        subject = subject, action_id = "action-" .. binding_id, attempt_id = "attempt-" .. binding_id,
        workspace_id = source_ws}))
    local scope = assert(security.new_scope({assert(security.policy("bee.node.security:workspace_remote_outbound"))}))
    return funcs.new():with_actor(actor):with_scope(scope):with_context(attributed)
end

local function hive_workspace_call(executor: funcs.Executor, target_node: string, operation: string, args: Object?, target_ws: string?): Object
    local payload: Object = {}
    for k, v in pairs(args or {}) do payload[k] = v end
    local key: string? = nil
    if operation ~= "list" then
        key = tostring(uuid.v7())
        payload.operation_key = key
    end
    local request: Object = {node = target_node, application = REMOTE_APP, service = workspace_remote.SERVICE,
        operation = operation, arguments = payload}
    if target_ws ~= nil then request.workspace_id = target_ws end
    if key ~= nil then request.idempotency_key = key end
    local raw, err = executor:call("bee.hive.binding:call", request)
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end

local function with_real_sessions_owner(body: () -> ())
    local originals: {registry.Entry} = {}
    local changes = assert(registry.snapshot()):changes()
    for _, ref in ipairs({"bee.tests.threads.sessions:fake_owner", "bee.tests.threads.sessions:fake_catalog_owner",
        "bee.threads.sessions.binding:owner_binding", "bee.threads.sessions.binding:catalog_binding"}) do
        local entry = assert(registry.get(ref))
        originals[#originals + 1] = assert(registry.get(ref))
        local data = assert(bounds.object(entry.data))
        for _, contract in ipairs(assert(bounds.array(data.contracts, 4))) do
            assert(bounds.object(contract)).default = ref:find("bee.threads", 1, true) ~= nil
        end
        changes:update(entry)
    end
    assert(changes:apply())
    local ok, failure = pcall(body)
    local restore = assert(registry.snapshot()):changes()
    for _, entry in ipairs(originals) do restore:update(entry) end
    assert(restore:apply())
    if not ok then error(tostring(failure)) end
end

local function define_tests()
    test.describe("session window authoritative workspace check and routing", function()
        test.it("rejects cross-workspace and wrong-node opens before spawning, proves real managed-actor routing, idempotency, reuse/surfacing, and stale moves", function()
            with_real_sessions_owner(function()
            local here = node()
            local home_ws = home_workspace()
            local other_ws = harness.isolated("sw-other")

            -- Open a managed agent in home_ws first (starting the gateway listener) and grant bee.node:workspace.
            local second_agent = sessions.open(home_ws, "sw-second-agent")
            approve_workspace(home_ws, second_agent, "sw-second-workspace")

            -- Pair an external MCP client in home_ws and grant bee.node:workspace.
            local paired = harness.value(external.request({name = "Session Window CLI", workspace_id = home_ws, caller = "sw-cli"}))
            harness.approve(home_ws, paired.approval_id)
            local client_id = assert(bounds.id(paired.client_id))
            local issued = harness.value(external.complete(client_id, "sw-cli"))
            local outside: Session = {
                url = "http://" .. assert(bounds.text(issued.endpoint, 256)) .. "/mcp/" .. assert(bounds.id(issued.action_id)),
                token = assert(bounds.text(issued.token, 128)),
                thread_id = assert(bounds.id(issued.thread_id)),
            }
            approve_workspace(home_ws, outside, "sw-outside-workspace")

            -- Real durable session in home_ws with distinctive title and turn text.
            local title = "Home Audit Session"
            local prompt_text = "Verify targeted session routing 9182"
            local home_session = create_session(home_ws, title, prompt_text)

            local function tool(args: Object): Object
                return sessions.structured(sessions.tool_call(outside, "workspace", args))
            end

            local home_desk_1 = tostring(tool({operation = "desktop_create", title = "Home 1", workspace = home_ws, key = "sw-home-1"}).desktop)
            local home_desk_2 = tostring(tool({operation = "desktop_create", title = "Home 2", workspace = home_ws, key = "sw-home-2"}).desktop)
            local other_desk = tostring(tool({operation = "desktop_create", title = "Other", workspace = other_ws, key = "sw-other-1"}).desktop)

            local windows_to_close: {string} = {}
            local ok, failure = pcall(function()
                -- 1. Mismatch denial BEFORE opening with clear remedy (different workspace desktop).
                local before = running_count()
                local mismatch = refusal(sessions.tool_call(outside, "workspace", {
                    operation = "window_open", desktop = other_desk, session = home_session, key = "sw-mismatch"}))
                test.contains(mismatch, "DENIED")
                test.contains(mismatch, home_ws)
                test.contains(mismatch, other_ws)
                test.contains(mismatch, "desktop_workspace")
                test.eq(running_count(), before, "mismatched window_open spawned a window")

                -- Wrong-node session ref is denied before opening with clear remedy.
                local wrong_node = refusal(sessions.tool_call(outside, "workspace", {
                    operation = "window_open", desktop = home_desk_1, session = "bs:other-bee:" .. home_ws .. ":remote", key = "sw-wrong-node"}))
                test.contains(wrong_node, "DENIED")
                test.contains(wrong_node, "other-bee")
                test.eq(running_count(), before, "wrong-node window_open spawned a window")

                -- Direct node owner call is also authoritatively denied (cannot bypass workspace.lua).
                local direct_val, direct_err = client.call(here, "open", {
                    app = AGENTS, desktop = other_desk, args = {arguments = {"--session", home_session}}})
                test.is_nil(direct_val)
                test.contains(tostring(direct_err), home_ws)
                test.contains(tostring(direct_err), other_ws)
                test.eq(running_count(), before, "direct mismatched owner open spawned a window")

                -- 2. Same-workspace window_open: verify actual managed actor, real --session routing, and rendered screen.
                local opened = tool({operation = "window_open", desktop = home_desk_1, session = home_session, key = "sw-home-win"})
                test.eq(opened.existing, false)
                test.eq(opened.app, AGENTS)
                test.eq(opened.desktop, home_desk_1)
                local win_id = tostring(opened.window)
                windows_to_close[#windows_to_close + 1] = win_id
                test.eq(running_count(), before + 1)

                -- Attested managed application actor lives in home_ws.
                local db = assert(sql.get("bee:db"))
                local alias_rows = assert(db:query("SELECT active, definition_id FROM bee_thread_app_alias WHERE instance = ?",
                    {"bee.application:" .. home_ws .. ":" .. win_id}))
                db:release()
                test.eq(#alias_rows, 1)
                test.eq(alias_rows[1].active, 1)
                test.eq(alias_rows[1].definition_id, AGENTS)

                -- Real viewport proves the Agents app actually routed --session into the session view (NOT "0 sessions").
                local viewport = assert(tty.attach(tostring(node_call("attach", {id = win_id}).ref)))
                local ok_view, view_err = pcall(function()
                    assert(viewport:resize(120, 30))
                    local rendered = await_screen(viewport, {title, prompt_text}, "0 sessions")
                    test.contains(rendered, title)
                    test.contains(rendered, prompt_text)
                end)
                viewport:close()
                assert(ok_view, tostring(view_err))
                local live_title = await_title(win_id, title)
                test.neq(live_title, "Agents")
                test.contains(live_title, prompt_text)

                -- 3. Idempotency: repeating the same key returns existing=true and spawns no second window.
                local again = tool({operation = "window_open", desktop = home_desk_1, session = home_session, key = "sw-home-win"})
                test.eq(again.window, win_id)
                test.eq(again.existing, true)
                test.eq(running_count(), before + 1)

                -- 4. Reuse & surface: a different key or second agent reuses the live session window, surfaces it, and preserves ownership.
                local events = assert(process.listen(client.EVENTS, {message = true}))
                node_call("watch", {desktop = home_desk_1})
                local ok_surf, surf_err = pcall(function()
                    local reused = tool({operation = "window_open", desktop = home_desk_1, session = home_session, key = "sw-second-key"})
                    test.eq(reused.window, win_id)
                    test.eq(reused.existing, true)
                    test.eq(running_count(), before + 1)
                    local attn = next_attention(events, win_id)
                    test.is_nil(attn.focus, "agent window reuse should surface without stealing keyboard focus")

                    local by_other = sessions.structured(sessions.tool_call(second_agent, "workspace", {
                        operation = "window_open", desktop = home_desk_1, session = home_session, key = "sw-other-agent-key"}))
                    test.eq(by_other.window, win_id)
                    test.eq(by_other.existing, true)
                    test.eq(running_count(), before + 1)
                    next_attention(events, win_id)

                    -- Ownership stays with outside; second_agent sees yours=false and cannot close it.
                    local listed_other = sessions.structured(sessions.tool_call(second_agent, "workspace", {operation = "list"}))
                    local found_other: Object? = nil
                    for _, raw in ipairs(assert(bounds.array(listed_other.windows, 4096))) do
                        local item = assert(bounds.object(raw))
                        if item.id == win_id then found_other = item end
                    end
                    test.not_nil(found_other)
                    test.eq(assert(found_other).yours, false)
                    test.eq(assert(found_other).session, home_session)
                    local close_denied = refusal(sessions.tool_call(second_agent, "workspace", {operation = "window_close", window = win_id}))
                    test.contains(close_denied, "was not opened by this agent")
                    test.not_nil(running_window(win_id))
                end)
                node_call("leave", {})
                process.unlisten(events)
                assert(ok_surf, tostring(surf_err))

                -- 5. Same-workspace window_move succeeds; cross-workspace window_move is denied.
                local moved = tool({operation = "window_move", window = win_id, desktop = home_desk_2})
                test.eq(moved.window, win_id)
                test.eq(moved.desktop, home_desk_2)

                local bad_move = refusal(sessions.tool_call(outside, "workspace", {
                    operation = "window_move", window = win_id, desktop = other_desk}))
                test.contains(bad_move, "DENIED")
                test.contains(bad_move, home_ws)
                test.contains(bad_move, other_ws)
                test.eq(assert(running_window(win_id)).desktop, home_desk_2)

                -- 6. Stale move: switch home_desk_1 to other_ws; both window_open (new & retried key) and window_move onto it are denied.
                test.eq(tool({operation = "desktop_workspace", desktop = home_desk_1, workspace = other_ws}).workspace, other_ws)

                local stale_new = refusal(sessions.tool_call(outside, "workspace", {
                    operation = "window_open", desktop = home_desk_1, session = home_session, key = "sw-stale-new"}))
                test.contains(stale_new, "DENIED")
                test.contains(stale_new, other_ws)

                local stale_retry = refusal(sessions.tool_call(outside, "workspace", {
                    operation = "window_open", desktop = home_desk_1, session = home_session, key = "sw-home-win"}))
                test.contains(stale_retry, "DENIED")
                test.contains(stale_retry, other_ws)

                local stale_move = refusal(sessions.tool_call(outside, "workspace", {
                    operation = "window_move", window = win_id, desktop = home_desk_1}))
                test.contains(stale_move, "DENIED")
                test.contains(stale_move, other_ws)
                test.eq(assert(running_window(win_id)).desktop, home_desk_2)

                -- Following the remedy (switching other_desk to home_ws) makes moving/opening on it succeed.
                test.eq(tool({operation = "desktop_workspace", desktop = other_desk, workspace = home_ws}).workspace, home_ws)
                test.eq(tool({operation = "window_move", window = win_id, desktop = other_desk}).desktop, other_desk)
                test.eq(assert(running_window(win_id)).desktop, other_desk)
            end)

            for _, id in ipairs(windows_to_close) do
                if running_window(id) then
                    node_call("close", {id = id, force = true})
                    wait_closed(id)
                end
            end
            harness.value(external.revoke(client_id, home_ws))
            close_desktops({home_desk_1, home_desk_2, other_desk})
            assert(ok, tostring(failure))
            end)
        end)

        test.it("mounts a retained terminal session without creating a window beforehand and reuses the single viewer on repeat open", function()
            with_real_sessions_owner(function()
            local home_ws = home_workspace()
            local agent = sessions.open(home_ws, "sw-term-agent")
            approve_workspace(home_ws, agent, "sw-term-workspace")
            local function tool(args: Object): Object
                return sessions.structured(sessions.tool_call(agent, "workspace", args))
            end

            local home_desk = tostring(tool({operation = "desktop_create", title = "Term Desk", workspace = home_ws, key = "sw-term-desk"}).desktop)
            local before = running_count()

            -- A hook-delivered session + its retained presentation owner opens NO node desktop window by itself.
            local term_session = create_session(home_ws, "Live Terminal Session", nil, {delivery = "hook", provider = "claude"})
            local owner_name = "bee.session.window/" .. term_session
            local requests = assert(process.listen("bee.session.window.request", {message = true}))
            local producer_ready = assert(process.listen("bee.test.producer_ready", {message = true}))
            assert(process.registry.register(owner_name))
            local content = assert(tty.viewport({width = 80, height = 24}))
            local producer = assert(process.with_options({terminal = assert(content:grant())}):spawn_monitored(
                "bee.tests.harness:presentation_producer", "bee:workers", tostring(process.pid())))
            assert(channel.select({producer_ready:case_receive(), time.after("10s"):case_receive()}).channel == producer_ready,
                "presentation producer did not start")
            process.unlisten(producer_ready)

            local attach_count = 0
            local stop_serving = channel.new(1)
            local win_id: string? = nil

            coroutine.spawn(function()
                while true do
                    local ev = channel.select({requests:case_receive(), stop_serving:case_receive()})
                    if not ev.ok or ev.channel == stop_serving then return end
                    local body = bounds.object(ev.value:payload():data())
                    local sender = tostring(ev.value:from())
                    if body and type(body.caller_token) == "string" then
                        if body.op == "attach" then
                            attach_count = attach_count + 1
                            local mount = assert(content:mount(sender, {observe = true, input = true, resize = true}))
                            process.send(sender, "bee.session.window.reply", {ok = true, caller_token = body.caller_token, value = {mount = mount}})
                            assert(process.send(producer, "bee.test.publish", {}))
                        elseif body.op == "detach" then
                            process.send(sender, "bee.session.window.reply", {ok = true, caller_token = body.caller_token, value = {}})
                        end
                    end
                end
            end)

            local ok, failure = pcall(function()
                -- Creating the session and registering its presentation owner created zero desktop windows.
                test.eq(running_count(), before)

                local opened = tool({operation = "window_open", desktop = home_desk, session = term_session, key = "sw-term-1"})
                test.eq(opened.existing, false)
                win_id = tostring(opened.window)
                test.eq(running_count(), before + 1)

                -- Attach to the real Agents window and confirm it actually mounted the presentation viewport.
                local viewport = assert(tty.attach(tostring(node_call("attach", {id = win_id}).ref)))
                local ok_view, view_err = pcall(function()
                    assert(viewport:resize(100, 24))
                    await_screen(viewport, {"retained prior terminal content"}, "0 sessions")
                end)
                viewport:close()
                assert(ok_view, tostring(view_err))
                test.eq(attach_count, 1)

                -- Opening the same terminal session under a different key reuses the live window instead of spawning a second unattachable window.
                local second = tool({operation = "window_open", desktop = home_desk, session = term_session, key = "sw-term-2"})
                test.eq(second.window, win_id)
                test.eq(second.existing, true)
                test.eq(running_count(), before + 1)
                test.eq(attach_count, 1)
            end)

            if win_id and running_window(win_id) then
                node_call("close", {id = win_id, force = true})
                wait_closed(win_id)
            end
            stop_serving:send(true)
            process.cancel(producer)
            content:close()
            process.registry.unregister(owner_name, process.registry.LOCAL)
            process.unlisten(requests)
            close_desktops({home_desk})
            assert(ok, tostring(failure))
            end)
        end)

        test.it("preserves remote Hive workspace allowances and denies mismatched sessions without widening owner scopes", function()
            with_real_sessions_owner(function()
            local here = node()
            local target_ws = harness.isolated("sw-rem-target")
            local other_ws = harness.isolated("sw-rem-other")
            local source_ws = harness.isolated("sw-rem-src")
            local subject = "bs:" .. here .. ":" .. source_ws .. ":sw-rem-" .. tostring(uuid.v7()):sub(1, 8)
            local binding_id = "bind-sw-" .. tostring(uuid.v7()):sub(1, 8)
            local exec = remote_executor(subject, source_ws, binding_id)

            local target_title = "Remote Target Session"
            local target_input = "Remote targeted routing 4421"
            local target_session = create_session(target_ws, target_title, target_input)
            local other_session = create_session(other_ws, "Other Workspace Session", "Hidden")

            -- Approve narrow "desktops" scope for target_ws only.
            test.eq(hive_workspace_call(exec, here, "desktop_create",
                {title = "Seed", workspace = target_ws, key = "sw-rem-seed"}, target_ws).ok, false)
            local pending = supervisor_pending(target_ws, subject, binding_id)
            test.eq(inbox_call(target_ws, "decide", {
                approval_id = pending.approval_id, expected_revision = pending.revision,
                proposal_digest = pending.proposal_digest, decision = "approved", window_ttl_ms = 3600000}).ok, true)

            local desk_reply = hive_workspace_call(exec, here, "desktop_create",
                {title = "Remote Desk", workspace = target_ws, key = "sw-rem-desk"}, target_ws)
            test.eq(desk_reply.ok, true, assert(json.encode(desk_reply)))
            local target_desk = tostring(assert(bounds.object(assert(bounds.object(desk_reply.value)).value)).desktop)

            local win_id: string? = nil
            local ok, failure = pcall(function()
                local before = running_count()

                -- Cross-workspace and wrong-node sessions are denied at the node owner without opening any window.
                for _, bad_session in ipairs({other_session, "bs:other-node:" .. target_ws .. ":wrong"}) do
                    local res = hive_workspace_call(exec, here, "window_open",
                        {desktop = target_desk, session = bad_session, key = "sw-rem-bad"}, target_ws)
                    test.eq(res.ok, true, assert(json.encode(res)))
                    local inner = assert(bounds.object(res.value))
                    test.eq(inner.ok, false)
                    test.eq(assert(bounds.object(inner.error)).code, "DENIED")
                    test.contains(tostring(assert(bounds.object(inner.error)).message), "outside the authorized workspace")
                end
                test.eq(running_count(), before)

                -- Same-workspace session opens and renders its actual session view under target_ws's managed actor.
                local opened = hive_workspace_call(exec, here, "window_open",
                    {desktop = target_desk, session = target_session, key = "sw-rem-win"}, target_ws)
                test.eq(opened.ok, true, assert(json.encode(opened)))
                local open_inner = assert(bounds.object(opened.value))
                test.eq(open_inner.ok, true, assert(json.encode(open_inner)))
                local open_val = assert(bounds.object(open_inner.value))
                test.eq(open_val.existing, false)
                win_id = tostring(open_val.window)

                local viewport = assert(tty.attach(tostring(node_call("attach", {id = win_id}).ref)))
                local ok_view, view_err = pcall(function()
                    assert(viewport:resize(120, 30))
                    await_screen(viewport, {target_title, target_input}, "0 sessions")
                end)
                viewport:close()
                assert(ok_view, tostring(view_err))

                -- Reopening with another key reuses the same window in target_ws.
                local reused = hive_workspace_call(exec, here, "window_open",
                    {desktop = target_desk, session = target_session, key = "sw-rem-win-2"}, target_ws)
                test.eq(reused.ok, true)
                local reuse_val = assert(bounds.object(assert(bounds.object(reused.value)).value))
                test.eq(reuse_val.window, win_id)
                test.eq(reuse_val.existing, true)
                test.eq(running_count(), before + 1)

                -- Confirm owner_service did not widen its security policies.
                local owner_service = assert(registry.get("bee.node.service:owner_service"))
                local sec = assert(bounds.object(assert(bounds.object(assert(bounds.object(owner_service.data)).lifecycle)).security))
                for _, policy in ipairs(assert(bounds.array(sec.policies, 32))) do
                    local pid = tostring(policy)
                    test.is_nil(pid:find("threads.sessions", 1, true), "owner policy unexpectedly widened: " .. pid)
                end
            end)

            if win_id and running_window(win_id) then
                node_call("close", {id = win_id, force = true})
                wait_closed(win_id)
            end
            revoke_workspace_grants(target_ws, subject)
            close_desktops({target_desk})
            assert(ok, tostring(failure))
            end)
        end)
    end)
end

return test.run_cases(define_tests)

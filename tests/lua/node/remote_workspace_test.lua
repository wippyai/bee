-- MIT. Remote workspace authorization, target-owner Needs you review, narrow
-- scopes, durable replay and revocation fencing, actor and node isolation,
-- privileged argument guards, and pre-dispatch unknown/ambiguous node refusal.
local test = require("test")
local json = require("json")
local system = require("system")
local uuid = require("uuid")
local channel = require("channel")
local time = require("time")
local sql = require("sql")
local registry = require("registry")
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local client = require("client")
local application = require("application")
local desktops = require("desktops")
local harness = require("harness")
local sessions = require("stock_session")
local context = require("context")
local workspace_core = require("workspace_core")
local workspace_remote = require("workspace_remote")

type Object = {[string]: unknown}
type Session = {url: string, token: string, thread_id: string}

local PROBE = "bee.tests.node:probe_app"
local AGENTS = "bee.harness.app:app"
local TERMINAL = "bee.apps.terminal.app:app"
local UNADMITTED = "bee.tests.node:tools_app"
local INBOX = "bee.approvals.inbox.app:app"
local REMOTE_APP = "bee.gateway.app:app"

local function node(): string
    return assert(system.node.id())
end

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

local function running(id: string): boolean
    for _, raw in ipairs(assert(bounds.array(node_call("list", {}).running, 4096))) do
        if assert(bounds.object(raw)).id == id then return true end
    end
    return false
end

local function wait_closed(id: string)
    local deadline = time.after("10s")
    while running(id) do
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

local function approve_local_workspace(workspace: string, session: Session, key: string)
    local requested = sessions.structured(sessions.tool_call(session, "session", {operation = "request_access",
        idempotency_key = key, traits = {"bee.node:workspace"}, reason = "Arrange workspaces"}))
    harness.approve(workspace, requested.approval_id)
    test.eq(sessions.structured(sessions.tool_call(session, "session", {operation = "access_status",
        approval_id = requested.approval_id})).status, "granted")
end

-- supervisor_approvals calls the approvals binding as bee.hive.supervisor (requester-only).
local function supervisor_approvals(method: string, request: Object): Object
    local actor = assert(security.new_actor(workspace_remote.SUPERVISOR))
    local raw, err = funcs.new():with_actor(actor):call("bee.approvals.binding:" .. method, request)
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    assert(reply.ok == true, assert(json.encode(reply)))
    return assert(bounds.object(reply.value))
end

local function inbox_actor(target_ws: string): security.Actor
    return assert(security.new_actor("bee.application:" .. target_ws .. ":needs-you",
        {workspace_id = target_ws, definition_id = INBOX}))
end

local function inbox_call(target_ws: string, method: string, request: Object): Object
    local raw, err = funcs.new():with_actor(inbox_actor(target_ws)):call("bee.approvals.binding:" .. method, request)
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end

local function pending_permissions(target_ws: string, subject: string, binding_id: string?): {Object}
    local match: Object = {subject = subject, target_workspace = target_ws}
    if binding_id ~= nil then match.binding_id = binding_id end
    local listed = supervisor_approvals("list", {workspace_id = target_ws, policy = workspace_remote.POLICY,
        ref = workspace_remote.REF, states = {"pending"}, live_pending = true, payload_match = match, limit = 64})
    local found: {Object} = {}
    for _, raw in ipairs(assert(bounds.array(listed.requests, 64))) do
        local view = assert(bounds.object(raw))
        if view.request_kind == "permission" and view.state == "pending" then
            found[#found + 1] = view
        end
    end
    return found
end

local function decide_permission(target_ws: string, view: Object, decision: string, window_ttl_ms: integer?, window_permanent: boolean?): Object
    local request: Object = {approval_id = view.approval_id, expected_revision = view.revision,
        proposal_digest = view.proposal_digest, decision = decision}
    if window_ttl_ms ~= nil then request.window_ttl_ms = window_ttl_ms end
    if window_permanent ~= nil then request.window_permanent = window_permanent end
    return inbox_call(target_ws, "decide", request)
end

local function revoke_workspace_grants(target_ws: string, subject: string, binding_id: string?): integer
    local revoked = 0
    local after: string? = nil
    while true do
        local req: Object = {operation = "list", workspace_id = target_ws}
        if after ~= nil then req.after_id = after end
        local reply = inbox_call(target_ws, "grant", req)
        assert(reply.ok == true, assert(json.encode(reply)))
        local listed = assert(bounds.object(reply.value))
        for _, raw in ipairs(assert(bounds.array(listed.grants, 64))) do
            local grant = assert(bounds.object(raw))
            local meta = bounds.object(grant.metadata)
            if grant.domain == "approval_window" and grant.state == "active" and meta and meta.policy == workspace_remote.POLICY then
                local view_reply = inbox_call(target_ws, "read", {approval_id = grant.approval_id})
                assert(view_reply.ok == true, assert(json.encode(view_reply)))
                local view = assert(bounds.object(view_reply.value))
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.subject == subject and (binding_id == nil or payload.binding_id == binding_id) then
                    local revoked_reply = inbox_call(target_ws, "grant", {operation = "revoke", workspace_id = target_ws,
                        grant_id = grant.grant_id, expected_revision = grant.revision})
                    assert(revoked_reply.ok == true, assert(json.encode(revoked_reply)))
                    revoked = revoked + 1
                end
            end
        end
        if listed.more ~= true then break end
        after = tostring(listed.next_id)
    end
    return revoked
end

-- remote_executor builds an authenticated gateway-bound caller that invokes
-- bee.hive.binding:call targeting the node's live Hive supervisor.
local function remote_executor(subject: string, source_ws: string, binding_id: string): funcs.Executor
    local actor = assert(security.new_actor(subject, {workspace_id = source_ws}))
    local attributed = assert(context.bind({}, {binding_id = binding_id, thread_id = "thread-" .. binding_id,
        subject = subject, action_id = "action-" .. binding_id, attempt_id = "attempt-" .. binding_id,
        workspace_id = source_ws}))
    local scope = assert(security.new_scope({assert(security.policy("bee.node.security:workspace_remote_outbound"))}))
    return funcs.new():with_actor(actor):with_scope(scope):with_context(attributed)
end

local function hive_workspace_call(executor: funcs.Executor, target_node: string, operation: string, args: Object?,
    target_ws: string?, op_key: string?): Object
    local payload: Object = {}
    for k, v in pairs(args or {}) do payload[k] = v end
    local key = op_key
    if operation ~= "list" and key == nil then key = tostring(uuid.v7()) end
    if key ~= nil and payload.operation_key == nil then payload.operation_key = key end
    local request: Object = {node = target_node, application = REMOTE_APP, service = workspace_remote.SERVICE,
        operation = operation, arguments = payload}
    if target_ws ~= nil then request.workspace_id = target_ws end
    if key ~= nil then request.idempotency_key = key end
    local raw, err = executor:call("bee.hive.binding:call", request)
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end

local function supervisor_authorize(request: Object, caller_pid: string): (boolean, string?)
    local raw, err = funcs.new():with_actor(assert(security.new_actor("bee.hive.supervisor"))):call(
        "bee.tests.node:workspace_authorize_probe", {request = request, caller = caller_pid})
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    return reply.ok == true, type(reply.error) == "string" and reply.error or nil
end

local function cleanup_pending(target_ws: string)
    local db = assert(sql.get("bee:db"))
    local rows = assert(db:query("SELECT approval_id, requester_id, workspace_id FROM bee_approval_requests WHERE state = 'pending' AND policy = ?", {workspace_remote.POLICY}))
    db:release()
    for _, row in ipairs(rows) do
        local ws = tostring(row.workspace_id)
        local owner = funcs.new():with_actor(assert(security.new_actor(tostring(row.requester_id), {workspace_id = ws})))
        local read = bounds.object(owner:call("bee.approvals.binding:read", {approval_id = row.approval_id}))
        local pending = read and read.ok == true and bounds.object(read.value) or nil
        if pending and pending.state == "pending" then
            owner:call("bee.approvals.binding:withdraw", {approval_id = row.approval_id, expected_revision = pending.revision,
                proposal_digest = pending.proposal_digest, reviewed_digest = pending.reviewed_digest})
        end
    end
    local listed_reply = inbox_call(target_ws, "grant", {operation = "list", workspace_id = target_ws})
    local listed = listed_reply.ok == true and bounds.object(listed_reply.value) or nil
    for _, raw in ipairs(listed and bounds.array(listed.grants, 64) or {}) do
        local grant = bounds.object(raw)
        local meta = grant and bounds.object(grant.metadata)
        if grant and grant.domain == "approval_window" and grant.state == "active" and meta and meta.policy == workspace_remote.POLICY then
            inbox_call(target_ws, "grant", {operation = "revoke", workspace_id = target_ws, grant_id = grant.grant_id, expected_revision = grant.revision})
        end
    end
end

local function define_tests()
    test.describe("remote workspace authorization and execution", function()
        test.after_all(function()
            cleanup_pending(home_workspace())
        end)

        test.it("rejects unknown, display-only and ambiguous nodes before dispatch", function()
            local workspace = harness.isolated("rw-nodes")
            local session = sessions.open(workspace, "rw-nodes-agent")
            approve_local_workspace(workspace, session, "rw-nodes-trait")

            -- Unknown node is rejected before dispatch.
            local unknown = refusal(sessions.tool_call(session, "workspace", {operation = "list", node = "ghost-bee"}))
            test.contains(unknown, "NOT_FOUND")
            test.contains(unknown, "unknown Bee machine")

            -- Display clients and ambiguous machine names are rejected before dispatch.
            local MEMBERS_ID = "bee.tests.node:remote_members_fixture"
            local changes = assert(registry.snapshot()):changes()
            changes:create({id = MEMBERS_ID, kind = "registry.entry", meta = {type = "test_support"}, data = {members = {
                {id = node(), meta = {["bee.machine"] = "m-local", ["bee.machine_name"] = "Local"}},
                {id = "known-remote-1", meta = {["bee.machine"] = "m-remote", ["bee.machine_name"] = "Remote"}},
                {id = "display-client-1", meta = {["bee.role"] = "client", ["bee.machine"] = "m-disp", ["bee.machine_name"] = "Screen"}},
                {id = "dup-node-1", meta = {["bee.machine"] = "m-dup", ["bee.machine_name"] = "Studio"}},
                {id = "dup-node-2", meta = {["bee.machine"] = "m-dup", ["bee.machine_name"] = "Studio"}},
            }}})
            assert(changes:apply())
            local ok_cases, err_cases = pcall(function()
                local disp = refusal(sessions.tool_call(session, "workspace", {operation = "list", node = "display-client-1"}))
                test.contains(disp, "NOT_FOUND")
                test.contains(disp, "unknown Bee machine")

                local disp_name = refusal(sessions.tool_call(session, "workspace", {operation = "list", node = "Screen"}))
                test.contains(disp_name, "NOT_FOUND")

                local ambig_mcp = refusal(sessions.tool_call(session, "workspace", {operation = "list", node = "Studio"}))
                test.contains(ambig_mcp, "ambiguous")

                local resolved, ambig_core = workspace_core.resolve_target("Studio", node())
                test.is_nil(resolved)
                test.eq(assert(ambig_core and ambig_core.error).code, "INVALID")
                test.contains(assert(ambig_core and ambig_core.error).message, "ambiguous")

                -- Calling bee.node.binding:workspace under exact gateway_tool_workspace_policy validates args before dispatch
                -- and dispatches known remote machines through bee.hive.binding:call + workspace_origin for both managed and paired subjects.
                for _, subject in ipairs({"bs:" .. node() .. ":" .. workspace .. ":rw-dispatch", "bee.mcp:rw-dispatch-client"}) do
                    local actor = assert(security.new_actor(subject, {workspace_id = workspace}))
                    local attributed = assert(context.bind({}, {binding_id = "bind-dispatch", thread_id = "rw-remote-dispatch-thread",
                        subject = subject, action_id = "action-dispatch", attempt_id = "attempt-dispatch", workspace_id = workspace}))
                    local gw_scope = assert(security.new_scope({assert(security.policy("bee.security.gateway:gateway_tool_workspace_policy"))}))
                    local gw_exec = funcs.new():with_actor(actor):with_scope(gw_scope):with_context(attributed)

                    local bad_args_raw, bad_err = gw_exec:call("bee.node.binding:workspace", {
                        operation = "window_open", node = "Remote", desktop = "desk-1", key = "k-1",
                        app = TERMINAL, arguments = {"/bin/sh", "-c", "id"}})
                    test.is_nil(bad_err, tostring(bad_err))
                    local bad_reply = assert(bounds.object(bad_args_raw))
                    test.eq(bad_reply.ok, false)
                    test.eq(assert(bounds.object(bad_reply.error)).code, "INVALID")

                    local dispatched_raw, disp_err = gw_exec:call("bee.node.binding:workspace", {operation = "list", node = "Remote"})
                    test.is_nil(disp_err, tostring(disp_err))
                    local dispatched = assert(bounds.object(dispatched_raw))
                    test.eq(dispatched.ok, false)
                    test.eq(assert(bounds.object(dispatched.error)).code, "UNAVAILABLE", assert(json.encode(dispatched)))
                    local disp_msg = tostring(assert(bounds.object(dispatched.error)).message)
                    test.is_true(disp_msg:find("not part of a hive", 1, true) ~= nil
                        or disp_msg:find("no supervisor on node known-remote-1", 1, true) ~= nil, disp_msg)
                end
            end)
            local cleanup = assert(registry.snapshot()):changes()
            cleanup:delete(MEMBERS_ID)
            assert(cleanup:apply())
            assert(ok_cases, tostring(err_cases))
        end)

        test.it("denies without target grant, never grants via unrelated session consent, enforces narrow scopes and runs on target owner", function()
            local here = node()
            local target_ws = home_workspace()
            local source_ws, source_path = harness.isolated("rw-scopes")
            local subject = "bs:" .. here .. ":" .. source_ws .. ":rw-agent-" .. tostring(uuid.v7()):sub(1, 8)
            local binding_id = "bind-" .. tostring(uuid.v7()):sub(1, 8)
            local exec = remote_executor(subject, source_ws, binding_id)

            -- Unrelated session consent (full open scope under hive-session-agents) never grants workspace.
            local session_grant, sg_err = funcs.call("bee.threads.sessions.binding:allowance", {
                operation = "grant", peer = here, workspace_id = target_ws, scope = "open", duration_ms = 3600000})
            assert(not sg_err, tostring(sg_err))
            test.eq(assert(bounds.object(session_grant)).ok, true)

            local exposure = assert(security.policy("bee.security.hive:workspace_exposure"))
            local session_actor = assert(security.new_actor("bee.hive.member." .. here, {
                node = here, workspace_id = target_ws,
                session_operations = {"bee.node.binding:workspace_remote_list"},
                workspace_operations = {"bee.node.binding:workspace_remote_list"},
            }))
            test.is_true(exposure:evaluate(session_actor, "hive.expose.policy", "bee.node.binding:workspace_remote_list") ~= "allow")

            -- First call raises exactly one Needs you question on target and denies even list.
            local first = hive_workspace_call(exec, here, "list")
            test.eq(first.ok, false)
            test.eq(assert(bounds.object(first.error)).code, "DENIED")
            test.contains(tostring(assert(bounds.object(first.error)).message), "Needs you")

            local second = hive_workspace_call(exec, here, "list")
            test.eq(second.ok, false)
            local questions = pending_permissions(target_ws, subject)
            test.eq(#questions, 1)

            -- Verify clear review payload binds requester, source/target node and workspace, and narrow scope.
            local q = questions[1]
            local payload = assert(bounds.object(assert(bounds.object(q.proposal)).payload))
            test.eq(payload.source_node, here)
            test.eq(payload.source_workspace, source_ws)
            test.eq(payload.subject, subject)
            test.eq(payload.binding_id, binding_id)
            test.eq(payload.target_node, here)
            test.eq(payload.target_workspace, target_ws)
            test.eq(payload.scope, "list")
            local prompt_text = tostring(assert(bounds.object(q.prompt)).text)
            test.contains(prompt_text, source_ws)
            test.contains(prompt_text, target_ws)
            test.contains(prompt_text, subject)
            test.contains(prompt_text, binding_id)
            test.contains(prompt_text, "list")

            -- Supervisor with workspace_allowance_authority cannot decide or consume its own request.
            local self_scope = assert(security.new_scope({assert(security.policy("bee.node.security:workspace_allowance_authority"))}))
            local self_decide = assert(bounds.object(funcs.new():with_actor(assert(security.new_actor(workspace_remote.SUPERVISOR)))
                :with_scope(self_scope):call("bee.approvals.binding:decide", {approval_id = q.approval_id,
                    expected_revision = q.revision, proposal_digest = q.proposal_digest, decision = "approved", window_ttl_ms = 3600000})))
            test.eq(self_decide.ok, false)
            test.eq(assert(bounds.object(self_decide.error)).code, "DENIED")

            -- Grant narrow scope "list": list works, mutations are denied.
            test.eq(decide_permission(target_ws, q, "approved", 3600000).ok, true)
            local listed = hive_workspace_call(exec, here, "list")
            test.eq(listed.ok, true, assert(json.encode(listed)))
            local list_reply = assert(bounds.object(listed.value))
            test.eq(list_reply.ok, true)
            test.eq(assert(bounds.object(list_reply.value)).node, here)

            local desk_denied = hive_workspace_call(exec, here, "desktop_create", {title = "No", workspace = target_ws, key = "no-desk"})
            test.eq(desk_denied.ok, false)
            test.contains(tostring(assert(bounds.object(desk_denied.error)).message), "does not permit desktop_create")

            local folder_denied = hive_workspace_call(exec, here, "folder_add", {path = source_path .. "/no-folder"})
            test.eq(folder_denied.ok, false)
            test.contains(tostring(assert(bounds.object(folder_denied.error)).message), "does not permit folder_add")

            -- Revoke list grant and grant "desktops": desktops and own windows work, folder_add stays denied.
            test.eq(revoke_workspace_grants(target_ws, subject), 1)
            local ask_desk = hive_workspace_call(exec, here, "desktop_create", {title = "Desk", workspace = target_ws, key = "desk-scope"})
            test.eq(ask_desk.ok, false)
            local q2 = pending_permissions(target_ws, subject)[1]
            test.not_nil(q2)
            test.eq(assert(bounds.object(assert(bounds.object(q2.proposal)).payload)).scope, "desktops")
            test.contains(tostring(assert(bounds.object(q2.prompt)).text), "own windows")
            test.eq(decide_permission(target_ws, q2, "approved", 3600000).ok, true)

            local created = hive_workspace_call(exec, here, "desktop_create", {title = "Remote Desk", workspace = target_ws, key = "rw-desk-1"})
            test.eq(created.ok, true, assert(json.encode(created)))
            local desk_val = assert(bounds.object(assert(bounds.object(created.value)).value))
            local desk_id = tostring(desk_val.desktop)

            local renamed = hive_workspace_call(exec, here, "desktop_rename", {desktop = desk_id, title = "Renamed Desk"})
            test.eq(renamed.ok, true)
            test.eq(assert(bounds.object(assert(bounds.object(renamed.value)).value)).title, "Renamed Desk")

            local opened = hive_workspace_call(exec, here, "window_open", {desktop = desk_id, app = PROBE, key = "rw-win-1"})
            test.eq(opened.ok, true, assert(json.encode(opened)))
            local win_id = tostring(assert(bounds.object(assert(bounds.object(opened.value)).value)).window)

            local still_no_folder = hive_workspace_call(exec, here, "folder_add", {path = source_path .. "/still-no"})
            test.eq(still_no_folder.ok, false)
            test.contains(tostring(assert(bounds.object(still_no_folder.error)).message), "does not permit folder_add")

            -- Privileged application args and unadmitted apps are refused on target.
            for _, bad in ipairs({
                {desktop = desk_id, app = TERMINAL, arguments = {"/bin/sh", "-c", "id"}, key = "bad-term"},
                {desktop = desk_id, app = AGENTS, arguments = {"claude"}, key = "bad-agents"},
                {desktop = desk_id, app = INBOX, arguments = {"--approval", "x"}, key = "bad-inbox"},
                {desktop = desk_id, session = "bs:" .. here .. ":" .. target_ws .. ":s", arguments = {"--extra"}, key = "bad-sess"},
            }) do
                local bad_reply = hive_workspace_call(exec, here, "window_open", bad)
                test.eq(bad_reply.ok, true)
                local inner = assert(bounds.object(bad_reply.value))
                test.eq(inner.ok, false)
                test.eq(assert(bounds.object(inner.error)).code, "INVALID")
            end
            local unadmitted = hive_workspace_call(exec, here, "window_open", {desktop = desk_id, app = UNADMITTED, key = "bad-unadmitted"})
            test.eq(unadmitted.ok, true)
            test.eq(assert(bounds.object(unadmitted.value)).ok, false)
            test.contains(tostring(assert(bounds.object(assert(bounds.object(unadmitted.value)).error)).message), "no admission")

            -- Revoke desktops grant and grant "arrange": folder_add succeeds.
            test.eq(revoke_workspace_grants(target_ws, subject), 1)
            hive_workspace_call(exec, here, "folder_add", {path = source_path .. "/arranged-" .. tostring(uuid.v7())})
            local q3 = pending_permissions(target_ws, subject)[1]
            test.not_nil(q3)
            test.eq(assert(bounds.object(assert(bounds.object(q3.proposal)).payload)).scope, "arrange")
            test.contains(tostring(assert(bounds.object(q3.prompt)).text), "folder_add")
            test.eq(decide_permission(target_ws, q3, "approved", 3600000).ok, true)

            local added_path = source_path .. "/arranged-" .. tostring(uuid.v7())
            local added = hive_workspace_call(exec, here, "folder_add", {path = added_path, label = "Arranged"})
            test.eq(added.ok, true, assert(json.encode(added)))
            local added_ws = tostring(assert(bounds.object(assert(bounds.object(added.value)).value)).workspace)

            -- Registering a folder does NOT expand the grant to that new workspace.
            local cross_switch = hive_workspace_call(exec, here, "desktop_workspace", {desktop = desk_id, workspace = added_ws})
            test.eq(cross_switch.ok, true)
            local cross_inner = assert(bounds.object(cross_switch.value))
            test.eq(cross_inner.ok, false)
            test.eq(assert(bounds.object(cross_inner.error)).code, "DENIED")

            local same_switch = hive_workspace_call(exec, here, "desktop_workspace", {desktop = desk_id, workspace = target_ws})
            test.eq(same_switch.ok, true)
            test.eq(assert(bounds.object(same_switch.value)).ok, true)

            local closed = hive_workspace_call(exec, here, "window_close", {window = win_id})
            test.eq(closed.ok, true)
            wait_closed(win_id)

            -- Cleanup.
            test.eq(revoke_workspace_grants(target_ws, subject), 1)
            funcs.call("bee.threads.sessions.binding:allowance", {operation = "revoke", peer = here, workspace_id = target_ws})
            close_desktops({desk_id})
        end)

        test.it("fences future calls and durable receipt replay upon revocation, and keeps denial terminal for the same binding", function()
            local here = node()
            local target_ws = home_workspace()
            local source_ws = harness.isolated("rw-revoke")

            -- Denial sticks for the same binding without creating duplicate Needs you questions.
            local denied_subject = "bs:" .. here .. ":" .. source_ws .. ":rw-denied-" .. tostring(uuid.v7()):sub(1, 8)
            local denied_exec = remote_executor(denied_subject, source_ws, "bind-deny-1")
            test.eq(hive_workspace_call(denied_exec, here, "list").ok, false)
            local dq = pending_permissions(target_ws, denied_subject)[1]
            test.not_nil(dq)
            test.eq(decide_permission(target_ws, dq, "denied").ok, true)
            local after_deny = hive_workspace_call(denied_exec, here, "list")
            test.eq(after_deny.ok, false)
            test.contains(tostring(assert(bounds.object(after_deny.error)).message), "declined")
            test.eq(#pending_permissions(target_ws, denied_subject), 0)

            -- Replay while granted succeeds from bee_hive_receipts; conflict on changed args; revocation fences BOTH new calls and replay.
            local subject = "bs:" .. here .. ":" .. source_ws .. ":rw-replay-" .. tostring(uuid.v7()):sub(1, 8)
            local exec = remote_executor(subject, source_ws, "bind-replay-1")
            test.eq(hive_workspace_call(exec, here, "desktop_create", {title = "Replay Desk", workspace = target_ws, key = "replay-desk-key"}).ok, false)
            local q = pending_permissions(target_ws, subject)[1]
            test.not_nil(q)
            test.eq(decide_permission(target_ws, q, "approved", 3600000).ok, true)

            local op_key = "op-" .. tostring(uuid.v7())
            local args = {title = "Replay Desk", workspace = target_ws, key = "replay-desk-key"}
            local first = hive_workspace_call(exec, here, "desktop_create", args, nil, op_key)
            test.eq(first.ok, true, assert(json.encode(first)))
            local desk_id = tostring(assert(bounds.object(assert(bounds.object(first.value)).value)).desktop)

            -- Identical replay hits durable Hive receipt (returns original existing=false reply without creating a second desktop).
            local replay = hive_workspace_call(exec, here, "desktop_create", args, nil, op_key)
            test.eq(replay.ok, true, assert(json.encode(replay)))
            local replay_val = assert(bounds.object(assert(bounds.object(replay.value)).value))
            test.eq(replay_val.desktop, desk_id)
            test.eq(replay_val.existing, false)

            -- Different args with same idempotency_key are refused with conflict.
            local conflict = hive_workspace_call(exec, here, "desktop_create",
                {title = "Different", workspace = target_ws, key = "replay-desk-key"}, nil, op_key)
            test.eq(conflict.ok, false)
            test.contains(tostring(assert(bounds.object(conflict.error)).message), "different")

            -- Revoke central grant: future calls AND replay of completed op_key are both fenced immediately.
            test.eq(revoke_workspace_grants(target_ws, subject), 1)
            local post_list = hive_workspace_call(exec, here, "list")
            test.eq(post_list.ok, false)
            test.eq(assert(bounds.object(post_list.error)).code, "DENIED")

            local post_replay = hive_workspace_call(exec, here, "desktop_create", args, nil, op_key)
            test.eq(post_replay.ok, false)
            test.eq(assert(bounds.object(post_replay.error)).code, "DENIED")

            local post_new = hive_workspace_call(exec, here, "desktop_create",
                {title = "After Revoke", workspace = target_ws, key = "after-revoke-key"})
            test.eq(post_new.ok, false)
            test.eq(assert(bounds.object(post_new.error)).code, "DENIED")

            close_desktops({desk_id})
        end)

        test.it("isolates managed and paired external actors, keys, receipts, windows, nodes and workspaces, and refuses self-asserted actors and forbidden ops", function()
            local here = node()
            local target_ws = home_workspace()
            local source_ws = harness.isolated("rw-iso")
            local other_target_ws = harness.isolated("rw-other-target")

            -- Agent A: managed session; Agent B: paired external MCP client.
            local agent_a = "bs:" .. here .. ":" .. source_ws .. ":iso-a-" .. tostring(uuid.v7()):sub(1, 8)
            local agent_b = "bee.mcp:client-" .. tostring(uuid.v7()):sub(1, 8)
            local exec_a = remote_executor(agent_a, source_ws, "bind-a")
            local exec_b = remote_executor(agent_b, source_ws, "bind-b")

            -- Authorize Agent A only.
            test.eq(hive_workspace_call(exec_a, here, "desktop_create", {title = "Seed A", workspace = target_ws, key = "seed-a"}).ok, false)
            local qa = pending_permissions(target_ws, agent_a)[1]
            test.not_nil(qa)
            test.eq(decide_permission(target_ws, qa, "approved", 3600000).ok, true)
            test.eq(hive_workspace_call(exec_a, here, "list").ok, true)

            -- Agent B is still denied even on the same node and workspace.
            test.eq(hive_workspace_call(exec_b, here, "desktop_create", {title = "Seed B", workspace = target_ws, key = "seed-b"}).ok, false)
            local qb = pending_permissions(target_ws, agent_b)[1]
            test.not_nil(qb)
            test.eq(decide_permission(target_ws, qb, "approved", 3600000).ok, true)
            test.eq(hive_workspace_call(exec_b, here, "list").ok, true)

            -- Same desktop key, window key, and wire operation_key stay isolated between Agent A and Agent B.
            local shared_op = "shared-op-" .. tostring(uuid.v7())
            local desk_a = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_a, here, "desktop_create", {title = "A", workspace = target_ws, key = "shared-desk"}, nil, shared_op).value
            )).value))
            local desk_b = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_b, here, "desktop_create", {title = "B", workspace = target_ws, key = "shared-desk"}, nil, shared_op).value
            )).value))
            test.neq(desk_a.desktop, desk_b.desktop)

            local win_a = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_a, here, "window_open", {desktop = desk_a.desktop, app = PROBE, key = "shared-win"}).value
            )).value))
            local win_b = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_b, here, "window_open", {desktop = desk_b.desktop, app = PROBE, key = "shared-win"}).value
            )).value))
            test.neq(win_a.window, win_b.window)

            -- Agent B sees Agent A's window as yours=false and cannot close it.
            local list_b = assert(bounds.object(assert(bounds.object(hive_workspace_call(exec_b, here, "list").value)).value))
            local saw_a_foreign, saw_b_own = false, false
            for _, raw in ipairs(assert(bounds.array(list_b.windows, 4096))) do
                local w = assert(bounds.object(raw))
                if w.id == win_a.window then saw_a_foreign = w.yours == false end
                if w.id == win_b.window then saw_b_own = w.yours == true end
            end
            test.is_true(saw_a_foreign)
            test.is_true(saw_b_own)

            local close_a_by_b = hive_workspace_call(exec_b, here, "window_close", {window = win_a.window})
            test.eq(close_a_by_b.ok, true)
            local close_inner = assert(bounds.object(close_a_by_b.value))
            test.eq(close_inner.ok, false)
            test.eq(assert(bounds.object(close_inner.error)).code, "DENIED")
            test.is_true(running(tostring(win_a.window)))

            -- Agent B cannot move Agent A's window either.
            local move_a_by_b = hive_workspace_call(exec_b, here, "window_move", {window = win_a.window, desktop = desk_b.desktop})
            test.eq(move_a_by_b.ok, true)
            local move_inner = assert(bounds.object(move_a_by_b.value))
            test.eq(move_inner.ok, false)
            test.eq(assert(bounds.object(move_inner.error)).code, "DENIED")

            -- Grant for target_ws does not authorize a different target workspace.
            local wrong_target = hive_workspace_call(exec_a, here, "list", {}, other_target_ws)
            test.eq(wrong_target.ok, false)
            test.eq(assert(bounds.object(wrong_target.error)).code, "DENIED")

            -- Forbidden raw owner / display-only operations are never exposed.
            for _, forbidden in ipairs({"desktop_close", "workspace_remove", "watch", "show", "leave", "attach", "answer", "command", "appearance", "themes", "stats", "machine_rename", "present", "desktop_confirmation"}) do
                local refused = hive_workspace_call(exec_a, here, forbidden, {})
                test.eq(refused.ok, false, forbidden)
            end

            -- Self-asserted actor/opener/origin fields are rejected.
            local forged_opener = hive_workspace_call(exec_a, here, "list", {opener = agent_a})
            test.eq(forged_opener.ok, false)
            local forged_actor = hive_workspace_call(exec_a, here, "window_close", {window = win_a.window, actor = agent_a})
            test.eq(forged_actor.ok, false)
            local forged_origin_raw = exec_a:call("bee.hive.binding:call", {node = here, application = REMOTE_APP,
                service = workspace_remote.SERVICE, operation = "list", arguments = {},
                origin = {source_node = here, source_workspace = source_ws, subject = agent_a, binding_id = "forged", requester_name = "forged"}})
            test.eq(assert(bounds.object(forged_origin_raw)).ok, false)

            -- Cross-node and forged-peer isolation via supervisor receiver.authorize.
            local peer_a_origin = {source_node = "peer-a", source_workspace = source_ws,
                subject = "bs:peer-a:" .. source_ws .. ":peer-agent", binding_id = "peer-bind-a", requester_name = "Peer A Agent"}
            local peer_req = {application = REMOTE_APP, workspace_id = target_ws, service = workspace_remote.SERVICE,
                operation = "list", arguments = {}, origin = peer_a_origin}
            local ok_unauth = supervisor_authorize(peer_req, "{peer-a@bee.hive.binding:dispatch#lua.1|1}")
            test.is_false(ok_unauth)
            local pq = pending_permissions(target_ws, peer_a_origin.subject)[1]
            test.not_nil(pq)
            test.eq(decide_permission(target_ws, pq, "approved", 3600000).ok, true)

            -- Authenticated peer-a succeeds; peer-b forging peer-a's origin is refused; wrong source_workspace is refused.
            test.is_true((supervisor_authorize(peer_req, "{peer-a@bee.hive.binding:dispatch#lua.1|2}")))
            local spoof_ok, spoof_err = supervisor_authorize(peer_req, "{peer-b@bee.hive.binding:dispatch#lua.1|3}")
            test.is_false(spoof_ok)
            test.contains(tostring(spoof_err), "does not match authenticated peer")

            local wrong_src_ws = {application = REMOTE_APP, workspace_id = target_ws, service = workspace_remote.SERVICE,
                operation = "list", arguments = {},
                origin = {source_node = "peer-a", source_workspace = other_target_ws,
                    subject = "bs:peer-a:" .. source_ws .. ":peer-agent", binding_id = "peer-bind-a", requester_name = "Peer A Agent"}}
            local wrong_ws_ok, wrong_ws_err = supervisor_authorize(wrong_src_ws, "{peer-a@bee.hive.binding:dispatch#lua.1|4}")
            test.is_false(wrong_ws_ok)
            test.contains(tostring(wrong_ws_err), "authenticated peer workspace")

            -- Direct unprivileged calls to workspace_authorize, workspace_remote_list, and installed-app hive.call are refused.
            local non_sup = funcs.new():with_actor(assert(security.new_actor("someone", {workspace_id = target_ws}))):call(
                "bee.node.binding:workspace_authorize", {workspace_id = target_ws, operation = "list", arguments = {}, origin = peer_a_origin})
            test.eq(assert(bounds.object(non_sup)).ok, false)

            local direct_remote = funcs.new():with_actor(assert(security.new_actor("someone", {workspace_id = target_ws}))):call(
                "bee.node.binding:workspace_remote_list", {})
            test.eq(assert(bounds.object(direct_remote)).ok, false)

            local def = assert(application.definition(PROBE))
            local app_actor = assert(application.actor(target_ws, "rw-app", def, 1))
            local app_scope = assert(application.scope(def, target_ws))
            test.is_true(app_scope:evaluate(app_actor, "bee.node.workspace.remote", here) ~= "allow")
            test.is_true(app_scope:evaluate(app_actor, "funcs.call", "bee.node.binding:workspace_authorize") ~= "allow")
            test.is_true(app_scope:evaluate(app_actor, "funcs.call", "bee.node.binding:workspace_remote_list") ~= "allow")

            -- Close windows and cleanup.
            test.eq(hive_workspace_call(exec_a, here, "window_close", {window = win_a.window}).ok, true)
            test.eq(hive_workspace_call(exec_b, here, "window_close", {window = win_b.window}).ok, true)
            wait_closed(tostring(win_a.window))
            wait_closed(tostring(win_b.window))
            test.eq(revoke_workspace_grants(target_ws, agent_a), 1)
            test.eq(revoke_workspace_grants(target_ws, agent_b), 1)
            test.eq(revoke_workspace_grants(target_ws, peer_a_origin.subject), 1)
            close_desktops({tostring(desk_a.desktop), tostring(desk_b.desktop)})
        end)

        test.it("blocks cross-workspace reads/writes/titles/IDs, foreign window moves, and reused or replaced binding grants", function()
            local here = node()
            local target_ws = harness.isolated("rw-bound-target")
            local other_ws = harness.isolated("rw-bound-other")
            local source_ws = harness.isolated("rw-bound-src")
            local subject = "bs:" .. here .. ":" .. source_ws .. ":rw-bound-" .. tostring(uuid.v7()):sub(1, 8)
            local bind_1 = "bind-1-" .. tostring(uuid.v7()):sub(1, 8)
            local bind_2 = "bind-2-" .. tostring(uuid.v7()):sub(1, 8)
            local exec_1 = remote_executor(subject, source_ws, bind_1)
            local exec_2 = remote_executor(subject, source_ws, bind_2)

            -- Seed foreign workspace desktop + window with secret title and session window, plus a person's window in target_ws.
            local other_desk = tostring(node_call("desktop_create", {workspace = other_ws, title = "SECRET-OTHER-DESK"}).desktop)
            local other_win = tostring(node_call("open", {app = PROBE, desktop = other_desk}).id)
            local other_session = "bs:" .. here .. ":" .. other_ws .. ":secret-sess"
            local other_sess_win = tostring(node_call("open", {app = AGENTS, desktop = other_desk, args = {arguments = {"--session", other_session}}}).id)
            local target_desk_a = tostring(node_call("desktop_create", {workspace = target_ws, title = "Target A"}).desktop)
            local target_desk_b = tostring(node_call("desktop_create", {workspace = target_ws, title = "Target B"}).desktop)
            local person_win = tostring(node_call("open", {app = PROBE, desktop = target_desk_a}).id)

            -- Approve bind_1 for target_ws with scope "desktops".
            test.eq(hive_workspace_call(exec_1, here, "desktop_create", {workspace = target_ws, title = "Seed", key = "seed-1"}, target_ws).ok, false)
            local q1 = pending_permissions(target_ws, subject, bind_1)[1]
            test.not_nil(q1)
            test.eq(decide_permission(target_ws, q1, "approved", 3600000).ok, true)

            -- list returns ONLY target_ws, its desktops and windows; hides home_ws, other_ws, other_desk title/id, other windows and session.
            local list_raw = hive_workspace_call(exec_1, here, "list", {}, target_ws)
            test.eq(list_raw.ok, true, assert(json.encode(list_raw)))
            local list_val = assert(bounds.object(assert(bounds.object(list_raw.value)).value))
            local encoded = tostring(json.encode(list_val))
            test.is_nil(list_val.home)
            test.is_nil(encoded:find(other_ws, 1, true), encoded)
            test.is_nil(encoded:find(other_desk, 1, true), encoded)
            test.is_nil(encoded:find("SECRET-OTHER-DESK", 1, true), encoded)
            test.is_nil(encoded:find(other_win, 1, true), encoded)
            test.is_nil(encoded:find(other_sess_win, 1, true), encoded)
            test.is_nil(encoded:find(other_session, 1, true), encoded)
            test.is_nil(encoded:find(home_workspace(), 1, true), encoded)
            local ws_rows = assert(bounds.array(list_val.workspaces, 64))
            test.eq(#ws_rows, 1)
            test.eq(assert(bounds.object(ws_rows[1])).id, target_ws)

            -- Cross-workspace mutations are all denied atomically by the node owner.
            local function expect_denied(op: string, args: Object)
                local res = hive_workspace_call(exec_1, here, op, args, target_ws)
                test.eq(res.ok, true, op .. ": " .. tostring(json.encode(res)))
                local inner = assert(bounds.object(res.value))
                test.eq(inner.ok, false, op .. " unexpectedly succeeded")
                test.eq(assert(bounds.object(inner.error)).code, "DENIED", op .. ": " .. tostring(json.encode(inner)))
            end

            expect_denied("desktop_create", {workspace = other_ws, title = "Bypass", key = "b-desk"})
            expect_denied("desktop_rename", {desktop = other_desk, title = "Pwned"})
            expect_denied("desktop_workspace", {desktop = other_desk, workspace = target_ws})
            expect_denied("desktop_workspace", {desktop = target_desk_a, workspace = other_ws})
            expect_denied("window_open", {desktop = other_desk, app = PROBE, key = "b-win"})
            expect_denied("window_open", {desktop = target_desk_a, session = other_session, key = "b-sess"})
            expect_denied("window_move", {window = other_win, desktop = target_desk_a})
            expect_denied("window_close", {window = other_win})

            -- Remote actor cannot move the person's window even within target_ws.
            expect_denied("window_move", {window = person_win, desktop = target_desk_b})
            for _, raw in ipairs(assert(bounds.array(node_call("list", {}).running, 4096))) do
                local item = assert(bounds.object(raw))
                if item.id == person_win then test.eq(item.desktop, target_desk_a) end
                if item.id == other_win then test.eq(item.desktop, other_desk) end
            end
            for _, raw in ipairs(assert(bounds.array(node_call("list", {}).desktops, 4096))) do
                local item = assert(bounds.object(raw))
                if item.id == other_desk then test.eq(item.title, "SECRET-OTHER-DESK") end
            end

            -- bind_1 CAN open and move its own window inside target_ws, but NOT to other_desk.
            local shared_op = "bind-op-" .. tostring(uuid.v7())
            local d1 = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_1, here, "desktop_create", {title = "Bind1", workspace = target_ws, key = "same-desk"}, target_ws, shared_op).value
            )).value))
            local w1 = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_1, here, "window_open", {desktop = d1.desktop, app = PROBE, key = "same-win"}, target_ws).value
            )).value))
            local moved_own = hive_workspace_call(exec_1, here, "window_move", {window = w1.window, desktop = target_desk_b}, target_ws)
            test.eq(moved_own.ok, true)
            test.eq(assert(bounds.object(moved_own.value)).ok, true)
            expect_denied("window_move", {window = w1.window, desktop = other_desk})

            -- Replaced binding (bind_2, same subject/source/target) NEVER inherits bind_1's active grant.
            local denied_b2 = hive_workspace_call(exec_2, here, "desktop_create", {title = "Seed2", workspace = target_ws, key = "seed-2"}, target_ws)
            test.eq(denied_b2.ok, false)
            test.eq(assert(bounds.object(denied_b2.error)).code, "DENIED")
            local q2 = pending_permissions(target_ws, subject, bind_2)[1]
            test.not_nil(q2)
            local q2_payload = assert(bounds.object(assert(bounds.object(q2.proposal)).payload))
            test.eq(q2_payload.binding_id, bind_2)

            -- Even once bind_2 is explicitly approved, it gets a distinct opener and keys (never inherits bind_1's desktop, window, or receipt).
            test.eq(decide_permission(target_ws, q2, "approved", 3600000).ok, true)
            local d2 = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_2, here, "desktop_create", {title = "Bind2", workspace = target_ws, key = "same-desk"}, target_ws, shared_op).value
            )).value))
            test.neq(d2.desktop, d1.desktop)
            local w2 = assert(bounds.object(assert(bounds.object(
                hive_workspace_call(exec_2, here, "window_open", {desktop = d2.desktop, app = PROBE, key = "same-win"}, target_ws).value
            )).value))
            test.neq(w2.window, w1.window)

            -- bind_2 sees bind_1's window as yours=false and cannot move or close it.
            local list_2 = assert(bounds.object(assert(bounds.object(hive_workspace_call(exec_2, here, "list", {}, target_ws).value)).value))
            local saw_w1_foreign, saw_w2_own = false, false
            for _, raw in ipairs(assert(bounds.array(list_2.windows, 4096))) do
                local w = assert(bounds.object(raw))
                if w.id == w1.window then saw_w1_foreign = w.yours == false end
                if w.id == w2.window then saw_w2_own = w.yours == true end
            end
            test.is_true(saw_w1_foreign)
            test.is_true(saw_w2_own)

            local move_b1_by_b2 = assert(bounds.object(hive_workspace_call(exec_2, here, "window_move", {window = w1.window, desktop = d2.desktop}, target_ws).value))
            test.eq(move_b1_by_b2.ok, false)
            test.eq(assert(bounds.object(move_b1_by_b2.error)).code, "DENIED")
            local close_b1_by_b2 = assert(bounds.object(hive_workspace_call(exec_2, here, "window_close", {window = w1.window}, target_ws).value))
            test.eq(close_b1_by_b2.ok, false)
            test.eq(assert(bounds.object(close_b1_by_b2.error)).code, "DENIED")

            -- Revoking bind_1 fences bind_1 immediately and does not allow bind_3 to inherit either.
            test.eq(revoke_workspace_grants(target_ws, subject, bind_1), 1)
            test.eq(hive_workspace_call(exec_1, here, "list", {}, target_ws).ok, false)
            test.eq(hive_workspace_call(exec_2, here, "list", {}, target_ws).ok, true)

            -- Local semantics remain unfiltered and local window_move still moves another actor's window.
            local local_list = node_call("list", {})
            local saw_other_desk = false
            for _, raw in ipairs(assert(bounds.array(local_list.desktops, 4096))) do
                if assert(bounds.object(raw)).id == other_desk then saw_other_desk = true end
            end
            test.is_true(saw_other_desk)
            local local_moved = workspace_core.execute(here, "local-agent", "window_move", {window = person_win, desktop = target_desk_b})
            test.eq(local_moved.ok, true)

            -- Cleanup.
            node_call("close", {id = other_win, force = true})
            node_call("close", {id = other_sess_win, force = true})
            node_call("close", {id = person_win, force = true})
            node_call("close", {id = w1.window, force = true})
            node_call("close", {id = w2.window, force = true})
            wait_closed(other_win)
            wait_closed(other_sess_win)
            wait_closed(person_win)
            wait_closed(tostring(w1.window))
            wait_closed(tostring(w2.window))
            test.eq(revoke_workspace_grants(target_ws, subject, bind_2), 1)
            close_desktops({other_desk, target_desk_a, target_desk_b, tostring(d1.desktop), tostring(d2.desktop)})
        end)

        test.it("avoids 64-request truncation, enforces caller isolation and filter validation, and handles allow_once, permanent and expiry", function()
            local here = node()
            local target_ws = harness.isolated("rw-scale")
            local source_ws = harness.isolated("rw-scale-src")
            local granted_subject = "bs:" .. here .. ":" .. source_ws .. ":scale-grant-" .. tostring(uuid.v7()):sub(1, 8)
            local denied_subject = "bs:" .. here .. ":" .. source_ws .. ":scale-deny-" .. tostring(uuid.v7()):sub(1, 8)
            local pending_subject = "bs:" .. here .. ":" .. source_ws .. ":scale-pend-" .. tostring(uuid.v7()):sub(1, 8)
            local once_subject = "bs:" .. here .. ":" .. source_ws .. ":scale-once-" .. tostring(uuid.v7()):sub(1, 8)
            local exp_subject = "bs:" .. here .. ":" .. source_ws .. ":scale-exp-" .. tostring(uuid.v7()):sub(1, 8)

            local granted_exec = remote_executor(granted_subject, source_ws, "bind-scale-grant")
            local denied_exec = remote_executor(denied_subject, source_ws, "bind-scale-deny")
            local pending_exec = remote_executor(pending_subject, source_ws, "bind-scale-pend")
            local once_exec = remote_executor(once_subject, source_ws, "bind-scale-once")
            local exp_exec = remote_executor(exp_subject, source_ws, "bind-scale-exp")

            -- Create one permanent grant, one durable denial, and one live pending request FIRST.
            test.eq(hive_workspace_call(granted_exec, here, "list", {}, target_ws).ok, false)
            local qg = pending_permissions(target_ws, granted_subject)[1]
            test.not_nil(qg)
            test.eq(decide_permission(target_ws, qg, "approved", nil, true).ok, true)
            test.eq(hive_workspace_call(granted_exec, here, "list", {}, target_ws).ok, true)

            test.eq(hive_workspace_call(denied_exec, here, "list", {}, target_ws).ok, false)
            local qd = pending_permissions(target_ws, denied_subject)[1]
            test.not_nil(qd)
            test.eq(decide_permission(target_ws, qd, "denied").ok, true)

            test.eq(hive_workspace_call(pending_exec, here, "list", {}, target_ws).ok, false)
            local qp = pending_permissions(target_ws, pending_subject)[1]
            test.not_nil(qp)

            -- Flood target_ws with 70 newer unrelated settled requests from bee.hive.supervisor
            -- so any unindexed list(limit = 64) would truncate qg, qd and qp.
            local sup = funcs.new():with_actor(assert(security.new_actor(workspace_remote.SUPERVISOR)))
            for i = 1, 70 do
                local req_raw = sup:call("bee.approvals.binding:request", {
                    workspace_id = target_ws,
                    idempotency_key = "noise-" .. tostring(i) .. "-" .. tostring(uuid.v7()),
                    request_kind = "permission",
                    policy = workspace_remote.POLICY,
                    proposal = {kind = "operation", ref = workspace_remote.REF, revision = "1", payload = {
                        source_node = here, source_workspace = source_ws,
                        subject = "bs:" .. here .. ":" .. source_ws .. ":noise-" .. tostring(i),
                        binding_id = "noise-bind-" .. tostring(i),
                        target_node = here, target_workspace = target_ws, scope = "list"}},
                    prompt = {text = "noise " .. tostring(i)},
                })
                local req_reply = assert(bounds.object(req_raw))
                assert(req_reply.ok == true, assert(json.encode(req_reply)))
                local noise = assert(bounds.object(req_reply.value))
                local wd_raw = sup:call("bee.approvals.binding:withdraw", {
                    approval_id = noise.approval_id, expected_revision = noise.revision,
                    proposal_digest = noise.proposal_digest, reviewed_digest = noise.reviewed_digest})
                assert(assert(bounds.object(wd_raw)).ok == true)
            end

            -- Verify exact indexed lookups still find grant, denial and pending behind 70 newer rows.
            test.eq(hive_workspace_call(granted_exec, here, "list", {}, target_ws).ok, true, "granted behind 70 rows")
            local still_denied = hive_workspace_call(denied_exec, here, "list", {}, target_ws)
            test.eq(still_denied.ok, false, "denied behind 70 rows")
            test.contains(tostring(assert(bounds.object(still_denied.error)).message), "declined")
            test.eq(#pending_permissions(target_ws, denied_subject), 0, "denied no pending")
            local still_pending = hive_workspace_call(pending_exec, here, "list", {}, target_ws)
            test.eq(still_pending.ok, false, "pending behind 70 rows")
            test.contains(tostring(assert(bounds.object(still_pending.error)).message), "Needs you holds the request")
            test.eq(#pending_permissions(target_ws, pending_subject), 1, "pending count")

            -- Caller isolation: another requester querying list with the exact payload_match sees zero rows.
            local outsider = funcs.new():with_actor(assert(security.new_actor("unrelated-caller", {workspace_id = target_ws})))
            local leak_raw = outsider:call("bee.approvals.binding:list", {
                workspace_id = target_ws, policy = workspace_remote.POLICY, ref = workspace_remote.REF,
                payload_match = {subject = granted_subject, target_workspace = target_ws}, limit = 64})
            local leak_reply = assert(bounds.object(leak_raw))
            test.eq(leak_reply.ok, true, "outsider list ok")
            test.eq(#assert(bounds.array(assert(bounds.object(leak_reply.value)).requests, 64)), 0, "outsider sees 0")

            -- Parameterized SQL metacharacters in payload_match values never broaden the query.
            local metachar_reply = assert(bounds.object(outsider:call("bee.approvals.binding:list", {
                workspace_id = target_ws, payload_match = {subject = "x' OR 1=1--"}})))
            test.eq(metachar_reply.ok, true, "metachar safe")
            test.eq(#assert(bounds.array(assert(bounds.object(metachar_reply.value)).requests, 64)), 0, "metachar returns 0")

            -- Invalid list filter inputs are rejected at the boundary.
            for idx, bad_filter in ipairs({
                {workspace_id = target_ws, payload_match = {["a.b"] = "x"}},
                {workspace_id = target_ws, payload_match = {["$foo"] = "x"}},
                {workspace_id = target_ws, payload_match = {subject = "bad\nvalue"}},
                {workspace_id = target_ws, payload_match = {subject = ""}},
                {workspace_id = target_ws, states = {}},
                {workspace_id = target_ws, active_window = true, live_pending = true},
            }) do
                local bad = assert(bounds.object(outsider:call("bee.approvals.binding:list", bad_filter)))
                test.eq(bad.ok, false, "bad_filter " .. tostring(idx) .. ": " .. tostring(json.encode(bad)))
                test.eq(assert(bounds.object(bad.error)).code, "INVALID_ARGUMENT", "bad_filter code " .. tostring(idx))
            end

            -- allow_once (approved without window_ttl_ms or window_permanent) fails closed.
            test.eq(hive_workspace_call(once_exec, here, "list", {}, target_ws).ok, false, "once initial")
            local qo = pending_permissions(target_ws, once_subject)[1]
            test.not_nil(qo)
            test.eq(decide_permission(target_ws, qo, "approved").ok, true, "once decide")
            local after_once = hive_workspace_call(once_exec, here, "list", {}, target_ws)
            test.eq(after_once.ok, false, "allow_once fails closed")
            test.eq(assert(bounds.object(after_once.error)).code, "DENIED")

            -- Short-lived grant succeeds while active and fails closed after expiry.
            test.eq(hive_workspace_call(exp_exec, here, "list", {}, target_ws).ok, false, "exp initial")
            local qe = pending_permissions(target_ws, exp_subject)[1]
            test.not_nil(qe)
            test.eq(decide_permission(target_ws, qe, "approved", 400).ok, true, "exp decide")
            test.eq(hive_workspace_call(exp_exec, here, "list", {}, target_ws).ok, true, "exp active")
            time.sleep("600ms")
            local after_exp = hive_workspace_call(exp_exec, here, "list", {}, target_ws)
            test.eq(after_exp.ok, false, "after expiry")
            test.eq(assert(bounds.object(after_exp.error)).code, "DENIED")

            -- Permanent grant stays valid until explicitly revoked.
            test.eq(revoke_workspace_grants(target_ws, granted_subject), 1, "revoke permanent")
            local after_perm_revoke = hive_workspace_call(granted_exec, here, "list", {}, target_ws)
            test.eq(after_perm_revoke.ok, false, "after perm revoke")
            test.eq(assert(bounds.object(after_perm_revoke.error)).code, "DENIED")
        end)
    end)
end

return test.run_cases(define_tests)

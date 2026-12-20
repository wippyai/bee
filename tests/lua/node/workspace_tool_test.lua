-- MIT. An agent arranges the person's workspace with the workspace tool: it
-- asks for bee.node:workspace once, the person approves it once, and one setup
-- adds two folders, three desktops and a window on each. Running the same setup
-- again changes nothing. The agent closes only the windows it opened; without
-- the trait, after it is revoked, or as an installed app, nothing changes.
local test = require("test")
local json = require("json")
local system = require("system")
local uuid = require("uuid")
local channel = require("channel")
local time = require("time")
local sql = require("sql")
local registry = require("registry")
local bounds = require("bounds")
local client = require("client")
local application = require("application")
local desktops = require("desktops")
local harness = require("harness")
local sessions = require("stock_session")
local external = require("external")
type Object = {[string]: unknown}
type Session = {url: string, token: string, thread_id: string}

local PROBE = "bee.tests.node:probe_app"
local AGENTS = "bee.harness.app:app"
local TERMINAL = "bee.apps.terminal.app:app"
local UNADMITTED = "bee.tests.node:tools_app"
local INBOX = "bee.approvals.inbox.app:app"

local function node(): string return assert(system.node.id()) end

local function call(op: string, args: Object): Object
    local value, err = client.call(node(), op, args)
    if not value then error(op .. ": " .. tostring(err)) end
    return value
end

local function refusal(answer: Object): string
    local result = bounds.object(answer.result)
    if result and result.isError == true then return tostring(json.encode(result.structuredContent)) end
    local fault = bounds.object(answer.error)
    return fault and tostring(fault.message) or tostring(json.encode(answer))
end

local function running(id: string): boolean
    for _, raw in ipairs(assert(bounds.array(call("list", {}).running, 4096))) do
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
    for _, raw in ipairs(assert(bounds.array(call("list", {}).desktops, 4096))) do
        local id = tostring(assert(bounds.object(raw)).id)
        if not skip[id] then keeper = id; break end
    end
    call("watch", {desktop = keeper})
    for _, id in ipairs(ids) do assert(desktops.close(id)) end
    call("leave", {})
end

-- counts is what the node holds: its workspaces, desktops and windows.
local function counts(): (integer, integer, integer)
    local listed = call("list", {})
    return #assert(bounds.array(listed.workspaces, 4096)), #assert(bounds.array(listed.desktops, 4096)),
        #assert(bounds.array(listed.running, 4096))
end

local function approve_workspace(workspace: string, session: Session, key: string): Object
    local requested = sessions.structured(sessions.tool_call(session, "session", {operation = "request_access",
        idempotency_key = key, traits = {"bee.node:workspace"}, reason = "Arrange your desktops"}))
    local asked = harness.approve(workspace, requested.approval_id)
    test.eq(sessions.structured(sessions.tool_call(session, "session", {operation = "access_status",
        approval_id = requested.approval_id})).status, "granted")
    return {approval_id = requested.approval_id, prompt = asked.prompt}
end

type Setup = {folders: {string}, desktops: {string}, windows: {string}}

-- setup is the agent's one script: two folders, three desktops and a window
-- on each, the last one showing a session.
local function setup(session: Session, base: string): Setup
    local function tool(arguments: Object): Object
        return sessions.structured(sessions.tool_call(session, "workspace", arguments))
    end
    local folders: {string} = {}
    for index, name in ipairs({"api", "web"}) do
        folders[index] = tostring(tool({operation = "folder_add", path = base .. "/" .. name}).workspace)
    end
    local made: Setup = {folders = folders, desktops = {}, windows = {}}
    for index, title in ipairs({"API", "Web", "Review"}) do
        local desktop = tool({operation = "desktop_create", title = title, workspace = folders[math.min(index, 2)], key = "desk-" .. title})
        made.desktops[index] = tostring(desktop.desktop)
        local window = index < 3
            and tool({operation = "window_open", desktop = desktop.desktop, app = PROBE, key = "win-" .. title})
            or tool({operation = "window_open", desktop = desktop.desktop, session = "bs:" .. node() .. ":" .. folders[2] .. ":review", key = "win-" .. title})
        made.windows[index] = tostring(window.window)
    end
    return made
end

local function define_tests()
    test.describe("an agent arranges the person's workspace", function()
        test.it("asks once, sets up folders, desktops and windows, and a second run changes nothing", function()
            local workspace, path = harness.isolated("m2-agent")
            local base = path .. "/setup-" .. tostring(uuid.v7())
            local session = sessions.open(workspace, "m2-workspace-agent")
            test.is_nil(sessions.listed(session).workspace, "the tool is offered before the person approved it")
            local early = refusal(sessions.tool_call(session, "workspace", {operation = "list"}))
            test.is_true(early:find('traits ["bee.node:workspace"]', 1, true) ~= nil, early)

            local approved = approve_workspace(workspace, session, "m2-workspace")
            test.is_true(tostring(json.encode(approved.prompt)):find("Arrange folders, desktops and windows", 1, true) ~= nil,
                tostring(json.encode(approved.prompt)))
            test.is_true(sessions.listed(session).workspace)

            local before_folders, before_desktops, before_windows = counts()
            local first = setup(session, base)
            local folders, desktop_count, windows = counts()
            test.eq(folders, before_folders + 2)
            test.eq(desktop_count, before_desktops + 3)
            test.eq(windows, before_windows + 3)

            local second = setup(session, base)
            test.eq(#second.folders, #first.folders)
            for index, id in ipairs(first.folders) do test.eq(second.folders[index], id) end
            test.eq(#second.desktops, #first.desktops)
            for index, id in ipairs(first.desktops) do test.eq(second.desktops[index], id) end
            test.eq(#second.windows, #first.windows)
            for index, id in ipairs(first.windows) do test.eq(second.windows[index], id) end
            local again_folders, again_desktops, again_windows = counts()
            test.eq(again_folders, folders)
            test.eq(again_desktops, desktop_count)
            test.eq(again_windows, windows)

            local function tool(arguments: Object): Object
                return sessions.structured(sessions.tool_call(session, "workspace", arguments))
            end

            -- folder_add normalizes paths and grants no filesystem/resource/root access by itself.
            local roots_before = #(assert(registry.find({[".kind"] = "registry.entry", ["meta.type"] = "bee.node.roots"})))
            local added = tool({operation = "folder_add", path = base .. "/api/./"})
            test.eq(added.workspace, first.folders[1])
            test.eq(added.path, base .. "/api")
            local roots_after = #(assert(registry.find({[".kind"] = "registry.entry", ["meta.type"] = "bee.node.roots"})))
            test.eq(roots_after, roots_before)
            local db = assert(sql.get("bee:db"))
            local assoc_rows = assert(db:query("SELECT COUNT(*) AS n FROM bee_resource_associations WHERE workspace_id = ?", {first.folders[1]}))
            local grant_rows = assert(db:query("SELECT COUNT(*) AS n FROM bee_resource_grants WHERE workspace_id = ?", {first.folders[1]}))
            db:release()
            test.eq(tonumber(assoc_rows[1].n), 0)
            test.eq(tonumber(grant_rows[1].n), 0)
            local relative_refused = refusal(sessions.tool_call(session, "workspace", {operation = "folder_add", path = "relative/folder"}))
            test.is_true(relative_refused:find("INVALID", 1, true) ~= nil, relative_refused)

            -- Remote machines are rejected until separately implemented.
            local remote_refused = refusal(sessions.tool_call(session, "workspace", {operation = "list", node = "other-bee"}))
            test.is_true(remote_refused:find("UNAVAILABLE", 1, true) ~= nil and remote_refused:find("not yet implemented", 1, true) ~= nil, remote_refused)

            -- Privileged app arguments and direct session-launch args are refused.
            for _, bad in ipairs({
                {operation = "window_open", desktop = first.desktops[1], app = TERMINAL, arguments = {"/bin/sh", "-c", "echo no"}, key = "bad-term"},
                {operation = "window_open", desktop = first.desktops[1], app = AGENTS, arguments = {"claude"}, key = "bad-agents"},
                {operation = "window_open", desktop = first.desktops[1], app = INBOX, arguments = {"--approval", "x"}, key = "bad-inbox"},
                {operation = "window_open", desktop = first.desktops[1], session = "bs:" .. node() .. ":" .. first.folders[2] .. ":review",
                    arguments = {"--extra"}, key = "bad-session"},
            }) do
                local rejected = refusal(sessions.tool_call(session, "workspace", bad))
                test.is_true(rejected:find("INVALID", 1, true) ~= nil, rejected)
            end

            -- Unadmitted applications cannot be opened through workspace.window_open.
            local unadmitted = refusal(sessions.tool_call(session, "workspace", {operation = "window_open",
                desktop = first.desktops[1], app = UNADMITTED, key = "bad-unadmitted"}))
            test.is_true(unadmitted:find("no admission", 1, true) ~= nil, unadmitted)

            -- Reusing an idempotency key for a different window is refused with CONFLICT.
            local conflict_app = refusal(sessions.tool_call(session, "workspace", {operation = "window_open",
                desktop = first.desktops[1], app = TERMINAL, key = "win-API"}))
            test.is_true(conflict_app:find("CONFLICT", 1, true) ~= nil, conflict_app)
            local conflict_args = refusal(sessions.tool_call(session, "workspace", {operation = "window_open",
                desktop = first.desktops[1], app = PROBE, arguments = {"different"}, key = "win-API"}))
            test.is_true(conflict_args:find("CONFLICT", 1, true) ~= nil, conflict_args)
            local _, _, windows_after_refusals = counts()
            test.eq(windows_after_refusals, windows)

            local listed = tool({operation = "list"})
            test.eq(listed.node, node())
            local yours, session_window = 0, nil
            for _, raw in ipairs(assert(bounds.array(listed.windows, 4096))) do
                local window = assert(bounds.object(raw))
                test.is_nil(window.pid, "a window's process is listed")
                if window.yours == true then yours = yours + 1 end
                if window.id == first.windows[3] then session_window = window end
            end
            test.eq(yours, 3)
            test.eq(assert(session_window).app, AGENTS)
            test.eq(assert(session_window).session, "bs:" .. node() .. ":" .. first.folders[2] .. ":review")

            test.eq(tool({operation = "desktop_rename", desktop = first.desktops[3], title = "Reviews"}).title, "Reviews")
            test.eq(tool({operation = "desktop_workspace", desktop = first.desktops[3], workspace = first.folders[1]}).workspace, first.folders[1])
            test.eq(tool({operation = "window_move", window = first.windows[2], desktop = first.desktops[1]}).desktop, first.desktops[1])
            test.eq(tool({operation = "window_move", window = first.windows[2], desktop = first.desktops[1]}).desktop, first.desktops[1])

            local persons = tostring(call("open", {app = PROBE, desktop = first.desktops[1]}).id)
            local foreign = refusal(sessions.tool_call(session, "workspace", {operation = "window_close", window = persons}))
            test.is_true(foreign:find("was not opened by this agent", 1, true) ~= nil, foreign)
            test.is_true(running(persons), "the agent closed the person's window")

            test.eq(tool({operation = "window_close", window = first.windows[1]}).window, first.windows[1])
            wait_closed(first.windows[1])
            local repeated_close = refusal(sessions.tool_call(session, "workspace", {operation = "window_close", window = first.windows[1]}))
            test.is_true(repeated_close:find("NOT_FOUND", 1, true) ~= nil, repeated_close)

            for _, offered in ipairs({"desktop_close", "workspace_remove", "answer", "attach", "watch", "show", "appearance", "machine_rename"}) do
                local refused = refusal(sessions.tool_call(session, "workspace", {operation = offered}))
                test.is_true(refused:find("operation", 1, true) ~= nil, refused)
            end

            call("close", {id = persons, force = true})
            for _, window in ipairs(first.windows) do call("close", {id = window, force = true}) end
            close_desktops(first.desktops)
        end)

        test.it("isolates idempotency keys and window ownership across agents", function()
            local workspace = harness.isolated("m2-iso")
            local agent_a = sessions.open(workspace, "m2-iso-a")
            local agent_b = sessions.open(workspace, "m2-iso-b")
            approve_workspace(workspace, agent_a, "m2-iso-a")
            approve_workspace(workspace, agent_b, "m2-iso-b")

            local desk_a = sessions.structured(sessions.tool_call(agent_a, "workspace",
                {operation = "desktop_create", title = "A", workspace = workspace, key = "shared-desk"}))
            local desk_b = sessions.structured(sessions.tool_call(agent_b, "workspace",
                {operation = "desktop_create", title = "B", workspace = workspace, key = "shared-desk"}))
            test.eq(desk_a.existing, false)
            test.eq(desk_b.existing, false)
            test.neq(desk_a.desktop, desk_b.desktop)

            local win_a = sessions.structured(sessions.tool_call(agent_a, "workspace",
                {operation = "window_open", desktop = desk_a.desktop, app = PROBE, key = "shared-win"}))
            local win_b = sessions.structured(sessions.tool_call(agent_b, "workspace",
                {operation = "window_open", desktop = desk_b.desktop, app = PROBE, key = "shared-win"}))
            test.eq(win_a.existing, false)
            test.eq(win_b.existing, false)
            test.neq(win_a.window, win_b.window)

            local listed_b = sessions.structured(sessions.tool_call(agent_b, "workspace", {operation = "list"}))
            local saw_a_foreign, saw_b_own = false, false
            for _, raw in ipairs(assert(bounds.array(listed_b.windows, 4096))) do
                local window = assert(bounds.object(raw))
                if window.id == win_a.window then saw_a_foreign = window.yours == false end
                if window.id == win_b.window then saw_b_own = window.yours == true end
            end
            test.is_true(saw_a_foreign, "agent B sees agent A's window as its own")
            test.is_true(saw_b_own, "agent B does not see its own window as yours")

            local close_a_by_b = refusal(sessions.tool_call(agent_b, "workspace", {operation = "window_close", window = win_a.window}))
            test.is_true(close_a_by_b:find("was not opened by this agent", 1, true) ~= nil, close_a_by_b)
            test.is_true(running(tostring(win_a.window)))
            local close_b_by_a = refusal(sessions.tool_call(agent_a, "workspace", {operation = "window_close", window = win_b.window}))
            test.is_true(close_b_by_a:find("was not opened by this agent", 1, true) ~= nil, close_b_by_a)
            test.is_true(running(tostring(win_b.window)))

            test.eq(sessions.structured(sessions.tool_call(agent_a, "workspace", {operation = "window_close", window = win_a.window})).window, win_a.window)
            test.eq(sessions.structured(sessions.tool_call(agent_b, "workspace", {operation = "window_close", window = win_b.window})).window, win_b.window)
            wait_closed(tostring(win_a.window))
            wait_closed(tostring(win_b.window))
            close_desktops({tostring(desk_a.desktop), tostring(desk_b.desktop)})
        end)

        test.it("refuses the next call once the person revokes the trait", function()
            local workspace = harness.isolated("m2-revoked")
            local session = sessions.open(workspace, "m2-revoked-agent")
            local approved = approve_workspace(workspace, session, "m2-revoked")
            sessions.structured(sessions.tool_call(session, "workspace", {operation = "list"}))
            local person = harness.person(workspace)
            local listed = harness.value(harness.reply(person:call("bee.approvals.binding:grant", {operation = "list", workspace_id = workspace})))
            local revoked = 0
            for _, raw in ipairs(assert(bounds.array(listed.grants, 64))) do
                local grant = assert(bounds.object(raw))
                if grant.approval_id == approved.approval_id and grant.state == "active" then
                    harness.value(harness.reply(person:call("bee.approvals.binding:grant", {operation = "revoke",
                        grant_id = grant.grant_id, expected_revision = grant.revision})))
                    revoked = revoked + 1
                end
            end
            test.eq(revoked, 1)
            local _, desktops_before = counts()
            local refused = refusal(sessions.tool_call(session, "workspace", {operation = "desktop_create", title = "Late",
                workspace = workspace, key = "late"}))
            test.is_true(refused:find("DENIED", 1, true) ~= nil or refused:find("not admitted", 1, true) ~= nil, refused)
            local _, desktops_after = counts()
            test.eq(desktops_after, desktops_before)
        end)

        test.it("lets an approved outside client arrange the workspace in its own scope and stops it when revoked", function()
            local workspace = harness.isolated("m2-external")
            local insider = sessions.open(workspace, "m2-external-insider")
            approve_workspace(workspace, insider, "m2-external-insider")

            local paired = harness.value(external.request({name = "Workspace CLI", workspace_id = workspace, caller = "m2-cli"}))
            harness.approve(workspace, paired.approval_id)
            local client_id = assert(bounds.id(paired.client_id))
            local issued = harness.value(external.complete(client_id, "m2-cli"))
            local outside: Session = {
                url = "http://" .. assert(bounds.text(issued.endpoint, 256)) .. "/mcp/" .. assert(bounds.id(issued.action_id)),
                token = assert(bounds.text(issued.token, 128)),
                thread_id = assert(bounds.id(issued.thread_id)),
            }

            test.is_nil(sessions.listed(outside).workspace, "outside client sees workspace before approval")
            local early = refusal(sessions.tool_call(outside, "workspace", {operation = "list"}))
            test.is_true(early:find('traits ["bee.node:workspace"]', 1, true) ~= nil, early)

            approve_workspace(workspace, outside, "m2-external-workspace")
            test.is_true(sessions.listed(outside).workspace)

            local desk = sessions.structured(sessions.tool_call(outside, "workspace",
                {operation = "desktop_create", title = "External", workspace = workspace, key = "ext-desk"}))
            test.eq(desk.existing, false)
            local win = sessions.structured(sessions.tool_call(outside, "workspace",
                {operation = "window_open", desktop = desk.desktop, app = PROBE, key = "ext-win"}))
            test.eq(win.existing, false)
            local again = sessions.structured(sessions.tool_call(outside, "workspace",
                {operation = "window_open", desktop = desk.desktop, app = PROBE, key = "ext-win"}))
            test.eq(again.window, win.window)
            test.eq(again.existing, true)

            local cross = refusal(sessions.tool_call(insider, "workspace", {operation = "window_close", window = win.window}))
            test.is_true(cross:find("was not opened by this agent", 1, true) ~= nil, cross)
            test.is_true(running(tostring(win.window)))

            harness.value(external.revoke(client_id, workspace))
            local after_revoke = refusal(sessions.tool_call(outside, "workspace", {operation = "list"}))
            test.is_true(after_revoke:find("revoked", 1, true) ~= nil, after_revoke)

            call("close", {id = win.window, force = true})
            wait_closed(tostring(win.window))
            close_desktops({tostring(desk.desktop)})
        end)

        test.it("gives an installed app neither the tool's function nor the node operations it calls", function()
            local workspace = harness.isolated("m2-app")
            local definition = assert(application.definition(PROBE))
            local actor = assert(application.actor(workspace, "m2-app", definition, 1))
            local scope = assert(application.scope(definition, workspace))
            test.is_true(scope:evaluate(actor, "funcs.call", "bee.node.binding:workspace") ~= "allow")
            for _, op in ipairs({"list", "instances", "workspace_add", "desktop_create", "desktop_rename", "desktop_workspace", "open", "move", "close"}) do
                test.is_true(scope:evaluate(actor, "bee.hive.call.node." .. op, node()) ~= "allow", op)
            end
        end)
    end)
end
return test.run_cases(define_tests)

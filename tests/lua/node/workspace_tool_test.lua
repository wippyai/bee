-- MIT. An agent arranges the person's workspace with the workspace tool: it
-- asks for bee.node:workspace once, the person approves it once, and one setup
-- adds two folders, three desktops and a window on each. Running the same setup
-- again changes nothing. The agent closes only the windows it opened; without
-- the trait, after it is revoked, or as an installed app, nothing changes.
local test = require("test")
local json = require("json")
local system = require("system")
local uuid = require("uuid")
local bounds = require("bounds")
local client = require("client")
local application = require("application")
local desktops = require("desktops")
local harness = require("harness")
local sessions = require("stock_session")
type Object = {[string]: unknown}

local PROBE = "bee.tests.node:probe_app"
local AGENTS = "bee.harness.app:app"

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

-- counts is what the node holds: its workspaces, desktops and windows.
local function counts(): (integer, integer, integer)
    local listed = call("list", {})
    return #assert(bounds.array(listed.workspaces, 4096)), #assert(bounds.array(listed.desktops, 4096)),
        #assert(bounds.array(listed.running, 4096))
end

type Setup = {folders: {string}, desktops: {string}, windows: {string}}

-- setup is the agent's one script: two folders, three desktops and a window
-- on each, the last one showing a session.
local function setup(session: Object, base: string): Setup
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

            local requested = sessions.structured(sessions.tool_call(session, "session", {operation = "request_access",
                idempotency_key = "m2-workspace", traits = {"bee.node:workspace"}, reason = "Arrange your desktops"}))
            local asked = harness.approve(workspace, requested.approval_id)
            test.is_true(tostring(json.encode(asked.prompt)):find("Arrange folders, desktops and windows", 1, true) ~= nil,
                tostring(json.encode(asked.prompt)))
            test.eq(sessions.structured(sessions.tool_call(session, "session", {operation = "access_status",
                approval_id = requested.approval_id})).status, "granted")
            test.is_true(sessions.listed(session).workspace)

            local before_folders, before_desktops, before_windows = counts()
            local first = setup(session, base)
            local folders, desktop_count, windows = counts()
            test.eq(folders, before_folders + 2)
            test.eq(desktop_count, before_desktops + 3)
            test.eq(windows, before_windows + 3)

            local second = setup(session, base)
            test.eq(json.encode(second), json.encode(first))
            local again_folders, again_desktops, again_windows = counts()
            test.eq(again_folders, folders)
            test.eq(again_desktops, desktop_count)
            test.eq(again_windows, windows)

            local function tool(arguments: Object): Object
                return sessions.structured(sessions.tool_call(session, "workspace", arguments))
            end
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
            local still = false
            for _, raw in ipairs(assert(bounds.array(call("list", {}).running, 4096))) do
                if assert(bounds.object(raw)).id == persons then still = true end
            end
            test.is_true(still, "the agent closed the person's window")
            test.eq(tool({operation = "window_close", window = first.windows[1]}).window, first.windows[1])

            for _, offered in ipairs({"desktop_close", "workspace_remove", "answer", "attach"}) do
                local refused = refusal(sessions.tool_call(session, "workspace", {operation = offered}))
                test.is_true(refused:find("operation", 1, true) ~= nil, refused)
            end

            call("close", {id = persons, force = true})
            for _, window in ipairs(first.windows) do call("close", {id = window, force = true}) end
            for _, desktop in ipairs(first.desktops) do assert(desktops.close(desktop)) end
        end)

        test.it("refuses the next call once the person revokes the trait", function()
            local workspace = harness.isolated("m2-revoked")
            local session = sessions.open(workspace, "m2-revoked-agent")
            local requested = sessions.structured(sessions.tool_call(session, "session", {operation = "request_access",
                idempotency_key = "m2-revoked", traits = {"bee.node:workspace"}, reason = "Arrange your desktops"}))
            harness.approve(workspace, requested.approval_id)
            sessions.structured(sessions.tool_call(session, "session", {operation = "access_status", approval_id = requested.approval_id}))
            sessions.structured(sessions.tool_call(session, "workspace", {operation = "list"}))
            local person = harness.person(workspace)
            local listed = harness.value(harness.reply(person:call("bee.approvals.binding:grant", {operation = "list", workspace_id = workspace})))
            local revoked = 0
            for _, raw in ipairs(assert(bounds.array(listed.grants, 64))) do
                local grant = assert(bounds.object(raw))
                if grant.approval_id == requested.approval_id and grant.state == "active" then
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

        test.it("gives an installed app neither the tool's function nor the node operations it calls", function()
            local workspace = harness.isolated("m2-app")
            local definition = assert(application.definition(PROBE))
            local actor = assert(application.actor(workspace, "m2-app", definition, 1))
            local scope = assert(application.scope(definition, workspace))
            test.is_true(scope:evaluate(actor, "funcs.call", "bee.node.binding:workspace") ~= "allow")
            for _, op in ipairs({"workspace_add", "desktop_create", "desktop_rename", "desktop_workspace", "open", "move", "close"}) do
                test.is_true(scope:evaluate(actor, "bee.hive.call.node." .. op, node()) ~= "allow", op)
            end
        end)
    end)
end
return test.run_cases(define_tests)

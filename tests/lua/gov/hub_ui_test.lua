-- MIT. Hub application installation through the Library viewport.
local test = require("test")
local process = require("process")
local channel = require("channel")
local time = require("time")
local tty = require("tty")
local funcs = require("funcs")
local application = require("application")
local harness = require("harness")
local bounds = require("bounds")
local env = require("env")
local client = require("client")
local system = require("system")
local uuid = require("uuid")

type Window = {view: tty.Viewport, pid: string, events: Channel<process.Event>, workspace: string}
local function screen(view: tty.Viewport): string
    local shown = view:snapshot()
    return shown and (table.concat(shown.rows, "\n"):gsub("\27%[[0-9;]*m", "")) or ""
end
local function await(view: tty.Viewport, needle: string, selected: boolean?, within: string?, absent: boolean?)
    local updates = assert(view:updates())
    local deadline = time.after(within or "60s")
    local function ready(): boolean
        local shown = screen(view)
        local content = selected and (shown:match("\n(›[^\n]+)") or "") or shown
        return (content:find(needle, 1, true) ~= nil) ~= (absent == true) and shown:find("Working…", 1, true) == nil
    end
    while not ready() do
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        if selected.channel == deadline then error("missing " .. needle .. " in:\n" .. screen(view)) end
    end
end
local function key(view: tty.Viewport, letter: string, kind: string?)
    assert(view:send({type = "key", key = letter, key_type = kind or "runes", action = "press"}))
end
local function open(): Window
    local added = assert(client.call(assert(system.node.id()), "workspace_add",
        {path = assert(env.get("bee.env:machine_home")) .. "/hub-ui-" .. uuid.v7()}))
    local workspace = assert(bounds.id(added.workspace))
    local view = assert(tty.viewport({width = 160, height = 45}))
    local definition = assert(application.definition("bee.apps.library.app:app"))
    local actor = assert(application.actor(workspace, "library-ui", definition, 1))
    local events = assert(process.events())
    local pid = assert(process.with_options({terminal = assert(view:grant())}):with_context({["bee.workspace_id"] = workspace})
        :with_actor(actor):with_scope(assert(application.scope(definition, workspace))):spawn_monitored(
        "bee.apps.library.app:app", "bee:workers", {workspace = {id = workspace}}))
    return {view = view, pid = tostring(pid), events = events, workspace = workspace}
end
local function close(window: Window)
    assert(process.cancel(window.pid, "Hub UI test complete"))
    local deadline = time.after("10s")
    while true do
        local selected = channel.select({window.events:case_receive(), deadline:case_receive()})
        assert(selected.ok and selected.channel == window.events, "Library does not exit")
        if selected.value.kind == process.event.EXIT and tostring(selected.value.from) == window.pid then break end
    end
    window.view:close()
end
local function details(window: Window)
    await(window.view, "LIBRARY")
    key(window.view, "", "tab")
    await(window.view, "Shared")
    key(window.view, "h")
    key(window.view, "/")
    await(window.view, "Type to edit")
    key(window.view, "progress")
    key(window.view, "", "enter")
    await(window.view, "Progress")
    local cursor, target = 0, 0
    for row, raw in ipairs(assert(window.view:snapshot()).rows) do
        local text = raw:gsub("\27%[[0-9;]*m", "")
        if text:sub(1, #"›") == "›" then cursor = row end
        if text:find("Progress", 1, true) then target = row end
    end
    assert(cursor > 0 and target > 0, "Progress row is unavailable")
    for _ = 1, math.abs(target - cursor) do key(window.view, "", target > cursor and "down" or "up") end
    await(window.view, "Progress", true)
    key(window.view, "", "enter")
    await(window.view, "fixture README unavailable")
    key(window.view, "i")
    await(window.view, "Action install")
end
local function inbox(workspace: string): {unknown}
    local actor = assert(application.actor(workspace, "hub-ui-inbox", assert(application.definition("bee.approvals.inbox.app:app")), 1))
    local raw, problem = funcs.new():with_actor(actor):call("bee.approvals.binding:feed_snapshot", {workspace_id = workspace})
    return assert(bounds.array(harness.value(harness.reply(raw, problem)).items, 64))
end
local function define_tests()
    test.describe("Library Hub key flow", function()
        test.it("opens missing update parameters in the existing typed form and reviews after submit", function()
            local window = open()
            local ok, failure = pcall(function()
                details(window)
                key(window.view, "v")
                await(window.view, "2.0.0")
                key(window.view, "", "down")
                key(window.view, "", "down")
                key(window.view, "u")
                await(window.view, "Installed settings loaded")
                key(window.view, "p")
                await(window.view, "app.progress:label [string] required · Missing")
                await(window.view, "Default: Progress")
                key(window.view, "", "enter")
                await(window.view, "Edit app.progress:label")
                key(window.view, "Updated progress")
                key(window.view, "", "enter")
                await(window.view, "Field saved")
                key(window.view, "p")
                key(window.view, "t")
                await(window.view, "Verdict ready")
                test.eq(#inbox(window.workspace), 0)
            end)
            close(window)
            if not ok then error(tostring(failure)) end
        end)
        test.it("records the keyboard review once and requests exactly one activation approval", function()
            local window = open()
            local ok, failure = pcall(function()
                details(window)
                key(window.view, "e")
                await(window.view, "app.progress:title [string]")
                await(window.view, "Default: Progress")
                key(window.view, "", "enter")
                await(window.view, "Edit app.progress:title")
                for _ = 1, 8 do key(window.view, "", "backspace") end
                key(window.view, "Team progress")
                key(window.view, "", "enter")
                await(window.view, "Field saved")
                key(window.view, "p")
                key(window.view, "t")
                await(window.view, "Verdict ready")
                await(window.view, "pending migrations 2")
                test.eq(#inbox(window.workspace), 0)
                key(window.view, "", "enter")
                await(window.view, "Waiting for your approval")
                await(window.view, "Approval waits in Needs you")
                local items = inbox(window.workspace)
                test.eq(#items, 2)
                local item: {[string]: unknown}? = nil
                local confirmed: {[string]: unknown}? = nil
                for _, raw in ipairs(items) do
                    local value = assert(bounds.object(assert(bounds.object(raw)).value))
                    local proposal = assert(bounds.object(value.proposal))
                    if proposal.ref == "bee.approvals:confirmation" then
                        test.is_nil(confirmed)
                        confirmed = value
                    else
                        test.is_nil(item)
                        item = value
                    end
                end
                assert(confirmed)
                test.eq(confirmed.state, "decided")
                test.eq(confirmed.decision, "approved")
                test.eq(assert(bounds.object(confirmed.contract)).presentation, "inline")
                local records = assert(bounds.object(confirmed.lifecycle_records))
                local decisions = assert(bounds.array(records.decisions, 8))
                test.eq(#decisions, 1)
                local assurance = tostring(assert(bounds.object(decisions[1])).assurance_json)
                test.is_true(assurance:find('"gesture":"enter"', 1, true) ~= nil)
                test.eq(#assert(bounds.array(records.grants, 8)), 0)
                assert(item)
                test.eq(item.state, "pending")
                local proposal = assert(bounds.object(item.proposal))
                local payload = assert(bounds.object(proposal.payload))
                test.eq(#assert(bounds.array(payload.migrations, 8)), 2)
                harness.answer(window.workspace, item.approval_id, "denied")
                harness.drain()
                await(window.view, "Waiting for your approval", false, "1s", true)
            end)
            close(window)
            if not ok then error(tostring(failure)) end
        end)
        test.it("shows a failed plan in the status line and Technical", function()
            local window = open()
            local ok, failure = pcall(function()
                details(window)
                key(window.view, "", "down")
                await(window.view, "Version 9.0.0")
                key(window.view, "p")
                await(window.view, "BLOCKED:")
                await(window.view, "Changes could not be read")
                local shown = assert(window.view:snapshot())
                test.is_true(shown.rows[#shown.rows - 1]:find("BLOCKED:", 1, true) ~= nil)
                key(window.view, "t")
                await(window.view, "Last result: BLOCKED:")
                test.eq(#inbox(window.workspace), 0)
            end)
            close(window)
            if not ok then error(tostring(failure)) end
        end)
        test.it("previews without writes, enforces workspace authorization, and fails closed on changed artifact", function()
            local workspace = harness.isolated("hub-preview")
            local other_workspace = harness.isolated("hub-preview-other")
            local preview = harness.library(workspace, {
                operation = "preview_hub", workspace_id = workspace,
                component = "bee/progress", version = "1.0.0",
                parameters = {{name = "app.progress:title", value = "Team progress"}},
            })
            local value = harness.value(preview)
            test.eq(value.ready, true)
            test.eq(value.pending_migrations, 2)
            local digest = assert(bounds.digest_hex(value.artifact_digest))

            -- Preview must not write install state or file any approval.
            local absent = harness.library(workspace, {operation = "get", workspace_id = workspace, slot = "hub:bee/progress"})
            test.eq(absent.ok, false)
            test.eq(assert(bounds.object(absent.error)).code, "NOT_FOUND")
            test.eq(#inbox(workspace), 0)

            -- Changed artifact digest is denied on both preview and confirmation install.
            local wrong_digest = digest == string.rep("a", 64) and string.rep("b", 64) or string.rep("a", 64)
            local changed_preview = harness.library(workspace, {
                operation = "preview_hub", workspace_id = workspace,
                component = "bee/progress", version = "1.0.0",
                parameters = {{name = "app.progress:title", value = "Team progress"}},
                artifact_digest = wrong_digest,
            })
            test.eq(changed_preview.ok, false)
            test.eq(assert(bounds.object(changed_preview.error)).code, "CONFLICT")

            local changed_install = harness.library(workspace, {
                operation = "install_hub", workspace_id = workspace,
                component = "bee/progress", version = "1.0.0",
                parameters = {{name = "app.progress:title", value = "Team progress"}},
                artifact_digest = wrong_digest,
            })
            test.eq(changed_install.ok, false)
            test.eq(assert(bounds.object(changed_install.error)).code, "CONFLICT")

            local bad_digest = harness.library(workspace, {
                operation = "install_hub", workspace_id = workspace,
                component = "bee/progress", version = "1.0.0",
                artifact_digest = "not-a-digest",
            })
            test.eq(bad_digest.ok, false)
            test.eq(assert(bounds.object(bad_digest.error)).code, "INVALID")

            local still_absent = harness.library(workspace, {operation = "get", workspace_id = workspace, slot = "hub:bee/progress"})
            test.eq(still_absent.ok, false)
            test.eq(assert(bounds.object(still_absent.error)).code, "NOT_FOUND")
            test.eq(#inbox(workspace), 0)

            -- Cross-workspace preview is denied by authorize_workspace.
            local definition = assert(application.definition("bee.apps.library.app:app"))
            local actor = assert(application.actor(workspace, "hub-preview-cross", definition, 1))
            local scope = assert(application.scope(definition, workspace))
            local cross_ws = harness.reply(funcs.new():with_actor(actor):with_scope(scope):call("bee.gov:destination_call", {
                operation = "preview_hub", workspace_id = other_workspace,
                component = "bee/progress", version = "1.0.0",
            }))
            test.eq(cross_ws.ok, false)
            test.eq(assert(bounds.object(cross_ws.error)).code, "DENIED")
        end)
    end)
end
return test.run_cases(define_tests)

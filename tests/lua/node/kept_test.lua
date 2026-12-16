-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local channel = require("channel")
local system = require("system")
local time = require("time")
local sql = require("sql")
local registry = require("registry")
local events = require("events")
local uuid = require("uuid")
local client = require("client")
local NODE = "bee.node.service:owner_service"
local PROBE = "bee.tests.node:probe_app"
local REMOVABLE = "bee.tests.node:removable_app"

local function call(op: string, args: {[string]: unknown}): {[string]: unknown}
    return assert(client.call(assert(system.node.id()), op, args))
end

local function kept(id: string): boolean
    local db = assert(sql.get("bee:db"))
    local rows = assert(db:query("SELECT id FROM bee_node_instances WHERE id = ?", {id}))
    db:release()
    return rows[1] ~= nil
end

local function next_event(events: unknown, kind: string, id: string): client.Event
    local inbox = events :: channel.Channel
    local deadline = time.after("10s")
    while true do
        local selected = channel.select({inbox:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline and selected.ok, "node did not announce " .. kind .. " " .. id)
        local event = client.event(selected.value:payload():data())
        if event and event.kind == kind and (event.id == id or (event.instance and event.instance.id == id)) then return event end
    end
end

local function service(updates: events.Subscription, target: string)
    local deadline = time.after("5s")
    while true do
        local state = assert(system.supervisor.state(NODE))
        if state.status == target or (target == "stopped" and state.desired == "stopped" and state.status == "exited") then return end
        local selected = channel.select({updates:channel():case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline and selected.ok, "node service did not become " .. target)
    end
end

-- restart stops the node owner service and starts it again, returning once
-- the new owner is ready.
local function restart()
    local updates = assert(events.subscribe("supervisor", "service.update"))
    assert(events.send("supervisor", "service.stop", NODE))
    service(updates, "stopped")
    local ready = assert(process.listen("bee.test.node.ready", {message = true}))
    assert(process.registry.register("bee.test.node.ready"))
    assert(events.send("supervisor", "service.start", NODE))
    assert((ready:receive()))
    process.registry.unregister("bee.test.node.ready")
    process.unlisten(ready)
    updates:close()
end

local function running(state: client.State, id: string): boolean
    for _, instance in ipairs(state.running) do
        if instance.id == id then return true end
    end
    return false
end

local function define_tests()
    test.describe("Kept windows of apps that are no longer installed", function()
        test.it("settles a kept window whose app is gone on restore and reopens the rest", function()
            local before = assert(client.state(call("watch", {})))
            local desktop = tostring(before.desktop)
            local opened = call("open", {app = PROBE, desktop = desktop})
            local reopened = tostring(opened.id)
            local previous = tostring(opened.pid)
            local gone = tostring(uuid.v7())
            local db = assert(sql.get("bee:db"))
            local workspace = assert(db:query("SELECT workspace_id FROM bee_node_desktops WHERE id = ?", {desktop}))[1].workspace_id
            assert(db:execute("INSERT INTO bee_node_instances (id, desktop_id, workspace_id, app, args, created_at) VALUES (?, ?, ?, ?, ?, ?)",
                {gone, desktop, workspace, "bee.tests.node:uninstalled_app", "{}", "2000-01-01T00:00:00Z"}))
            db:release()
            call("leave", {})
            restart()
            -- The stopped owner service leaves its app processes to the node
            -- process, which outlives it only in this fixture.
            process.cancel(previous)
            local after = assert(client.state(call("watch", {})))
            test.neq(after.owner, before.owner)
            test.is_false(kept(gone), "the kept window of an uninstalled app stays recorded")
            test.is_false(running(after, gone))
            test.is_true(kept(reopened))
            test.is_true(running(after, reopened), "the remaining kept window does not reopen")
            local inbox = assert(process.listen(client.EVENTS, {message = true}))
            call("close", {id = reopened})
            next_event(inbox, "closed", reopened)
            process.unlisten(inbox)
            call("leave", {})
        end)

        test.it("answers an agent's repeated desktop and window requests with what the first made, across a restart", function()
            local state = assert(client.state(call("watch", {})))
            local workspace = tostring(state.home)
            local agent = "bs:tests:" .. tostring(uuid.v7())
            local created = call("desktop_create", {workspace = workspace, title = "Agent setup", opener = agent, request = "setup-desktop"})
            test.eq(created.existing, false)
            local desktop = tostring(created.desktop)
            local opened = call("open", {app = PROBE, desktop = desktop, opener = agent, request = "setup-window"})
            local window = tostring(opened.id)
            test.eq(opened.opener, agent)
            local other = call("desktop_create", {workspace = workspace, title = "Agent setup", opener = "bs:tests:other", request = "setup-desktop"})
            test.neq(other.desktop, desktop, "another agent's request with the same key took this agent's desktop")
            test.eq(call("desktop_create", {workspace = workspace, title = "Renamed by the person", opener = agent, request = "setup-desktop"}).desktop, desktop)
            call("leave", {})
            local previous = tostring(opened.pid)
            restart()
            process.cancel(previous)
            call("watch", {})
            local again = call("desktop_create", {workspace = workspace, title = "Agent setup", opener = agent, request = "setup-desktop"})
            test.eq(again.desktop, desktop)
            test.eq(again.existing, true)
            local reopened = call("open", {app = PROBE, desktop = desktop, opener = agent, request = "setup-window"})
            test.eq(reopened.id, window)
            test.eq(reopened.existing, true)
            local refused, refusal = client.call(assert(system.node.id()), "close", {id = window, opener = "bs:tests:other"})
            test.is_nil(refused)
            test.is_true(tostring(refusal):find("was not opened by this agent", 1, true) ~= nil, tostring(refusal))
            local inbox = assert(process.listen(client.EVENTS, {message = true}))
            call("close", {id = window, force = true, opener = agent})
            next_event(inbox, "closed", window)
            process.unlisten(inbox)
            call("leave", {})
            local db = assert(sql.get("bee:db"))
            assert(db:execute("DELETE FROM bee_node_desktops WHERE id IN (?, ?)", {desktop, tostring(other.desktop)}))
            db:release()
        end)

        test.it("ends the kept window of an app uninstalled while it runs", function()
            local inbox = assert(process.listen(client.EVENTS, {message = true}))
            local state = assert(client.state(call("watch", {})))
            local entry = assert(registry.get(PROBE))
            entry.id = REMOVABLE
            entry.meta.application.title = "Removable"
            local install = assert(registry.snapshot()):changes()
            assert(install:create(entry))
            assert(install:apply())
            local id = tostring(call("open", {app = REMOVABLE, desktop = state.desktop}).id)
            next_event(inbox, "opened", id)
            test.is_true(kept(id))
            local removal = assert(registry.snapshot()):changes()
            assert(removal:delete(REMOVABLE))
            assert(removal:apply())
            next_event(inbox, "closed", id)
            test.is_false(kept(id), "the kept window of an uninstalled app stays recorded")
            test.is_false(running(assert(client.state(call("list", {}))), id))
            process.unlisten(inbox)
            call("leave", {})
        end)
    end)
end
return test.run_cases(define_tests)

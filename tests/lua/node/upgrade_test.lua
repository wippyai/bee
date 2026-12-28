-- SPDX-License-Identifier: MIT

local test = require("test")
local process = require("process")
local sql = require("sql")
local channel = require("channel")
local system = require("system")
local tty = require("tty")
local registry = require("registry")
local eventbus = require("events")
local appearance = require("appearance")
local client = require("client")

local PROBE = "bee.tests.node:probe_app"
local OWNER = "bee.node.service:owner"

local function call(op: string, args: {[string]: unknown}): {[string]: unknown}
    local value, err = client.call(assert(system.node.id()), op, args)
    if not value then error(op .. ": " .. tostring(err)) end
    return value
end

local function next_event(inbox: unknown, kind: string): client.Event
    local events = inbox :: channel.Channel
    while true do
        local selected = channel.select({events:case_receive()})
        assert(selected.ok, "node observation closed before " .. kind)
        local event = client.event(selected.value:payload():data())
        if event and event.kind == kind then return event end
    end
end

local function rows_until(view: tty.Viewport, text: string): boolean
    local updates = assert(view:updates())
    while true do
        local snapshot = view:snapshot()
        if snapshot and snapshot.rows[1] and snapshot.rows[1]:find(text, 1, true) then return true end
        local selected = channel.select({updates:case_receive()})
        assert(selected.ok, "viewport update stream closed")
    end
end

-- commit_owner commits changes that give the owner the entry's source, and
-- returns once the owner serves from it: a changed source upgrades the owner,
-- whose start it announces.
local function commit_owner(changes: registry.Changes, entry: registry.Entry)
    local current = assert(registry.get(OWNER))
    local upgrades = (current.data :: {[string]: unknown}).source ~= (entry.data :: {[string]: unknown}).source
    local ready = assert(process.listen("bee.test.node.ready", {message = true}))
    assert(process.registry.register("bee.test.node.ready"))
    assert(changes:update(entry))
    assert(changes:apply())
    if upgrades then assert(channel.select({ready:case_receive()}).ok, "owner upgrade observation closed") end
    assert(process.registry.unregister("bee.test.node.ready"))
    process.unlisten(ready)
end

-- edit_owner applies a change to the owner's source, which makes the running
-- owner outdated.
local function edit_owner()
    local snapshot = assert(registry.snapshot())
    local entry = assert(snapshot:get(OWNER))
    local data = entry.data :: {[string]: unknown}
    local changed: {[string]: unknown} = {}
    for key, value in pairs(data) do changed[key] = value end
    changed.source = tostring(data.source) .. "\n-- edited\n"
    commit_owner(snapshot:changes(), {id = OWNER, kind = entry.kind, meta = entry.meta, data = changed})
end

local function define_tests()
    test.describe("owner upgrade", function()
        test.it("finishes an applied revision restart across an owner upgrade", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local stopping = assert(process.listen("bee.test.probe.stopping", {message = true}))
            local before = assert(client.state(call("watch", {})))
            local retained: {[string]: boolean} = {}
            for _, instance in ipairs(before.running) do retained[instance.id] = true end
            local opened = call("open", {app = PROBE, desktop = before.desktop,
                args = {exit_controller = tostring(process.pid())}})
            local id, pid = tostring(opened.id), tostring(opened.pid)
            while next_event(events, "opened").id ~= id do end
            local view = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
            test.is_true(rows_until(view, "theme "))
            local original = assert(registry.get(PROBE))
            local owner = assert(registry.get(OWNER))
            local changed = assert(registry.get(PROBE))
            changed.meta.application.revision = "upgrade-restart"
            local changes = assert(registry.snapshot()):changes()
            assert(changes:update(changed))
            assert(changes:apply())
            local passed, problem = pcall(function()
                assert(eventbus.send("bee.attention", "application.applied", before.home, {component = "bee.tests.node"}))
                local selected = channel.select({stopping:case_receive()})
                assert(selected.ok, "application stop observation closed")
                test.eq(tostring(selected.value:from()), pid)
                edit_owner()
                assert(process.send(pid, "bee.test.probe.exit", {}))
                local reopened = next_event(events, "moved")
                test.eq(reopened.id, id)
                test.neq(reopened.instance and reopened.instance.pid, pid)
            end)
            local after = assert(client.state(call("list", {})))
            local waiting: {[string]: boolean} = {}
            for _, instance in ipairs(after.running) do
                if not retained[instance.id] then
                    waiting[instance.id] = true
                    assert(process.terminate(instance.pid))
                end
            end
            while next(waiting) do waiting[tostring(next_event(events, "closed").id)] = nil end
            local restore = assert(registry.snapshot()):changes()
            assert(restore:update(original))
            commit_owner(restore, owner)
            view:close()
            process.unlisten(stopping)
            process.unlisten(events)
            if not passed then error(tostring(problem)) end
        end)

        test.it("keeps an app's pending question across a code change", function()
            local before = assert(client.state(call("watch", {})))
            local opened = call("open", {app = "bee.tests.node:broker_probe", desktop = before.desktop,
                args = {arguments = {"accept", "Name?"}}})
            local id = tostring(opened.id)
            local function question(): client.Dialog?
                for _, item in ipairs(assert(client.state(call("list", {}))).dialogs) do
                    if item.id == id then return item end
                end
                return nil
            end
            local dialogs = assert(process.listen(client.EVENTS, {message = true}))
            while not question() do
                assert(channel.select({dialogs:case_receive()}).ok, "dialog observation closed")
            end
            process.unlisten(dialogs)
            local asked = assert(question())
            local owner = assert(registry.get(OWNER))

            edit_owner()

            local kept = assert(question())
            test.eq(kept.request_id, asked.request_id)
            test.eq(kept.title, "Name?")
            call("close", {id = id, force = true})
            commit_owner(assert(registry.snapshot()):changes(), owner)
        end)

        test.it("keeps its process, apps, viewports and watchers across a code change", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local before = assert(client.state(call("watch", {})))
            local opened = call("open", {app = PROBE, desktop = before.desktop})
            local id = tostring(opened.id)
            local view = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
            local owner = assert(registry.get(OWNER))
            local db = assert(sql.get("bee:db"))
            local actor = "bee.application:" .. before.home .. ":" .. id
            local original_alias = assert(db:query("SELECT stable, active FROM bee_thread_app_alias WHERE instance = ?", {actor}))
            test.eq(#original_alias, 1)

            edit_owner()

            local retained_alias = assert(db:query("SELECT stable, active FROM bee_thread_app_alias WHERE instance = ?", {actor}))
            test.eq(#retained_alias, 1)
            test.eq(retained_alias[1].stable, original_alias[1].stable)
            test.eq(retained_alias[1].active, 1)
            db:release()
            local after = assert(client.state(call("list", {})))
            test.eq(after.owner, before.owner)
            local running = false
            for _, instance in ipairs(after.running) do
                if instance.id == id then running = true end
            end
            test.is_true(running)

            local themes = call("themes", {}).themes :: {{[string]: unknown}}
            local target = tostring(themes[1].id)
            if target == after.appearance.theme.id then target = tostring(themes[2].id) end
            call("appearance", {theme = target})
            test.eq((next_event(events, "appearance").appearance or appearance.defaults()).theme.id, target)
            test.is_true(rows_until(view, "theme " .. target))

            call("close", {id = id})
            test.eq(next_event(events, "closed").id, id)
            view:close()
            process.unlisten(events)
            commit_owner(assert(registry.snapshot()):changes(), owner)
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

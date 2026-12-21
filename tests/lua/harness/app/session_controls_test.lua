-- SPDX-License-Identifier: MIT
-- Deleting a session from Agents asks once and deletes it with its history,
-- which stays when its thread is shared, and a deleted session's windows close
-- so the node never reopens them. Renaming a session from Agents names it.
-- A session row's actions open from a right click on it or Shift+F10.
-- A reload of the session list keeps the selection on the selected session
-- and never discards a key pressed while it runs.
local test = require("test")
local tty = require("tty")
local system = require("system")
local time = require("time")
local channel = require("channel")
local client = require("client")
local registry = require("registry")
local process = require("process")
local funcs = require("funcs")
local events = require("events")
local bounds = require("bounds")
local owner = require("owner")

local function call(operation: string, request: {[string]: unknown}): {[string]: unknown}
    return assert(client.call(assert(system.node.id()), operation, request))
end
local function await(viewport: tty.Viewport, needle: string, absent: string?): string
    local updates = assert(viewport:updates())
    local deadline = time.after("10s")
    while true do
        local snapshot = viewport:snapshot()
        local shown = snapshot and tty.text.plain(table.concat(snapshot.rows, "\n")) or ""
        local flat = shown:gsub("%s+", " ")
        if flat:find(needle, 1, true) and (not absent or not flat:find(absent, 1, true)) then return flat end
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "Agents screen did not show " .. needle .. "\n" .. shown)
    end
end
local function key(viewport: tty.Viewport, kind: string, value: string?)
    assert(viewport:send({type = "key", action = "press", key_type = kind, key = value or ""}))
end
-- click presses and releases button on the cell where text starts.
local function click(viewport: tty.Viewport, text: string, button: string)
    local snapshot = assert(viewport:snapshot())
    for y, row in ipairs(snapshot.rows) do
        local plain = tty.text.plain(row)
        local at = plain:find(text, 1, true)
        if at then
            local x = tty.text.width(plain:sub(1, at - 1)) + 1
            assert(viewport:send({type = "mouse", action = "press", button = button, x = x, y = y}))
            assert(viewport:send({type = "mouse", action = "release", button = button, x = x, y = y}))
            return
        end
    end
    error("the screen does not show " .. text)
end
-- event waits for the kind of event about the instance id; events about
-- other instances, such as an earlier case's closing window, pass by.
local function event(events: channel.Channel<process.Message>, kind: string, id: string): {[string]: unknown}
    local deadline = time.after("10s")
    while true do
        local selected = channel.select({events:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "no " .. kind .. " event for " .. id)
        local data = bounds.object(selected.value:payload():data())
        if data and data.kind == kind and data.id == id then return data end
    end
end
-- swap makes the node's sessions owner binding the default for body, listing
-- and removing through the removable owner.
local function swap(body: () -> ())
    local originals: {registry.Entry} = {}
    local changes = assert(registry.snapshot()):changes()
    for _, ref in ipairs({"bee.tests.threads.sessions:fake_owner", "bee.threads.sessions.binding:owner_binding"}) do
        originals[#originals + 1] = assert(registry.get(ref))
        local entry = assert(registry.get(ref))
        local data = assert(bounds.object(entry.data))
        local node_owner = ref:find("bee.threads", 1, true) == 1
        for _, contract in ipairs(assert(bounds.array(data.contracts, 2))) do
            local selected = assert(bounds.object(contract))
            selected.default = node_owner
            local methods = assert(bounds.object(selected.methods))
            if node_owner then
                methods.list = "bee.tests.harness.app:removable_list"
                methods.get = "bee.tests.harness.app:removable_get"
                methods.history = "bee.tests.harness.app:removable_history"
                methods.remove = "bee.tests.harness.app:removable_remove"
                methods.rename = "bee.tests.harness.app:removable_rename"
            end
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
local WAITING = "bee.test.harness.app.waiting"
-- settled sends a barrier through the window's own loop and returns once the
-- window has handled it and every read it started has completed.
local function settled(waiting: channel.Channel<process.Message>, token: string)
    assert(events.send("bee.sessions.peers", "barrier", token))
    while true do
        local state = bounds.object(assert(waiting:receive()):payload():data())
        if state and state.barrier == token and state.loading == false and state.busy == false then return end
    end
end
-- counted returns the notices that reached the inbox since the last count; a
-- marker sent last follows every earlier notice.
local function counted(inbox: channel.Channel<process.Message>, topic: string): integer
    assert(process.send(tostring(process.pid()), topic, {marker = true}))
    local seen = 0
    while true do
        local payload = bounds.object(assert(inbox:receive()):payload():data())
        if payload and payload.marker == true then return seen end
        seen = seen + 1
    end
end
-- marked waits until the session row under the selection marker shows title
-- and returns the plain rows of that frame and the marked row.
local function marked(viewport: tty.Viewport, title: string): ({string}, string)
    local updates = assert(viewport:updates())
    local deadline = time.after("10s")
    while true do
        local rows: {string} = {}
        local row = ""
        for _, raw in ipairs(assert(viewport:snapshot()).rows) do
            local plain = tty.text.plain(raw)
            rows[#rows + 1] = plain
            if plain:find("›", 1, true) and plain:find(" agent", 1, true) then row = plain end
        end
        if row:find(title, 1, true) then return rows, row end
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "the selection is not on " .. title .. ": " .. row .. "\n" .. table.concat(rows, "\n"))
    end
end
-- listed_order returns the owner's session titles in the order the frame
-- shows them.
local function listed_order(rows: {string}): {string}
    local order: {string} = {}
    for _, row in ipairs(rows) do
        for _, title in ipairs({"Doomed agent", "Kept agent", "Shared agent"}) do
            if row:find(title, 1, true) then order[#order + 1] = title end
        end
    end
    return order
end
-- opened waits for the session read that opening a session makes and
-- returns the session it read.
local function opened_session(reads: channel.Channel<process.Message>): string
    local read = channel.select({reads:case_receive(), time.after("10s"):case_receive()})
    assert(read.channel == reads, "Enter did not open a session")
    return tostring(assert(bounds.object(read.value:payload():data())).session)
end
local function define_tests()
    test.describe("Agents session removal", function()
        test.it("asks before removing, keeps the session on Escape and removes it once on Enter", function()
            assert(process.registry.register(owner.WAITER))
            local removals = assert(process.listen("bee.tests.harness.app.remove", {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    key(viewport, "runes", "d")
                    local asked_screen = await(viewport, "Delete Doomed agent and its history?")
                    test.contains(asked_screen, "Enter deletes · Esc cancels · its agent stops first")
                    key(viewport, "esc")
                    local kept = await(viewport, "Doomed agent", "Delete Doomed agent and its history?")
                    test.is_nil((kept:find("Deleting session", 1, true)))
                    key(viewport, "runes", "d")
                    await(viewport, "Delete Doomed agent and its history?")
                    key(viewport, "enter")
                    local asked = channel.select({removals:case_receive(), time.after("10s"):case_receive()})
                    assert(asked.channel == removals, "Enter did not remove the session")
                    local request = assert(bounds.object(asked.value:payload():data()))
                    test.eq(request.session, owner.DOOMED)
                    test.eq(request.history, true)
                    test.not_nil(request.operation_key)
                    assert(process.registry.register(owner.MARKER))
                    assert(process.send(tostring(asked.value:from()), "bee.tests.harness.app.recorded", {}))
                    test.contains(await(viewport, "Kept agent", "Doomed agent"), "Kept agent")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                process.registry.unregister(owner.MARKER)
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(removals)
            process.registry.unregister(owner.WAITER)
        end)
        test.it("shows a listed session's details and its access on other bees on Ctrl+D without asking to delete it", function()
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    assert(viewport:send({type = "key", action = "press", key_type = "runes", key = "d", ctrl = true}))
                    local shown = await(viewport, "SESSION DETAILS")
                    test.contains(shown, "Session: " .. owner.DOOMED)
                    test.contains(shown, "Access on other bees: none")
                    test.is_nil((shown:find("Delete Doomed agent", 1, true)))
                    key(viewport, "esc")
                    await(viewport, "SESSIONS", "SESSION DETAILS")
                    key(viewport, "f10")
                    test.contains(await(viewport, "MORE ACTIONS"), "Ctrl+D Details")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
        end)
        test.it("reads nothing for a barrier and reads the list once for a session change", function()
            assert(process.registry.register(owner.LISTENER))
            assert(process.registry.register(WAITING))
            local listed = assert(process.listen("bee.tests.harness.app.listed", {message = true}))
            local waiting = assert(process.listen(WAITING, {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    settled(waiting, "first")
                    test.eq(counted(listed, "bee.tests.harness.app.listed"), 1)
                    settled(waiting, "quiet")
                    test.eq(counted(listed, "bee.tests.harness.app.listed"), 0)
                    assert(events.send("bee.sessions.peers", "peer", "peer-node"))
                    settled(waiting, "changed")
                    test.eq(counted(listed, "bee.tests.harness.app.listed"), 1)
                    settled(waiting, "after")
                    test.eq(counted(listed, "bee.tests.harness.app.listed"), 0)
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(waiting)
            process.unlisten(listed)
            process.registry.unregister(WAITING)
            process.registry.unregister(owner.LISTENER)
        end)
        test.it("reads the open conversation once for a change of its session and not for a barrier", function()
            assert(process.registry.register(owner.READER))
            assert(process.registry.register(WAITING))
            local reads = assert(process.listen("bee.tests.harness.app.read", {message = true}))
            local waiting = assert(process.listen(WAITING, {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    key(viewport, "enter")
                    await(viewport, "Ready for work")
                    settled(waiting, "opened")
                    counted(reads, "bee.tests.harness.app.read")
                    settled(waiting, "quiet")
                    test.eq(counted(reads, "bee.tests.harness.app.read"), 0)
                    assert(events.send("bee.sessions.peers", "local", "node"))
                    settled(waiting, "changed")
                    test.eq(counted(reads, "bee.tests.harness.app.read"), 1)
                    settled(waiting, "after")
                    test.eq(counted(reads, "bee.tests.harness.app.read"), 0)
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(waiting)
            process.unlisten(reads)
            process.registry.unregister(WAITING)
            process.registry.unregister(owner.READER)
        end)
        test.it("keeps the removal prompt on screen while the session list reloads", function()
            assert(process.registry.register(owner.LISTENER))
            local listed = assert(process.listen("bee.tests.harness.app.listed", {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    key(viewport, "runes", "d")
                    await(viewport, "Delete Doomed agent and its history?")
                    -- A session change announced while the prompt shows
                    -- reloads the list; the first list is the window's own.
                    local first = channel.select({listed:case_receive(), time.after("20s"):case_receive()})
                    assert(first.channel == listed, "the session list did not load")
                    assert(events.send("bee.sessions.peers", "local", "node"))
                    local reloaded = channel.select({listed:case_receive(), time.after("20s"):case_receive()})
                    assert(reloaded.channel == listed, "the session list did not reload")
                    test.contains(await(viewport, "Doomed agent"), "Delete Doomed agent and its history?")
                    key(viewport, "esc")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(listed)
            process.registry.unregister(owner.LISTENER)
        end)
        test.it("offers no choice that keeps the history: H leaves the question open and Enter deletes both", function()
            assert(process.registry.register(owner.WAITER))
            local removals = assert(process.listen("bee.tests.harness.app.remove", {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local id = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop}).id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    key(viewport, "runes", "d")
                    await(viewport, "Delete Doomed agent and its history?")
                    key(viewport, "runes", "h")
                    local early = channel.select({removals:case_receive(), time.after("1s"):case_receive()})
                    test.is_false(early.channel == removals, "H answered the deletion")
                    test.contains(await(viewport, "Doomed agent"), "Delete Doomed agent and its history?")
                    key(viewport, "enter")
                    local asked = channel.select({removals:case_receive(), time.after("10s"):case_receive()})
                    assert(asked.channel == removals, "Enter did not delete the session")
                    local request = assert(bounds.object(asked.value:payload():data()))
                    test.eq(request.session, owner.DOOMED)
                    test.eq(request.history, true)
                    assert(process.registry.register(owner.MARKER))
                    assert(process.send(tostring(asked.value:from()), "bee.tests.harness.app.recorded", {}))
                    await(viewport, "Kept agent", "Doomed agent")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                process.registry.unregister(owner.MARKER)
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(removals)
            process.registry.unregister(owner.WAITER)
        end)
        test.it("says a shared thread keeps its history and deletes only the session", function()
            assert(process.registry.register(owner.WAITER))
            local removals = assert(process.listen("bee.tests.harness.app.remove", {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local id = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop}).id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Shared agent")
                    key(viewport, "down")
                    key(viewport, "down")
                    key(viewport, "runes", "d")
                    local shown = await(viewport, "Delete Shared agent?")
                    test.contains(shown, "Other sessions, apps or peers share its thread")
                    test.contains(shown, "so its history stays")
                    test.is_nil((shown:find("and its history?", 1, true)))
                    key(viewport, "runes", "h")
                    local early = channel.select({removals:case_receive(), time.after("1s"):case_receive()})
                    test.is_false(early.channel == removals, "H removed the history of a shared thread")
                    key(viewport, "enter")
                    local asked = channel.select({removals:case_receive(), time.after("10s"):case_receive()})
                    assert(asked.channel == removals, "Enter did not remove the session")
                    local request = assert(bounds.object(asked.value:payload():data()))
                    test.eq(request.session, owner.SHARED)
                    test.is_nil(request.history)
                    assert(process.send(tostring(asked.value:from()), "bee.tests.harness.app.recorded", {}))
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(removals)
            process.registry.unregister(owner.WAITER)
        end)
        test.it("closes every Agents window showing a removed session and keeps the others", function()
            swap(function()
                local events = assert(process.listen(client.EVENTS, {message = true}))
                local state = assert(client.state(call("watch", {})))
                local doomed_ref = "bs:" .. assert(system.node.id()) .. ":" .. state.home .. ":doomed"
                local kept_ref = "bs:" .. assert(system.node.id()) .. ":" .. state.home .. ":kept"
                local doomed = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop, args = {arguments = {"--session", doomed_ref}}}).id)
                local kept = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop, args = {arguments = {"--session", kept_ref}}}).id)
                local ok, failure = pcall(function()
                    local raw, err = funcs.call("bee.harness.binding:forget_session_windows", {session = doomed_ref, thread_id = "thread-doomed", owner_id = "bee.test.owner"})
                    if err then error(tostring(err)) end
                    local reply = assert(bounds.object(raw))
                    test.is_true(reply.ok == true)
                    local closed = assert(bounds.array(assert(bounds.object(reply.value)).closed, 8))
                    test.eq(#closed, 1)
                    test.eq(closed[1], doomed)
                    event(events, "closed", doomed)
                    local running = false
                    for _, item in ipairs(assert(bounds.array(call("instances", {app = "bee.harness.app:app"}).instances, 64))) do
                        local instance = assert(bounds.object(item))
                        if instance.id == kept then running = true end
                        test.is_false(instance.id == doomed)
                    end
                    test.is_true(running)
                end)
                for _, id in ipairs({doomed, kept}) do
                    for _, item in ipairs(assert(bounds.array(call("instances", {app = "bee.harness.app:app"}).instances, 64))) do
                        if assert(bounds.object(item)).id == id then call("close", {id = id, force = true}) end
                    end
                end
                call("leave", {})
                process.unlisten(events)
                if not ok then error(tostring(failure)) end
            end)
        end)
    end)
    test.describe("Agents session row actions", function()
        test.it("opens a session's actions on a right click and deletes it with its history after confirming", function()
            assert(process.registry.register(owner.WAITER))
            local removals = assert(process.listen("bee.tests.harness.app.remove", {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local id = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop}).id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    local listed = await(viewport, "Kept agent")
                    test.is_nil((listed:find("X Close", 1, true)))
                    test.contains(listed, "Shift+F10 actions")
                    click(viewport, "Kept agent", "right")
                    local opened = await(viewport, "Delete…")
                    test.contains(opened, "Rename…")
                    test.contains(opened, "Close")
                    click(viewport, "Delete…", "left")
                    await(viewport, "Delete Kept agent and its history?")
                    key(viewport, "enter")
                    local asked = channel.select({removals:case_receive(), time.after("10s"):case_receive()})
                    assert(asked.channel == removals, "Enter did not delete the session")
                    local request = assert(bounds.object(asked.value:payload():data()))
                    test.eq(request.session, owner.KEPT)
                    test.eq(request.history, true)
                    assert(process.send(tostring(asked.value:from()), "bee.tests.harness.app.recorded", {}))
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(removals)
            process.registry.unregister(owner.WAITER)
        end)
        test.it("opens the selected session's actions on Shift+F10 and renames it from the menu", function()
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local id = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop}).id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Shared agent")
                    key(viewport, "down")
                    assert(viewport:send({type = "key", action = "press", key_type = "f10", key = "", shift = true}))
                    await(viewport, "Rename…")
                    key(viewport, "runes", "e")
                    await(viewport, "Rename Kept agent:")
                    key(viewport, "esc")
                    await(viewport, "Kept agent", "Rename Kept agent:")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
        end)
    end)
    test.describe("Agents session rename", function()
        test.it("renames the selected session on E, and an empty name returns the automatic title", function()
            assert(process.registry.register(owner.WAITER))
            local renames = assert(process.listen("bee.tests.harness.app.rename", {message = true}))
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local id = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop}).id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Doomed agent")
                    key(viewport, "runes", "e")
                    await(viewport, "Rename Doomed agent:")
                    key(viewport, "esc")
                    await(viewport, "Doomed agent", "Rename Doomed agent:")
                    key(viewport, "runes", "e")
                    await(viewport, "Rename Doomed agent:")
                    assert(viewport:send({type = "paste", text = "Release"}))
                    assert(viewport:send({type = "key", action = "press", key_type = "space", key = " "}))
                    assert(viewport:send({type = "key", action = "press", key_type = "runes", key = "C", shift = true}))
                    for _, letter in ipairs({"h", "e", "c", "k", "s"}) do key(viewport, "runes", letter) end
                    await(viewport, "Rename Doomed agent: Release Checks")
                    key(viewport, "enter")
                    local asked = channel.select({renames:case_receive(), time.after("10s"):case_receive()})
                    assert(asked.channel == renames, "Enter did not rename the session")
                    local request = assert(bounds.object(asked.value:payload():data()))
                    test.eq(request.session, owner.DOOMED)
                    test.eq(request.name, owner.NAME)
                    assert(process.registry.register(owner.RENAMED))
                    assert(process.send(tostring(asked.value:from()), "bee.tests.harness.app.recorded", {}))
                    await(viewport, owner.NAME, "Doomed agent")
                    key(viewport, "runes", "e")
                    await(viewport, "Rename " .. owner.NAME .. ": " .. owner.NAME)
                    assert(viewport:send({type = "key", action = "press", key_type = "rune", key = "u", ctrl = true}))
                    key(viewport, "enter")
                    local cleared = channel.select({renames:case_receive(), time.after("10s"):case_receive()})
                    assert(cleared.channel == renames, "Enter did not clear the name")
                    test.eq(assert(bounds.object(cleared.value:payload():data())).name, "")
                    process.registry.unregister(owner.RENAMED)
                    assert(process.send(tostring(cleared.value:from()), "bee.tests.harness.app.recorded", {}))
                    await(viewport, "Doomed agent", owner.NAME)
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                process.registry.unregister(owner.RENAMED)
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(renames)
            process.registry.unregister(owner.WAITER)
        end)
    end)
    test.describe("Agents session list reloads", function()
        -- reloading opens a window on the node's sessions with the test
        -- receiving session reads and the window's waiting states, runs body,
        -- and releases a list still held.
        local function reloading(body: (tty.Viewport, channel.Channel<process.Message>, channel.Channel<process.Message>, channel.Channel<process.Message>) -> ())
            assert(process.registry.register(owner.READER))
            assert(process.registry.register(WAITING))
            local reads = assert(process.listen("bee.tests.harness.app.read", {message = true}))
            local waiting = assert(process.listen(WAITING, {message = true}))
            local held = assert(process.listen("bee.tests.harness.app.held", {message = true}))
            local holding: {string} = {}
            swap(function()
                local state = assert(client.state(call("watch", {})))
                local id = tostring(call("open", {app = "bee.harness.app:app", desktop = state.desktop}).id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "Shared agent")
                    settled(waiting, "listed")
                    body(viewport, waiting, reads, held)
                end)
                process.registry.unregister(owner.HOLDER)
                process.registry.unregister(owner.REORDERED)
                while true do
                    local pending = channel.select({held:case_receive(), default = true})
                    if pending.default then break end
                    holding[#holding + 1] = tostring(pending.value:from())
                end
                for _, list in ipairs(holding) do process.send(list, "bee.tests.harness.app.release", {}) end
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(held)
            process.unlisten(waiting)
            process.unlisten(reads)
            process.registry.unregister(WAITING)
            process.registry.unregister(owner.READER)
        end
        -- hold makes the window reload while its session list is held and
        -- returns the held list's process.
        local function hold(held: channel.Channel<process.Message>): string
            assert(process.registry.register(owner.HOLDER))
            assert(events.send("bee.sessions.peers", "local", "node"))
            local list = channel.select({held:case_receive(), time.after("10s"):case_receive()})
            assert(list.channel == held, "the session list did not reload")
            return tostring(list.value:from())
        end
        test.it("opens the selected session on Enter pressed while the list reloads", function()
            reloading(function(viewport, _waiting, reads, held)
                local list = hold(held)
                key(viewport, "down")
                key(viewport, "enter")
                test.eq(opened_session(reads), owner.KEPT)
                await(viewport, "Ready for work")
                process.registry.unregister(owner.HOLDER)
                assert(process.send(list, "bee.tests.harness.app.release", {}))
            end)
        end)
        test.it("keeps the selected session selected when a reload reorders the list", function()
            reloading(function(viewport, waiting, reads, _held)
                key(viewport, "down")
                local before, row = marked(viewport, "Kept agent")
                test.eq(table.concat(listed_order(before), ","), "Doomed agent,Kept agent,Shared agent")
                assert(row:find("›Kept agent", 1, true), row)
                assert(process.registry.register(owner.REORDERED))
                assert(events.send("bee.sessions.peers", "local", "node"))
                settled(waiting, "reordered")
                local after, kept = marked(viewport, "Kept agent")
                test.eq(table.concat(listed_order(after), ","), "Kept agent,Doomed agent,Shared agent")
                assert(kept:find("›Kept agent", 1, true), kept)
                key(viewport, "enter")
                test.eq(opened_session(reads), owner.KEPT)
            end)
        end)
        test.it("opens the session the cursor moved to while a reload reordered the list", function()
            reloading(function(viewport, waiting, reads, held)
                assert(process.registry.register(owner.REORDERED))
                local list = hold(held)
                key(viewport, "down")
                local during, row = marked(viewport, "Kept agent")
                test.eq(table.concat(listed_order(during), ","), "Doomed agent,Kept agent,Shared agent")
                assert(row:find("›Kept agent", 1, true), row)
                process.registry.unregister(owner.HOLDER)
                assert(process.send(list, "bee.tests.harness.app.release", {}))
                settled(waiting, "reordered")
                local after, kept = marked(viewport, "Kept agent")
                test.eq(table.concat(listed_order(after), ","), "Kept agent,Doomed agent,Shared agent")
                assert(kept:find("›Kept agent", 1, true), kept)
                key(viewport, "enter")
                test.eq(opened_session(reads), owner.KEPT)
            end)
        end)
    end)
end
return test.run_cases(define_tests)

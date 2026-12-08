-- SPDX-License-Identifier: MIT
local test = require("test")
local tty = require("tty")
local system = require("system")
local time = require("time")
local channel = require("channel")
local client = require("client")
local registry = require("registry")
local process = require("process")
local bounds = require("bounds")
local funcs = require("funcs")

local function call(operation: string, request: {[string]: unknown}): {[string]: unknown}
    return assert(client.call(assert(system.node.id()), operation, request))
end
local function await(viewport: tty.Viewport, needle: string, absent: string?, present: string?): string
    local updates = assert(viewport:updates())
    local deadline = time.after("10s")
    while true do
        local snapshot = viewport:snapshot()
        local shown = snapshot and tty.text.plain(table.concat(snapshot.rows, "\n")) or ""
        if shown:find(needle, 1, true) and (not absent or not shown:find(absent, 1, true))
            and (not present or shown:find(present, 1, true)) then return shown end
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "Agents screen did not show " .. needle .. "\n" .. shown)
    end
end
local function key(viewport: tty.Viewport, kind: string, value: string?)
    assert(viewport:send({type = "key", action = "press", key_type = kind, key = value or ""}))
end
-- swap makes the node's sessions owner and catalog the defaults for body;
-- with held, the catalog lists the test definition and opening it calls held.
local function swap(held: string?, body: () -> (), held_list: string?)
    local originals: {registry.Entry} = {}
    local changes = assert(registry.snapshot()):changes()
    for _, ref in ipairs({"bee.tests.threads.sessions:fake_owner", "bee.tests.threads.sessions:fake_catalog_owner", "bee.threads.sessions.binding:owner_binding", "bee.threads.sessions.binding:catalog_binding"}) do
        originals[#originals + 1] = assert(registry.get(ref))
        local entry = assert(registry.get(ref))
        local data = assert(bounds.object(entry.data))
        for _, contract in ipairs(assert(bounds.array(data.contracts, 2))) do
            local selected = assert(bounds.object(contract))
            selected.default = ref:find("bee.threads", 1, true) ~= nil
            local methods = assert(bounds.object(selected.methods))
            if held and ref == "bee.threads.sessions.binding:owner_binding" then methods.open = held end
            if held_list and ref == "bee.threads.sessions.binding:owner_binding" then methods.list = held_list end
            if held and ref == "bee.threads.sessions.binding:catalog_binding" then methods.list = "bee.tests.threads.sessions:fake_held_catalog" end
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
    test.describe("Agent launch feedback", function()
        test.it("shows the launch frame from the keypress while the session opens", function()
            assert(process.registry.register("bee.tests.threads.sessions.held_open"))
            local held = assert(process.listen("bee.tests.held_open.held", {message = true}))
            swap("bee.tests.threads.sessions:fake_held_open", function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local opener: string? = nil
                local ok, failure = pcall(function()
                    assert(viewport:resize(120, 40))
                    await(viewport, "SESSIONS")
                    key(viewport, "runes", "p")
                    await(viewport, "Held", "Loading profiles")
                    key(viewport, "enter")
                    await(viewport, "START AGENT")
                    key(viewport, "enter")
                    local waiting = channel.select({held:case_receive(), time.after("10s"):case_receive()})
                    assert(waiting.channel == held, "the session open did not start")
                    opener = tostring(waiting.value:from())
                    local shown = await(viewport, "Starting Agent", "PROFILES", "Opening session")
                    test.contains(shown, "Opening session")
                    process.send(tostring(opener), "bee.tests.held_open.resume", {})
                    opener = nil
                    test.contains(await(viewport, "held open refused", "Starting Agent", "PROFILES"), "Held")
                end)
                if opener then process.send(opener, "bee.tests.held_open.resume", {}) end
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
            process.unlisten(held)
            process.registry.unregister("bee.tests.threads.sessions.held_open")
        end)
    end)
    test.describe("Profile editor driver row", function()
        test.it("reads the sessions again only on its own schedule while a read is still running", function()
            assert(process.registry.register("bee.tests.threads.sessions.held_list"))
            local called = assert(process.listen("bee.tests.held_list.called", {message = true}))
            swap(nil, function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local ok, failure = pcall(function()
                    local first = channel.select({called:case_receive(), time.after("10s"):case_receive()})
                    assert(first.ok and first.value, "the sessions read did not start")
                    -- Five of the window's own ticks pass while the read is held.
                    assert(channel.select({time.after("6500ms"):case_receive()}).ok)
                    process.send(tostring(first.value:from()), "bee.tests.held_list.resume", {})
                    local again = channel.select({called:case_receive(), time.after("1500ms"):case_receive()})
                    test.eq(again.channel == called, false)
                end)
                call("close", {id = id})
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end, "bee.tests.threads.sessions:fake_held_list")
        end)
        test.it("changes the driver without discarding the draft and says what starts from defaults", function()
            swap(nil, function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "SESSIONS")
                    key(viewport, "runes", "p")
                    await(viewport, "PROFILES", "Loading profiles")
                    await(viewport, "Claude Code")
                    key(viewport, "runes", "n")
                    await(viewport, "NEW AGENT PROFILE")
                    assert(viewport:send({type = "key", action = "press", key_type = "runes", key = "p", ctrl = true}))
                    await(viewport, "Driver:")
                    key(viewport, "down")
                    key(viewport, "down")
                    key(viewport, "runes", "reviewer")
                    await(viewport, "Role: reviewer")
                    key(viewport, "up")
                    key(viewport, "enter")
                    local shown = await(viewport, "Driver changed to", nil, "Role: reviewer")
                    test.contains(shown, "start from its defaults")
                    test.contains(shown, "Advanced")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
        end)
    end)
    test.describe("Applying an allowance", function()
        test.it("keeps its confirmation on screen across the list's own refreshes until a key is pressed", function()
            swap(nil, function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local prior: {[string]: boolean} = {}
                for _, instance in ipairs(state.running) do prior[instance.id] = true end
                local ok, failure = pcall(function()
                    assert(viewport:resize(140, 40))
                    await(viewport, "SESSIONS")
                    local workspace = ""
                    for _, desktop in ipairs(state.desktops) do if desktop.id == state.desktop then workspace = desktop.workspace end end
                    local granted = assert(funcs.call("bee.threads.sessions.binding:allowance", {operation = "grant", peer = "fixture-peer-node",
                        workspace_id = workspace, scope = "message"}))
                    test.is_true(assert(bounds.object(granted)).ok)
                    key(viewport, "f10")
                    await(viewport, "Allowances")
                    key(viewport, "enter")
                    await(viewport, "AGENT ALLOWANCES", nil, "another machine · message · until you revoke it")
                    key(viewport, "enter")
                    key(viewport, "down")
                    key(viewport, "enter")
                    key(viewport, "tab"); key(viewport, "tab"); key(viewport, "tab")
                    key(viewport, "enter")
                    key(viewport, "down")
                    key(viewport, "enter")
                    assert(viewport:send({type = "key", action = "press", key_type = "runes", key = "s", ctrl = true}))
                    local updates = assert(viewport:updates())
                    local settled = time.after("4s")
                    local listed = false
                    while true do
                        local shown = tty.text.plain(table.concat(assert(viewport:snapshot()).rows, "\n"))
                        if shown:find("SESSIONS", 1, true) and not shown:find("AGENT ALLOWANCES", 1, true) then
                            listed = true
                            test.contains(shown, "another machine may no longer use sessions here")
                        end
                        local selected = channel.select({updates:case_receive(), settled:case_receive()})
                        if selected.channel == settled then break end
                    end
                    test.is_true(listed)
                    time.sleep("3s")
                    test.contains(tty.text.plain(table.concat(assert(viewport:snapshot()).rows, "\n")), "another machine may no longer use sessions here")
                    key(viewport, "down")
                    await(viewport, "SESSIONS", "may no longer use sessions here")
                end)
                call("close", {id = id})
                viewport:close()
                for _, instance in ipairs(assert(client.state(call("list", {}))).running) do
                    if instance.app == "bee.approvals.inbox.app:app" and not prior[instance.id] then call("close", {id = instance.id}) end
                end
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
        end)
    end)
    test.describe("Agent profile search", function()
        test.it("filters typed rune chunks and erases a complete Unicode character", function()
            swap(nil, function()
                local state = assert(client.state(call("watch", {})))
                local opened = call("open", {app = "bee.harness.app:app", desktop = state.desktop})
                local id = tostring(opened.id)
                local viewport = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
                local ok, failure = pcall(function()
                    assert(viewport:resize(120, 40))
                    await(viewport, "SESSIONS")
                    key(viewport, "runes", "p")
                    await(viewport, "PROFILES", "Loading profiles")
                    key(viewport, "runes", "u")
                    await(viewport, "Claude")
                    key(viewport, "runes", "/")
                    await(viewport, "Search:")
                    key(viewport, "runes", "cod")
                    key(viewport, "runes", "ex")
                    test.contains(await(viewport, "Search: codex", "Claude", "Codex CLI"), "Codex CLI")
                    key(viewport, "runes", "é")
                    await(viewport, "Search: codexé", "Codex CLI")
                    key(viewport, "backspace")
                    test.contains(await(viewport, "Search: codex", "codexé", "Codex CLI"), "Codex CLI")
                    key(viewport, "esc")
                    key(viewport, "esc")
                    await(viewport, "SESSIONS")
                end)
                call("close", {id = id})
                viewport:close()
                call("leave", {})
                if not ok then error(tostring(failure)) end
            end)
        end)
    end)
end
return test.run_cases(define_tests)

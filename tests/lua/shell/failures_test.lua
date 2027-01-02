-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local channel = require("channel")
local system = require("system")
local time = require("time")
local tty = require("tty")
local funcs = require("funcs")
local events = require("events")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local model = require("model")
local menu = require("menu")
local failures = require("failures")
local render = require("render")
local appearance = require("appearance")
local display_state = require("display_state")
local actions = require("actions")
local input = require("input")
local layout = require("layout")

local SENTINEL = "sk-bee-sentinel-panel-41f7"

local function frame_text(rows: {string}): string
    return (table.concat(rows, "\n"):gsub("\27%[[0-9;]*m", ""))
end

local function drawn(panel: failures.Panel): string
    return frame_text(failures.draw(96, 26, appearance.defaults(), panel).rows)
end

-- The node shell's own display state.
local function display(own: boolean?): display_state.State
    local surface: any = {}
    local state = display_state.new("n1", nil, nil, surface, 100, 30, "d1", own ~= false)
    state.desktops = {{id = "d1", title = "Desktop 1", workspace = "w1", shown = true},
        {id = "d2", title = "Desktop 2", workspace = "w1", shown = false}}
    return state
end

local function window(state: display_state.State): model.Window?
    for _, win in ipairs(display_state.scene(state).windows) do
        if win.id == model.FAILURES then return win end
    end
    return nil
end

local function beside(state: display_state.State, id: string)
    display_state.set_scene(state, model.add(display_state.scene(state), id, id, "Terminal"))
    local order = display_state.order(state)
    order[#order + 1] = id
end

local function composed(state: display_state.State): {string}
    display_state.fit(state)
    local frame = render.draw(display_state.scene(state), display_state.order(state), state.contents, nil, nil, "", "Workspace",
        appearance.defaults(), {own = display_state.shows_failures(state)})
    local rows: {string} = {}
    for index, row in ipairs(frame.rows) do rows[index] = frame_text({row}) end
    return rows
end

local function press(state: display_state.State, name: string, alt: boolean?, ctrl: boolean?)
    input.on_input(state, {type = "key", key = name, key_type = #name == 1 and "runes" or name, alt = alt == true,
        ctrl = ctrl == true, shift = false, action = "press"})
end

local function press_at(state: display_state.State, x: integer, y: integer)
    for _, action in ipairs({"press", "release"}) do
        input.on_input(state, {type = "mouse", x = x, y = y, button = "left", action = action, alt = false, ctrl = false, shift = false})
    end
end

local function entry(label: string, cause: string): failures.Entry
    return {kind = "attempt", id = label, label = label, reason = "it raised an unexpected error", cause = cause,
        truncated = false, recorded_at = 1798400000000}
end

local function screen(view: tty.Viewport): string
    local snapshot = view:snapshot()
    if not snapshot then return "" end
    return frame_text(snapshot.rows)
end

local function key(view: tty.Viewport, name: string)
    assert(view:send({type = "key", key = name, key_type = #name == 1 and "runes" or name, action = "press"}))
end

-- Clicks the first cell of label on the shown screen.
local function click(view: tty.Viewport, shown: string, label: string)
    local y = 0
    for row in (shown .. "\n"):gmatch("(.-)\n") do
        y = y + 1
        local at = row:find(label, 1, true)
        if at then
            assert(view:send({type = "mouse", x = tty.text.width(row:sub(1, at - 1)) + 1, y = y, button = "left", action = "press"}))
            return
        end
    end
    error("the screen does not show " .. label)
end

-- Right-clicks the empty desktop.
local function context(view: tty.Viewport)
    assert(view:send({type = "mouse", x = 99, y = 29, button = "right", action = "press"}))
end

type Shell = {view: tty.Viewport, pid: string, updates: channel.Channel<unknown>, seen: {string}}
local function started(command: string, ...: unknown): Shell
    local meta = assert(bounds.object(assert(registry.get(command)).meta))
    local declared = assert(bounds.object(assert(bounds.object(meta.command)).security))
    local policies: {security.Policy} = {}
    for _, name in ipairs(assert(bounds.array(declared.policies, 32))) do
        policies[#policies + 1] = assert(security.policy(tostring(name)))
    end
    local view = assert(tty.viewport({width = 100, height = 30}))
    local updates = assert(view:updates())
    local pid = assert(process.with_options({terminal = assert(view:grant())})
        :with_actor(security.new_actor("bee.shell")):with_scope(security.new_scope(policies))
        :spawn_monitored(command, "bee:workers", ...))
    local seen: {string} = {}
    local shell: Shell = {view = view, pid = tostring(pid), updates = updates, seen = seen}
    return shell
end

local function shows(shell: Shell, text: string): string
    local deadline = time.after("10s")
    while true do
        local current = screen(shell.view)
        table.insert(shell.seen, current)
        if current:find(text, 1, true) then return current end
        local selected = channel.select({shell.updates:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "the screen does not show " .. text .. "\n" .. current)
        assert(selected.ok, "display update stream closed")
    end
end

local function stop(shell: Shell)
    local lifecycle = assert(process.events())
    assert(process.cancel(shell.pid))
    while true do
        local event = assert((lifecycle:receive()))
        if event.kind == process.event.EXIT and tostring(event.from) == shell.pid then break end
    end
    shell.view:close()
end

local function record(id: string, label: string, cause: string)
    local reply, problem = funcs.call("bee.diagnostics:record", {kind = "attempt", id = id, stage = "raise", label = label,
        reason = "it raised an unexpected error", cause = cause})
    assert(not problem, tostring(problem))
    test.eq(assert(bounds.object(reply)).ok, true)
end

local function define_tests()
    test.describe("Recent failures", function()
        test.it("shows what failed, the fixed reason and the raw cause of the selected entry", function()
            local panel = failures.new()
            failures.loaded(panel, {entry("Claude · Reviewer", "first cause " .. SENTINEL), entry("Codex", "second cause")}, nil)
            local text = drawn(panel)
            test.contains(text, "Esc/Ctrl+W close")
            test.contains(text, "Claude · Reviewer · it raised an unexpected error")
            test.contains(text, "Codex · it raised an unexpected error")
            test.contains(text, "first cause " .. SENTINEL)
            test.is_nil((text:find("second cause", 1, true)))
            failures.respond(panel, 100, 30, {type = "key", key_type = "down", action = "press"})
            test.contains(drawn(panel), "second cause")
            test.is_true(failures.respond(panel, 100, 30, {type = "key", key_type = "esc", action = "press"}))
        end)
        test.it("shows each entry's identity beside its title, without invisible formatting characters", function()
            local hidden = "\226\128\174\226\129\166\226\129\167\226\129\168\226\129\169"
            local first, second = entry("Relay" .. hidden, "cause" .. hidden .. "text"), entry("Codex", "other")
            first.id, first.kind, first.reason = "bee.test:relay", "service", "it" .. hidden .. " failed"
            second.id = "attempt:0123456789abcdef"
            local panel = failures.new()
            failures.loaded(panel, {first, second}, nil)
            local text = drawn(panel)
            for _, mark in ipairs({"\226\128\174", "\226\129\166", "\226\129\167", "\226\129\168", "\226\129\169"}) do
                test.is_nil((text:find(mark, 1, true)))
            end
            test.contains(text, "bee.test:relay  Relay · it failed")
            test.contains(text, "attempt:0123456789abcdef  Codex · it raised an unexpected error")
            test.contains(text, "service bee.test:relay")
            test.contains(text, "causetext")
        end)
        test.it("shortens a long identity between characters", function()
            local long = entry("Codex", "cause")
            long.id = string.rep("é", 15) .. "z"
            local panel = failures.new()
            failures.loaded(panel, {long}, nil)
            test.contains(drawn(panel), string.rep("é", 6) .. "…" .. string.rep("é", 3) .. "z  Codex")
        end)
        test.it("says diagnostics are unavailable when the store cannot be used", function()
            local panel = failures.new()
            failures.loaded(panel, {}, failures.UNAVAILABLE)
            local text = drawn(panel)
            test.contains(text, "Diagnostics are unavailable")
            test.is_nil((text:find("Nothing has failed", 1, true)))
        end)
        test.it("strips control sequences and scrolls a long cause", function()
            local lines: {string} = {"start \27]52;c;injected\7 \27[2J end \194\155 done"}
            for index = 1, 60 do lines[#lines + 1] = "line " .. tostring(index) end
            local panel = failures.new()
            failures.loaded(panel, {entry("Codex", table.concat(lines, "\n"))}, nil)
            local rows = failures.draw(96, 26, appearance.defaults(), panel).rows
            local raw = table.concat(rows, "\n")
            test.is_nil((raw:find("\27]52", 1, true)))
            test.is_nil((raw:find("\27[2J", 1, true)))
            test.is_nil((raw:find("\7", 1, true)))
            test.is_nil((raw:find("\194\155", 1, true)))
            test.is_nil((frame_text(rows):find("line 60", 1, true)))
            for _ = 1, 10 do failures.respond(panel, 96, 26, {type = "key", key_type = "pgdown", action = "press"}) end
            test.contains(drawn(panel), "line 60")
        end)
        test.it("scrolls the cause with the arrows when one entry is kept", function()
            local lines: {string} = {}
            for index = 1, 60 do lines[#lines + 1] = "line " .. tostring(index) end
            local panel = failures.new()
            failures.loaded(panel, {entry("Codex", table.concat(lines, "\n"))}, nil)
            test.is_nil((drawn(panel):find("line 30", 1, true)))
            for _ = 1, 20 do failures.respond(panel, 96, 26, {type = "key", key_type = "down", action = "press"}) end
            test.contains(drawn(panel), "line 30")
        end)
        test.it("is one framed window of the node's own display, titled, with the window controls and its own tab", function()
            local state = display()
            beside(state, "term")
            actions.invoke(state, "failures")
            actions.invoke(state, "failures")
            local scene = display_state.scene(state)
            test.eq(#scene.windows, 2)
            test.eq(scene.focus, model.FAILURES)
            test.eq(table.concat(display_state.order(state), ","), "term," .. model.FAILURES)
            local win = assert(window(state))
            test.eq(win.mode, "floating")
            test.is_true(win.bounds.width < 100 and win.bounds.height < 29)
            local rows = composed(state)
            local top = rows[win.bounds.y]
            test.contains(top, "Recent failures")
            test.contains(top, " − ")
            test.contains(top, " □ ")
            test.contains(top, " × ")
            test.contains(rows[1], "Recent failures")
            test.contains(rows[1], "Terminal")
            test.contains(table.concat(rows, "\n"), "Esc/Ctrl+W close")
        end)
        test.it("moves the highlight with Alt+Tab and keeps the window beside the others", function()
            local state = display()
            beside(state, "term")
            actions.invoke(state, "failures")
            press(state, "tab", true)
            test.eq(display_state.scene(state).focus, "term")
            press(state, "tab", true)
            test.eq(display_state.scene(state).focus, model.FAILURES)
            test.not_nil(window(state))
        end)
        test.it("minimizes, maximizes, restores and closes as a window does", function()
            local function opened(): display_state.State
                local state = display()
                beside(state, "term")
                actions.invoke(state, "failures")
                return state
            end
            local state = opened()
            press(state, "f11")
            test.eq(assert(window(state)).mode, "fullscreen")
            press(state, "f11")
            test.eq(assert(window(state)).mode, "floating")
            press(state, "f9", true)
            test.eq(assert(window(state)).mode, "minimized")
            test.eq(display_state.scene(state).focus, "term")
            actions.invoke(state, "failures")
            test.eq(assert(window(state)).mode, "floating")
            test.eq(display_state.scene(state).focus, model.FAILURES)
            local closes: {(display_state.State) -> ()} = {
                function(held: display_state.State) press(held, "esc") end,
                function(held: display_state.State) press(held, "w", false, true) end,
                function(held: display_state.State)
                    local win = assert(window(held))
                    for _, control in ipairs(layout.controls(win, win.bounds)) do
                        if control.action == "close" then press_at(held, control.x + 1, control.y) end
                    end
                end,
            }
            for _, close in ipairs(closes) do
                local held = opened()
                close(held)
                test.is_nil(window(held))
                test.is_nil(held.failures)
                test.eq(table.concat(display_state.order(held), ","), "term")
                test.eq(display_state.scene(held).focus, "term")
            end
        end)
        test.it("stays on its desktop across a desktop switch and moves to the desktop it is opened on", function()
            local state = display()
            actions.invoke(state, "failures")
            actions.show(state, "d2")
            test.is_nil(window(state))
            actions.show(state, "d1")
            test.not_nil(window(state))
            actions.show(state, "d2")
            actions.invoke(state, "failures")
            test.not_nil(window(state))
            actions.show(state, "d1")
            test.is_nil(window(state))
        end)
        test.it("opens no window and draws no cause on a display that is not the node's own", function()
            local state = display(false)
            actions.invoke(state, "failures")
            test.is_nil(window(state))
            test.is_nil(state.failures)
            local away = display()
            actions.invoke(away, "failures")
            failures.loaded(assert(away.failures), {entry("Codex", "refused " .. SENTINEL)}, nil)
            test.contains(table.concat(composed(away), "\n"), SENTINEL)
            away.target = "n2"
            display_state.detach(away)
            test.is_nil((table.concat(composed(away), "\n"):find(SENTINEL, 1, true)))
        end)
        test.it("shows nothing of the failures on the node's shell while it shows another node", function()
            record("panel-away", "Away Driver", "refused " .. SENTINEL)
            local node = assert(system.node.id())
            local away = started("bee.shell:main", {target = "bee-elsewhere", origin = node, desktop = "desk",
                scenes = {}, orders = {}, windows = {}, welcomed = true, appearance = appearance.defaults(), inputs = {}})
            local ok, problem = pcall(function()
                shows(away, " BEE ")
                assert(events.send("bee.attention", "service.failed", "test:service", {service = "test:service"}))
                record("panel-away-later", "Away Driver", "refused " .. SENTINEL)
                key(away.view, "f4")
                key(away.view, "f1")
                shows(away, "Exit")
                for _, seen in ipairs(away.seen) do
                    test.is_nil((seen:find(SENTINEL, 1, true)))
                    test.is_nil((seen:find("! Failure", 1, true)))
                    test.is_nil((seen:find("Recent failures", 1, true)))
                end
            end)
            stop(away)
            assert(ok, tostring(problem))
        end)
        test.it("is offered by the node's own desktop menu alone and never by Start", function()
            local function offered(items: {menu.Item}): boolean
                for _, item in ipairs(items) do
                    if item.action == "failures" then return true end
                end
                return false
            end
            local scene = model.new(100, 30)
            local desktop: menu.State = {selected = 1, offset = 0, kind = "desktop"}
            test.is_true(offered(menu.entries(desktop, scene, {}, {}, true)))
            test.is_false(offered(menu.entries(desktop, scene, {}, {}, false)))
            test.is_false(offered(menu.entries({selected = 1, offset = 0}, scene, {}, {}, true)))
            local bar = render.draw(scene, {}, {}, nil, nil, "", "Workspace", appearance.defaults(), {own = true, failed = true})
            test.contains(frame_text(bar.rows), "! Failure")
        end)
        test.it("shows the notice to a shell that starts after the failure, until the person opens the list", function()
            record("panel-late", "Late Driver", "refused " .. SENTINEL)
            local first = started("bee.shell:main")
            local ok, problem = pcall(function()
                shows(first, "! Failure")
                key(first.view, "f4")
                shows(first, "refused " .. SENTINEL)
            end)
            stop(first)
            assert(ok, tostring(problem))
            local second = started("bee.shell:main")
            ok, problem = pcall(function()
                shows(second, "Exit")
                key(second.view, "esc")
                key(second.view, "f1")
                local listed = shows(second, "Exit")
                test.is_nil((listed:find("! Failure", 1, true)))
            end)
            stop(second)
            assert(ok, tostring(problem))
        end)
        test.it("raises the notice on the node's shell when a cause is kept, as for a failed agent start", function()
            local opened = started("bee.shell:main")
            local ok, problem = pcall(function()
                shows(opened, "Exit")
                key(opened.view, "esc")
                key(opened.view, "f4")
                key(opened.view, "esc")
                key(opened.view, "f1")
                local listed = shows(opened, "Exit")
                key(opened.view, "esc")
                test.is_nil((listed:find("! Failure", 1, true)))
                record("panel-started", "Agent Start", "refused " .. SENTINEL)
                shows(opened, "! Failure")
            end)
            stop(opened)
            assert(ok, tostring(problem))
        end)
        test.it("opens on the node's own display from the notice and the desktop menu, and never on a client", function()
            record("panel-own", "Panel Driver · Panel Profile", "refused " .. SENTINEL)
            local own = started("bee.shell:main")
            local client = started("bee.shell:client", assert(system.node.id()))
            local ok, problem = pcall(function()
                shows(own, "Exit")
                shows(client, "Bees")
                key(own.view, "esc")
                key(client.view, "esc")
                assert(events.send("bee.attention", "service.failed", "test:service", {service = "test:service"}))
                shows(own, "! Failure")
                key(own.view, "f4")
                local panel = shows(own, "refused " .. SENTINEL)
                test.contains(panel, "Panel Driver · Panel Profile")
                test.is_nil((panel:find("! Failure", 1, true)))
                key(own.view, "esc")
                context(own.view)
                local offered_own = shows(own, "Recent failures")
                click(own.view, offered_own, "Recent failures")
                shows(own, "refused " .. SENTINEL)
                key(client.view, "f4")
                key(client.view, "f1")
                local listed = shows(client, "Exit")
                test.is_nil((listed:find("Recent failures", 1, true)))
                key(client.view, "esc")
                context(client.view)
                local offered = shows(client, "Restore windows")
                test.is_nil((offered:find("Recent failures", 1, true)))
                for _, seen in ipairs(client.seen) do
                    test.is_nil((seen:find(SENTINEL, 1, true)))
                    test.is_nil((seen:find("! Failure", 1, true)))
                    test.is_nil((seen:find("Recent failures", 1, true)))
                end
            end)
            stop(own)
            stop(client)
            assert(ok, tostring(problem))
        end)
    end)
end

return {run = test.run_cases(define_tests)}

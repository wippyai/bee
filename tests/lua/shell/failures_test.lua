-- SPDX-License-Identifier: MIT
-- Recent failures: the panel of the node's own shell shows what failed, the
-- recorded reason and the raw cause. The menu entry, the notice and the cause stay
-- with that shell; a client display shows none of them.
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

local SENTINEL = "sk-bee-sentinel-panel-41f7"

local function frame_text(rows: {string}): string
    return (table.concat(rows, "\n"):gsub("\27%[[0-9;]*m", ""))
end

local function drawn(overlays: {[string]: unknown}): string
    return frame_text(render.draw(model.new(100, 30), {}, {}, nil, nil, "", "Workspace", appearance.defaults(), overlays).rows)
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

-- started runs a shell command as the terminal does, under its declared actor
-- and scope. seen keeps every frame it has shown.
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
            local text = drawn({own = true, failures = panel})
            test.contains(text, "RECENT FAILURES")
            test.contains(text, "Claude · Reviewer · it raised an unexpected error")
            test.contains(text, "Codex · it raised an unexpected error")
            test.contains(text, "first cause " .. SENTINEL)
            test.is_nil((text:find("second cause", 1, true)))
            failures.respond(panel, 100, 30, {type = "key", key_type = "down", action = "press"})
            test.contains(drawn({own = true, failures = panel}), "second cause")
            test.is_true(failures.respond(panel, 100, 30, {type = "key", key_type = "esc", action = "press"}))
        end)
        test.it("shows each entry's identity beside its title, without invisible formatting characters", function()
            local hidden = "\226\128\174\226\129\166\226\129\167\226\129\168\226\129\169"
            local first, second = entry("Relay" .. hidden, "cause" .. hidden .. "text"), entry("Codex", "other")
            first.id, first.kind, first.reason = "bee.test:relay", "service", "it" .. hidden .. " failed"
            second.id = "attempt:0123456789abcdef"
            local panel = failures.new()
            failures.loaded(panel, {first, second}, nil)
            local text = drawn({own = true, failures = panel})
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
            test.contains(drawn({own = true, failures = panel}), string.rep("é", 6) .. "…" .. string.rep("é", 3) .. "z  Codex")
        end)
        test.it("says diagnostics are unavailable when the store cannot be used", function()
            local panel = failures.new()
            failures.loaded(panel, {}, failures.UNAVAILABLE)
            local text = drawn({own = true, failures = panel})
            test.contains(text, "Diagnostics are unavailable")
            test.is_nil((text:find("Nothing has failed", 1, true)))
        end)
        test.it("strips control sequences and scrolls a long cause", function()
            local lines: {string} = {"start \27]52;c;injected\7 \27[2J end \194\155 done"}
            for index = 1, 60 do lines[#lines + 1] = "line " .. tostring(index) end
            local panel = failures.new()
            failures.loaded(panel, {entry("Codex", table.concat(lines, "\n"))}, nil)
            local rows = render.draw(model.new(100, 30), {}, {}, nil, nil, "", "Workspace", appearance.defaults(), {own = true, failures = panel}).rows
            local raw = table.concat(rows, "\n")
            test.is_nil((raw:find("\27]52", 1, true)))
            test.is_nil((raw:find("\27[2J", 1, true)))
            test.is_nil((raw:find("\7", 1, true)))
            test.is_nil((raw:find("\194\155", 1, true)))
            test.is_nil((frame_text(rows):find("line 60", 1, true)))
            for _ = 1, 10 do failures.respond(panel, 100, 30, {type = "key", key_type = "pgdown", action = "press"}) end
            test.contains(drawn({own = true, failures = panel}), "line 60")
        end)
        test.it("is not drawn for a display that does not own the node, though one is open", function()
            local panel = failures.new()
            failures.loaded(panel, {entry("Codex", "refused " .. SENTINEL)}, nil)
            local text = drawn({own = false, failures = panel})
            test.is_nil((text:find(SENTINEL, 1, true)))
            test.is_nil((text:find("RECENT FAILURES", 1, true)))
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
        test.it("is offered by the node's own shell alone", function()
            local function offered(own: boolean): boolean
                for _, item in ipairs(menu.items({}, own)) do
                    if item.action == "failures" then return true end
                end
                return false
            end
            test.is_true(offered(true))
            test.is_false(offered(false))
            test.contains(drawn({own = true, failed = true}), "! Failure")
            test.is_nil((drawn({}):find("! Failure", 1, true)))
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
                shows(second, "Recent failures")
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
                shows(opened, "Recent failures")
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
        test.it("opens on the node's own display from the notice and the Start menu, and never on a client", function()
            record("panel-own", "Panel Driver · Panel Profile", "refused " .. SENTINEL)
            local own = started("bee.shell:main")
            local client = started("bee.shell:client", assert(system.node.id()))
            local ok, problem = pcall(function()
                shows(own, "Recent failures")
                shows(client, "Bees")
                key(own.view, "esc")
                key(client.view, "esc")
                assert(events.send("bee.attention", "service.failed", "test:service", {service = "test:service"}))
                shows(own, "! Failure")
                key(own.view, "f4")
                local panel = shows(own, "refused " .. SENTINEL)
                test.contains(panel, "Panel Driver · Panel Profile · it raised an unexpected error")
                test.is_nil((panel:find("! Failure", 1, true)))
                key(own.view, "esc")
                key(own.view, "f1")
                shows(own, "Exit")
                key(own.view, "end")
                key(own.view, "up")
                key(own.view, "up")
                key(own.view, "enter")
                shows(own, "refused " .. SENTINEL)
                key(client.view, "f4")
                key(client.view, "f1")
                local listed = shows(client, "Exit")
                test.is_nil((listed:find("Recent failures", 1, true)))
                key(client.view, "end")
                key(client.view, "up")
                key(client.view, "enter")
                shows(client, " Bees ")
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

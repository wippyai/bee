-- SPDX-License-Identifier: MIT

local test = require("test")
local process = require("process")
local channel = require("channel")
local system = require("system")
local time = require("time")
local tty = require("tty")
local sql = require("sql")
local registry = require("registry")
local events_bus = require("events")
local cdc = require("cdc")
local appearance = require("appearance")
local client = require("client")
local desktops = require("desktops")

local PROBE = "bee.tests.node:probe_app"
local SINGLE = "bee.tests.node:probe_single"

local function node(): string
    return assert(system.node.id())
end

local function call(op: string, args: {[string]: unknown}): {[string]: unknown}
    local value, err = client.call(node(), op, args)
    if not value then error(op .. ": " .. tostring(err)) end
    return value
end

-- next_event waits for the next node event of kind.
local function next_event(events: unknown, kind: string): client.Event
    local inbox = events :: channel.Channel
    while true do
        local selected = channel.select({inbox:case_receive()})
        assert(selected.ok, "node observation closed before " .. kind)
        local event = client.event(selected.value:payload():data())
        if event and event.kind == kind then return event end
    end
end

-- rows_until reads the viewport until row contains text.
local function rows_until(view: tty.Viewport, row: integer, text: string): boolean
    local updates = assert(view:updates())
    while true do
        local snapshot = view:snapshot()
        if snapshot and snapshot.rows[row] and snapshot.rows[row]:find(text, 1, true) then return true end
        local selected = channel.select({updates:case_receive()})
        assert(selected.ok, "viewport update stream closed")
    end
end

-- close_all closes the instances ids and waits until the node reports each
-- closed, so no closed event reaches a later test.
local function close_all(events: unknown, ids: {string})
    local waiting: {[string]: boolean} = {}
    for _, id in ipairs(ids) do
        waiting[id] = true
        local _, err = client.call(node(), "close", {id = id})
        if err then error("close: " .. tostring(err)) end
    end
    while next(waiting) do
        local closed = next_event(events, "closed")
        waiting[tostring(closed.id)] = nil
    end
end

local function watched(): client.State
    return assert(client.state(call("watch", {})))
end

local function home_workspace(state: client.State): client.Workspace
    for _, workspace in ipairs(state.workspaces) do
        if workspace.id == state.home then return workspace end
    end
    error("no home workspace")
end

local function desktop_of(desktops: {client.Desktop}, id: string): client.Desktop?
    for _, desktop in ipairs(desktops) do
        if desktop.id == id then return desktop end
    end
    return nil
end

local function kept(id: string): boolean
    local db = assert(sql.get("bee:db"))
    local rows = assert(db:query("SELECT id FROM bee_node_instances WHERE id = ?", {id}))
    db:release()
    return rows[1] ~= nil
end

type Stub = {pid: string, replies: unknown}

local function stub(): Stub
    local replies = assert(process.listen("display_stub.reply", {message = true}))
    local pid = assert(process.spawn_monitored("bee.tests.node:display_stub", "bee:workers"))
    return {pid = tostring(pid), replies = replies}
end

-- by runs op on the node from the stub display and returns its value and error.
local function by(display: Stub, op: string, args: {[string]: unknown}): ({[string]: unknown}?, string?)
    assert(process.send(display.pid, "request", {op = op, args = args}))
    local selected = channel.select({(display.replies :: channel.Channel):case_receive()})
    assert(selected.ok, "stub display observation closed before " .. op)
    local reply = (selected.value :: process.Message):payload():data() :: {value: {[string]: unknown}?, error: string?}
    return reply.value, reply.error
end

local function shown(desktops: {client.Desktop}, id: string): boolean
    local desktop = desktop_of(desktops, id)
    return desktop ~= nil and desktop.shown
end

-- announced waits for a workspaces event whose desktops satisfy expected.
local function announced(events: unknown, step: string, expected: ({client.Desktop}) -> boolean)
    local inbox = events :: channel.Channel
    while true do
        local selected = channel.select({inbox:case_receive()})
        assert(selected.ok, step .. ": node observation closed")
        local event = client.event(selected.value:payload():data())
        if event and event.kind == "workspaces" and expected(assert(event.desktops)) then return end
    end
end

local function define_tests()
    test.describe("node", function()
        test.it("attests and retires launched apps under one stable Threads identity", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local home = home_workspace(state)
            local db = assert(sql.get("bee:db"))
            local stable: string? = nil
            for index = 1, 2 do
                local opened = call("open", {app = PROBE, desktop = assert(state.desktop)})
                local instance = "bee.application:" .. home.id .. ":" .. tostring(opened.id)
                local rows = assert(db:query("SELECT stable, active, definition_id FROM bee_thread_app_alias WHERE instance = ?", {instance}))
                test.eq(#rows, 1)
                test.eq(rows[1].active, 1)
                test.eq(rows[1].definition_id, PROBE)
                if stable then test.eq(rows[1].stable, stable)
                else stable = tostring(rows[1].stable) end
                local changes = assert(cdc.stream("bee:changes", {tables = {"bee_thread_app_alias"}, ops = {"update"}}))
                local retired = changes:channel()
                call("close", {id = opened.id})
                test.eq(next_event(events, "closed").id, opened.id)
                local deadline = time.after("5s")
                while true do
                    rows = assert(db:query("SELECT active FROM bee_thread_app_alias WHERE instance = ?", {instance}))
                    if rows[1].active == 0 then break end
                    local selected = channel.select({retired:case_receive(), deadline:case_receive()})
                    assert(selected.ok and selected.channel ~= deadline, "app alias retirement did not complete")
                end
                test.eq(rows[1].active, 0)
                changes:close()
            end
            db:release()
            process.unlisten(events)
        end)
        test.it("runs each app as its own application principal of its workspace, with a bee.app launch, its workspace in its host context and none of the owner's authority", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local home = home_workspace(state)
            local opened = call("open", {app = PROBE, desktop = assert(state.desktop)})
            local instance = tostring(opened.id)
            local view = assert(tty.attach(tostring(call("attach", {id = instance}).ref)))
            assert(view:resize(math.max(80, #home.path + 80), 24))
            test.is_true(rows_until(view, 4, "actor bee.application"))
            test.is_true(rows_until(view, 5, "of " .. home.id))
            test.is_true(rows_until(view, 6, "instance " .. instance))
            test.is_true(rows_until(view, 7, "acts for " .. home.id))
            test.is_true(rows_until(view, 8, "launch " .. instance))
            test.is_true(rows_until(view, 9, "authority none"))
            test.is_true(rows_until(view, 11, "context " .. home.id))
            view:close()
            call("close", {id = instance})
            test.eq(next_event(events, "closed").id, instance)
            process.unlisten(events)
        end)

        test.it("adds an app's admission to its scope: its policies, and scope management when admitted", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local opened = call("open", {app = SINGLE, desktop = assert(state.desktop)})
            local instance = tostring(opened.id)
            local view = assert(tty.attach(tostring(call("attach", {id = instance}).ref)))
            assert(view:resize(math.max(80, #home_workspace(state).path + 80), 24))
            local admitted = rows_until(view, 9, "authority security.scope.create bee.tests.probe")
            local snapshot = view:snapshot()
            test.is_true(admitted, "probe shows " .. tostring(snapshot and snapshot.rows[9]))
            view:close()
            close_all(events, {instance})
            process.unlisten(events)
        end)

        test.it("drops the unused launch RPC and keeps only least-privilege atomic-spawn authority on the owner", function()
            test.is_nil((registry.get("bee.node.service:launch")))
            test.is_nil((registry.get("bee.node.security:owner_launch")))
            local service = assert(registry.get("bee.node.service:owner_service"))
            local lifecycle = (service.data :: {[string]: unknown}).lifecycle :: {[string]: unknown}
            local sec = lifecycle.security :: {[string]: unknown}
            for _, policy_id in ipairs(sec.policies :: {string}) do
                test.neq(policy_id, "bee.node.security:owner_launch")
            end
            local owner_policy = assert(registry.get("bee.node.security:owner"))
            local policy = (owner_policy.data :: {[string]: unknown}).policy :: {[string]: unknown}
            local actions: {[string]: boolean} = {}
            for _, action in ipairs(policy.actions :: {string}) do actions[action] = true end
            for _, required in ipairs({"process.spawn", "process.spawn.monitored", "process.spawn.linked", "process.context", "process.security"}) do
                test.is_true(actions[required] == true, "missing " .. required)
            end
            for _, removed in ipairs({"process.link", "funcs.call", "funcs.security"}) do
                test.is_nil(actions[removed], "unexpected " .. removed)
            end
        end)

        test.it("refuses launch and retires the attested alias when the registry or overlay changes before spawn", function()
            local state = watched()
            local home = home_workspace(state)
            local desktop = assert(state.desktop)
            local db = assert(sql.get("bee:db"))
            local function check_stale(app: string, mutate: () -> ())
                local held = assert(process.listen("bee.test.node.launch.held", {message = true}))
                assert(process.registry.register("bee.test.node.launch.hold"))
                local replies = channel.new(1)
                coroutine.spawn(function()
                    local value, err = client.call(node(), "open", {app = app, desktop = desktop})
                    replies:send({value = value, error = err})
                end)
                local message = assert((held:receive()))
                local payload = message:payload():data() :: {id: string, app: string}
                local id = tostring(payload.id)
                local alias = "bee.application:" .. home.id .. ":" .. id
                local rows = assert(db:query("SELECT active FROM bee_thread_app_alias WHERE instance = ?", {alias}))
                test.eq(#rows, 1)
                test.eq(rows[1].active, 1)
                local changes = assert(cdc.stream("bee:changes", {tables = {"bee_thread_app_alias"}, ops = {"update"}}))
                local retired = changes:channel()
                local passed, problem = pcall(function()
                    mutate()
                    process.registry.unregister("bee.test.node.launch.hold")
                    assert(process.send(state.owner, "bee.test.node.launch.release", {}))
                    local reply = assert((replies:receive()))
                    test.is_nil(reply.value)
                    test.contains(tostring(reply.error), "application changed before launch")
                    test.is_false(kept(id))
                    for _, running in ipairs(assert(client.state(call("list", {}))).running) do test.neq(running.id, id) end
                    local deadline = time.after("5s")
                    while true do
                        rows = assert(db:query("SELECT active FROM bee_thread_app_alias WHERE instance = ?", {alias}))
                        if rows[1] and rows[1].active == 0 then break end
                        local selected = channel.select({retired:case_receive(), deadline:case_receive()})
                        assert(selected.ok and selected.channel ~= deadline, "stale launch alias retirement did not complete")
                    end
                    test.eq(rows[1].active, 0)
                end)
                process.registry.unregister("bee.test.node.launch.hold")
                changes:close()
                process.unlisten(held)
                if not passed then error(tostring(problem)) end
            end

            local original = assert(registry.get(PROBE))
            local ok_durable, err_durable = pcall(function()
                check_stale(PROBE, function()
                    local updated = assert(registry.get(PROBE))
                    updated.meta.application.revision = "2"
                    local cs = assert(registry.snapshot()):changes()
                    assert(cs:update(updated))
                    assert(cs:apply())
                end)
            end)
            local restore = assert(registry.snapshot()):changes()
            assert(restore:update(original))
            assert(restore:apply())
            if not ok_durable then db:release(); error(tostring(err_durable)) end

            local overlay_app = "bee.tests.node:installed_app"
            local owner = "bee.tests.node.stale-launch"
            local install = assert(registry.overlay(owner)):changes()
            assert(install:create({id = overlay_app, kind = "process.lua",
                meta = {type = "bee.application", application = {api_version = 1, title = "Overlay stale", lifetime = "view",
                    revision = "1", instance_policy = "multiple"}},
                data = {source = "return {main = function() end}", method = "main"}}))
            assert(install:apply())
            local ok_overlay, err_overlay = pcall(function()
                check_stale(overlay_app, function()
                    local before_ver = assert(registry.current_version()):string()
                    local updated = assert(registry.get(overlay_app))
                    updated.meta.application.revision = "2"
                    local cs = assert(registry.overlay(owner)):changes()
                    assert(cs:update(updated))
                    assert(cs:apply())
                    test.eq(assert(registry.current_version()):string(), before_ver)
                end)
            end)
            local remove = assert(registry.overlay(owner)):changes()
            assert(remove:delete(overlay_app))
            assert(remove:apply())
            db:release()
            if not ok_overlay then error(tostring(err_overlay)) end
        end)

        test.it("retires the attested alias and keeps no instance when atomic spawn fails", function()
            local state = watched()
            local home = home_workspace(state)
            local desktop = assert(state.desktop)
            local broken = "bee.tests.node:installed_app"
            local create = assert(registry.snapshot()):changes()
            assert(create:create({id = broken, kind = "process.lua",
                meta = {type = "bee.application", application = {api_version = 1, title = "Broken spawn", lifetime = "view",
                    revision = "1", instance_policy = "multiple"}},
                data = {source = "return {}", method = "missing"}}))
            assert(create:apply())
            local db = assert(sql.get("bee:db"))
            local held = assert(process.listen("bee.test.node.launch.held", {message = true}))
            assert(process.registry.register("bee.test.node.launch.hold"))
            local changes = assert(cdc.stream("bee:changes", {tables = {"bee_thread_app_alias"}, ops = {"update"}}))
            local retired = changes:channel()
            local passed, problem = pcall(function()
                local replies = channel.new(1)
                coroutine.spawn(function()
                    local value, err = client.call(node(), "open", {app = broken, desktop = desktop})
                    replies:send({value = value, error = err})
                end)
                local message = assert((held:receive()))
                local id = tostring((message:payload():data() :: {id: string}).id)
                local alias = "bee.application:" .. home.id .. ":" .. id
                local rows = assert(db:query("SELECT active FROM bee_thread_app_alias WHERE instance = ?", {alias}))
                test.eq(#rows, 1)
                test.eq(rows[1].active, 1)
                process.registry.unregister("bee.test.node.launch.hold")
                assert(process.send(state.owner, "bee.test.node.launch.release", {}))
                local reply = assert((replies:receive()))
                test.is_nil(reply.value)
                test.contains(tostring(reply.error), "start " .. broken)
                test.is_false(kept(id))
                for _, running in ipairs(assert(client.state(call("list", {}))).running) do test.neq(running.id, id) end
                local deadline = time.after("5s")
                while true do
                    rows = assert(db:query("SELECT active FROM bee_thread_app_alias WHERE instance = ?", {alias}))
                    if rows[1] and rows[1].active == 0 then break end
                    local selected = channel.select({retired:case_receive(), deadline:case_receive()})
                    assert(selected.ok and selected.channel ~= deadline, "spawn failure alias retirement did not complete")
                end
                test.eq(rows[1].active, 0)
            end)
            process.registry.unregister("bee.test.node.launch.hold")
            changes:close()
            process.unlisten(held)
            db:release()
            local delete = assert(registry.snapshot()):changes()
            assert(delete:delete(broken))
            assert(delete:apply())
            if not passed then error(tostring(problem)) end
        end)

        test.it("names every workspace by its canonical identity, 32 lowercase hex digits", function()
            local state = watched()
            test.is_true(#state.workspaces >= 1)
            for _, workspace in ipairs(state.workspaces) do
                test.is_true(#workspace.id == 32 and not workspace.id:find("[^0-9a-f]"), "workspace " .. workspace.id)
            end
        end)

        test.it("reports its state with a desktop, its workspaces, an appearance and the probe app", function()
            local state = watched()
            test.eq(state.node, node())
            test.not_nil(state.desktop)
            test.not_nil(desktop_of(state.desktops, tostring(state.desktop)))
            test.not_nil(home_workspace(state))
            test.not_nil(appearance.decode_theme(state.appearance.theme))
            local probe = false
            for _, app in ipairs(state.apps) do
                if app.id == PROBE then probe = true end
            end
            test.is_true(probe)
        end)

        test.it("refuses to rename a machine that has no hive and a name that is not text", function()
            local renamed, err = client.call(node(), "machine_rename", {name = "desk"})
            test.is_nil(renamed)
            test.contains(tostring(err), "bee hive init")
            local invalid = select(2, client.call(node(), "machine_rename", {name = 7}))
            test.contains(tostring(invalid), "machine name must be text")
        end)

        test.it("opens a singleton app once per desktop and an app of many instances each time", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            local first = call("open", {app = SINGLE, desktop = desktop})
            local again = call("open", {app = SINGLE, desktop = desktop})
            test.eq(again.id, first.id)
            test.is_true(again.existing == true)
            local one = call("open", {app = PROBE, desktop = desktop})
            local two = call("open", {app = PROBE, desktop = desktop})
            test.neq(one.id, two.id)
            close_all(events, {tostring(first.id), tostring(one.id), tostring(two.id)})
            process.unlisten(events)
        end)

        test.it("resolves a command name to the app it opens and the arguments it opens with", function()
            local resolved = call("command", {name = "probe", arguments = {"more"}})
            test.eq(resolved.app, PROBE)
            local arguments = resolved.arguments :: {string}
            test.eq(arguments[1], "from-command")
            test.eq(arguments[2], "more")
            test.is_true(resolved.fullscreen == true)
            local _, unknown = client.call(node(), "command", {name = "nothing-here", arguments = {}})
            test.contains(tostring(unknown), "Unknown Bee command: nothing-here")
            local sessions = call("command", {name = "claude", arguments = {}})
            test.eq(sessions.app, "bee.harness.app:app")
            local resumed = call("command", {name = "claude", arguments = {"--resume", "01a2957e-30d6-7851-99c5-44174a70f1c7"}})
            test.eq(resumed.app, "bee.harness.app:app")
            local resumed_args = resumed.arguments :: {string}
            test.eq(resumed_args[2], "--resume")
            test.eq(resumed_args[3], "01a2957e-30d6-7851-99c5-44174a70f1c7")
            local short_resumed = call("command", {name = "claude", arguments = {"-r", "conv_123"}})
            local short_args = short_resumed.arguments :: {string}
            test.eq(short_args[2], "--resume")
            test.eq(short_args[3], "conv_123")
            local acct_resumed = call("command", {name = "claude", arguments = {"--account", "c", "--resume", "bd66d927-5852-4324-b408-ee900653a5db"}})
            local acct_args = acct_resumed.arguments :: {string}
            test.eq(acct_args[2], "--account")
            test.eq(acct_args[3], "c")
            test.eq(acct_args[4], "--resume")
            test.eq(acct_args[5], "bd66d927-5852-4324-b408-ee900653a5db")
            local equals_acct = call("command", {name = "claude", arguments = {"--account=b", "-r", "conv_456"}})
            local eq_args = equals_acct.arguments :: {string}
            test.eq(eq_args[2], "--account")
            test.eq(eq_args[3], "b")
            test.eq(eq_args[4], "--resume")
            test.eq(eq_args[5], "conv_456")
            local _, raw_refused = client.call(node(), "command", {name = "claude", arguments = {"--model", "x"}})
            test.contains(tostring(raw_refused), "Managed Bee command does not accept raw arguments: claude")
            for _, bad in ipairs({{"--resume", "--flag"}, {"--resume", "bad space"}, {"--resume"}}) do
                local _, refused = client.call(node(), "command", {name = "claude", arguments = bad})
                test.contains(tostring(refused), "invalid --resume")
            end
            for _, bad in ipairs({{"--account", "default"}, {"--account", "Upper"}, {"--account", "../escape"}, {"--account"}}) do
                local _, refused = client.call(node(), "command", {name = "claude", arguments = bad})
                test.contains(tostring(refused), "invalid --account")
            end
        end)

        test.it("reports its runtime numbers and running apps for the hive view", function()
            local state = watched()
            local opened = call("open", {app = PROBE, desktop = assert(state.desktop)})
            local stats = call("stats", {})
            test.eq(stats.node, node())
            test.eq(stats.name, home_workspace(state).label)
            test.is_true(type(stats.heap) == "number" and stats.heap > 0)
            test.is_true(type(stats.reserved) == "number" and stats.reserved >= stats.heap)
            test.is_true(type(stats.goroutines) == "number" and stats.goroutines > 0)
            test.is_true(type(stats.cpu_count) == "number" and stats.cpu_count > 0)
            test.is_true(type(stats.apps) == "number" and stats.apps >= 1)
            test.is_true(type(stats.workspaces) == "number" and stats.workspaces >= 1)
            local events = assert(process.listen(client.EVENTS, {message = true}))
            close_all(events, {tostring(opened.id)})
            process.unlisten(events)
        end)

        test.it("refuses open without a desktop or with args that are not a table", function()
            local state = watched()
            local _, missing = client.call(node(), "open", {app = PROBE})
            test.contains(tostring(missing), "needs a desktop")
            local _, err = client.call(node(), "open", {app = PROBE, desktop = state.desktop, args = "nope"})
            test.contains(tostring(err), "args must be a table")
        end)

        test.it("lists installed themes and refuses one that is not installed", function()
            local listed = call("themes", {})
            test.is_true(type(listed.themes) == "table" and #listed.themes >= 1)
            local _, err = client.call(node(), "appearance", {theme = "acme:missing"})
            test.contains(tostring(err), "not installed")
            local _, background = client.call(node(), "appearance", {background = "lava"})
            test.contains(tostring(background), "unknown background")
        end)

        test.it("opens an app on a desktop, keeps it, restyles it and its watchers, and stops it", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            local themes = call("themes", {}).themes :: {{[string]: unknown}}
            local target = tostring(themes[#themes].id)
            if target == state.appearance.theme.id then target = tostring(themes[1].id) end

            local opened = call("open", {app = PROBE, desktop = desktop, args = {label = "for-test"}})
            local id = tostring(opened.id)
            test.eq(opened.desktop, desktop)
            test.eq((next_event(events, "opened").instance or {desktop = ""}).desktop, desktop)
            test.is_true(kept(id))
            local view = assert(tty.attach(tostring(call("attach", {id = id}).ref)))
            assert(view:resize(math.max(80, #home_workspace(state).path + 80), 24))
            test.is_true(rows_until(view, 2, "label for-test"))
            test.is_true(rows_until(view, 3, "workspace " .. home_workspace(state).path))

            call("appearance", {theme = target, background = "grid"})
            local changed = next_event(events, "appearance").appearance or appearance.defaults()
            test.eq(changed.theme.id, target)
            test.eq(changed.background, "grid")
            test.is_true(rows_until(view, 1, "theme " .. target))

            call("close", {id = id})
            test.eq(next_event(events, "closed").id, id)
            test.is_false(kept(id))
            view:close()
            process.unlisten(events)
        end)
    end)

    test.describe("attention", function()
        -- presented waits until every app whose id starts with app_prefix is
        -- opened on desktop and brought forward, and returns their instances.
        local function presented(events: unknown, desktop: string, app_prefix: string, count: integer): {string}
            local inbox = events :: channel.Channel
            local opened: {[string]: boolean} = {}
            local forward: {string} = {}
            while #forward < count do
                local selected = channel.select({inbox:case_receive()})
                assert(selected.ok, "application presentation observation closed")
                local event = client.event(selected.value:payload():data())
                if event and event.kind == "opened" and event.instance and event.instance.desktop == desktop
                    and event.instance.app:sub(1, #app_prefix) == app_prefix then
                    -- Displays bring it forward without taking the person's keyboard.
                    test.is_true(event.attention == true)
                    opened[event.instance.id] = true
                end
                if event and event.kind == "attention" and event.id and opened[event.id] then forward[#forward + 1] = event.id end
            end
            return forward
        end
        -- installed counts the installed apps whose id starts with prefix.
        local function installed(state: client.State, prefix: string): integer
            local count = 0
            for _, app in ipairs(state.apps) do
                if app.id:sub(1, #prefix) == prefix then count = count + 1 end
            end
            return count
        end
        test.it("opens the app declaring the approvals role on a watched desktop of the workspace and brings it forward", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            assert(events_bus.send("bee.attention", "approval.requested", home_workspace(state).id, {approval_id = "approval-probe"}))
            close_all(events, presented(events, desktop, "bee.approvals.inbox.app:", 1))
            process.unlisten(events)
        end)
        test.it("opens Processes on a watched desktop when a service fails", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            assert(events_bus.send("bee.attention", "service.failed", "bee.tests.node:probe_service", {service = "bee.tests.node:probe_service"}))
            close_all(events, presented(events, desktop, "bee.apps.processes.app:", 1))
            process.unlisten(events)
        end)
        test.it("marks the window of the app waiting on a request until the request settles", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            local workspace = home_workspace(state).id
            local id = tostring(call("open", {app = PROBE, desktop = desktop, args = {label = "waiting"}}).id)
            next_event(events, "opened")
            local request = {approval_id = "approval-waiting", requester_id = "bee.application:" .. workspace .. ":" .. id, state = "pending"}
            assert(events_bus.send("bee.attention", "approval.requested", workspace,
                {approval_id = "approval-waiting", title = "Trust this folder?", count = 1, request = request}))
            local marked = next_event(events, "review")
            test.eq(marked.id, id)
            test.eq((marked.review or {approval_id = ""}).approval_id, "approval-waiting")
            test.eq((marked.review or {title = ""}).title, "Trust this folder?")
            local listed = ""
            for _, instance in ipairs(watched().running) do
                if instance.id == id and instance.review then listed = instance.review.approval_id end
            end
            test.eq(listed, "approval-waiting")
            request.state = "decided"
            assert(events_bus.send("bee.attention", "approval.changed", workspace, {approval_id = "approval-waiting", count = 0, request = request}))
            local cleared = next_event(events, "review")
            test.eq(cleared.id, id)
            test.is_nil(cleared.review)
            local presented_ids: {string} = {id}
            for _, instance in ipairs(watched().running) do
                if instance.app:sub(1, #"bee.approvals.inbox.app:") == "bee.approvals.inbox.app:" then presented_ids[#presented_ids + 1] = instance.id end
            end
            close_all(events, presented_ids)
            process.unlisten(events)
        end)
        test.it("brings a window forward when its session is asked for by another window", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            local opened = call("open", {app = PROBE, desktop = desktop})
            local id, pid = tostring(opened.id), tostring(opened.pid)
            next_event(events, "opened")
            assert(events_bus.send("bee.attention", "session.viewed", "bs:viewed-session", {viewer = pid}))
            local forward = next_event(events, "attention")
            test.eq(forward.id, id)
            test.is_true(forward.focus == true)
            call("close", {id = id})
            test.eq(next_event(events, "closed").id, id)
            process.unlisten(events)
        end)
        test.it("opens an approved component's applications once it is applied", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            assert(events_bus.send("bee.attention", "application.applied", home_workspace(state).id, {component = "bee.tests.node"}))
            local count = installed(state, "bee.tests.node:")
            test.is_true(count > 0)
            close_all(events, presented(events, desktop, "bee.tests.node:", count))
            process.unlisten(events)
        end)
        test.it("restarts a window running an earlier revision of an applied application in place", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            local id = tostring(call("open", {app = PROBE, desktop = desktop}).id)
            while next_event(events, "opened").id ~= id do end
            local function revise(revision: string)
                local entry = assert(registry.get(PROBE))
                entry.meta.application.revision = revision
                local changes = assert(registry.snapshot()):changes()
                changes:update(entry)
                assert(changes:apply())
            end
            revise("2")
            local restored, failure = pcall(function()
                assert(events_bus.send("bee.attention", "application.applied", home_workspace(state).id, {component = "bee.tests.node"}))
                local others = installed(state, "bee.tests.node:") - 1
                local reopened = false
                local presented_ids: {string} = {}
                while not (reopened and #presented_ids == others) do
                    local selected = channel.select({(events :: channel.Channel):case_receive()})
                    assert(selected.ok, "revision restart observation closed")
                    local event = client.event(selected.value:payload():data())
                    if event and event.kind == "moved" and event.id == id then
                        test.eq(event.instance and event.instance.app, PROBE)
                        reopened = true
                    end
                    if event and event.kind == "attention" and event.id ~= id then presented_ids[#presented_ids + 1] = tostring(event.id) end
                end
                presented_ids[#presented_ids + 1] = id
                close_all(events, presented_ids)
            end)
            revise("1")
            process.unlisten(events)
            if not restored then error(tostring(failure)) end
        end)
    end)

    test.describe("catalog", function()
        test.it("announces installed apps to watchers when the registry changes", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            watched()
            local snapshot = assert(registry.snapshot())
            local changes = snapshot:changes()
            assert(changes:create({id = "bee.tests.node:installed_app", kind = "process.lua",
                meta = {type = "bee.application", application = {api_version = 1, title = "Installed", lifetime = "view",
                    revision = "1", instance_policy = "singleton"}},
                data = {source = "return {main = function() end}", method = "main"}}))
            assert(changes:apply())
            local found = false
            while not found do
                for _, app in ipairs(next_event(events, "catalog").apps or {}) do
                    if app.id == "bee.tests.node:installed_app" then found = true end
                end
            end
            local removal = assert(registry.snapshot()):changes()
            assert(removal:delete("bee.tests.node:installed_app"))
            assert(removal:apply())
            local gone = false
            while not gone do
                gone = true
                for _, app in ipairs(next_event(events, "catalog").apps or {}) do
                    if app.id == "bee.tests.node:installed_app" then gone = false end
                end
            end
            process.unlisten(events)
        end)
    end)

    test.describe("catalog refresh failure", function()
        local FAILURE = "bee.test.node.registry_failure"
        local INSTALLED = "bee.tests.node:refresh_app"

        local function names(apps: {client.App}): {[string]: boolean}
            local found: {[string]: boolean} = {}
            for _, app in ipairs(apps) do found[app.id] = true end
            return found
        end

        test.it("keeps the last valid catalog and reports the failure until a refresh succeeds", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local before = watched()
            assert(process.registry.register(FAILURE))
            local passed, problem = pcall(function()
                local changes = assert(registry.snapshot()):changes()
                assert(changes:create({id = INSTALLED, kind = "process.lua",
                    meta = {type = "bee.application", application = {api_version = 1, title = "Refresh", lifetime = "view",
                        revision = "1", instance_policy = "singleton"}},
                    data = {source = "return {main = function() end}", method = "main"}}))
                assert(changes:apply())
                local failed = next_event(events, "catalog")
                test.contains(tostring(failed.problem), "App list is out of date")
                test.contains(tostring(failed.problem), "injected registry failure")
                test.is_nil(names(failed.apps or {})[INSTALLED])
                test.eq(#(failed.apps or {}), #before.apps)
                local state = assert(client.state(call("list", {})))
                test.eq(state.problem, failed.problem)
                test.is_nil(names(state.apps)[INSTALLED])
            end)
            process.registry.unregister(FAILURE)
            local removal = assert(registry.snapshot()):changes()
            assert(removal:delete(INSTALLED))
            assert(removal:apply())
            local recovered = next_event(events, "catalog")
            process.unlisten(events)
            if not passed then error(tostring(problem)) end
            test.is_nil(recovered.problem)
            test.is_nil(assert(client.state(call("list", {}))).problem)
        end)

        test.it("fails the owner's start when the installed apps cannot be read", function()
            local owner = watched().owner
            local failures = assert(process.listen("bee.test.node.registry_failed", {message = true}))
            local lifecycle = assert(process.events())
            assert(process.registry.register(FAILURE))
            assert(process.monitor(owner))
            assert(process.terminate(owner))
            local stopping = time.after("10s")
            local stopped = false
            while not stopped do
                local selected = channel.select({lifecycle:case_receive(), stopping:case_receive()})
                if selected.channel == stopping then error("the owner did not stop") end
                stopped = selected.channel == lifecycle and tostring(selected.value.from) == tostring(owner)
                    and (selected.value.kind == process.event.EXIT or selected.value.kind == process.event.MONITOR_DOWN)
            end
            while not channel.select({failures:case_receive()}, true).default do end
            local failure, received = failures:receive()
            assert(received, "the owner reported no registry failure")
            assert(failure ~= nil, "the registry failure message is empty")
            process.unlisten(failures)
            local service = "bee.node.service:owner_service"
            local deadline = time.after("10s")
            local supervised = assert(system.supervisor.state(service))
            while supervised.status ~= "exited" do
                if channel.select({deadline:case_receive(), time.after("50ms"):case_receive()}).channel == deadline then
                    process.registry.unregister(FAILURE)
                    error("the owner kept running after it could not read the installed apps: " .. tostring(supervised.status))
                end
                supervised = assert(system.supervisor.state(service))
            end
            process.registry.unregister(FAILURE)
            assert(events_bus.send("supervisor", "service.start", service))
            local served = false
            local retry = time.after("30s")
            while not served do
                served = client.call(node(), "list", {}) ~= nil
                if not served and channel.select({retry:case_receive(), time.after("100ms"):case_receive()}).channel == retry then
                    error("the owner did not return")
                end
            end
        end)
    end)

    test.describe("workspaces and desktops", function()
        test.it("adds a workspace and lets a desktop work there; apps opened on it start in that folder", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local desktop = tostring(state.desktop)
            local path = "/bee-test-workspace/" .. tostring(time.now():unix_nano())
            local workspace = tostring(call("workspace_add", {path = path, label = "probe space"}).workspace)
            call("desktop_workspace", {id = desktop, workspace = workspace})
            local used = false
            while not used do
                local announced = next_event(events, "workspaces")
                local found = desktop_of(announced.desktops or {}, desktop)
                used = found ~= nil and found.workspace == workspace
            end
            local opened = call("open", {app = PROBE, desktop = desktop})
            local view = assert(tty.attach(tostring(call("attach", {id = opened.id}).ref)))
            test.is_true(rows_until(view, 3, "workspace " .. path))
            call("close", {id = opened.id})
            next_event(events, "closed")
            view:close()
            call("desktop_workspace", {id = desktop, workspace = state.home})
            process.unlisten(events)
        end)

        test.it("creates, renames and closes desktops in one set for the node", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local created = call("desktop_create", {})
            local id = tostring(created.desktop)
            test.matches(tostring(created.title), "^Desktop %d+$")
            local listed = client.desktops(call("workspaces", {}).desktops)
            test.eq((desktop_of(listed, id) or {workspace = ""}).workspace, state.home)
            call("desktop_rename", {id = id, title = "Notes"})
            local renamed = false
            while not renamed do
                local found = desktop_of(next_event(events, "workspaces").desktops or {}, id)
                renamed = found ~= nil and found.title == "Notes"
            end
            local _, shown = client.call(node(), "desktop_close", {id = tostring(state.desktop)})
            test.contains(tostring(shown), "a display shows that desktop")
            local _, unconfirmed = client.call(node(), "desktop_close", {id = id})
            test.contains(tostring(unconfirmed), "needs the person's confirmation")
            assert(desktops.close(id))
            test.is_nil(desktop_of(client.desktops(call("workspaces", {}).desktops), id))
            process.unlisten(events)
        end)

        test.it("removes a workspace no desktop works in and keeps the others", function()
            local state = watched()
            local path = "/bee-test-removed/" .. tostring(time.now():unix_nano())
            local workspace = tostring(call("workspace_add", {path = path .. "/./"}).workspace)
            local listed = client.workspaces(call("workspaces", {}).workspaces)
            local found = false
            for _, item in ipairs(listed) do
                if item.id == workspace then found = true; test.eq(item.path, path) end
            end
            test.is_true(found)
            local _, home = client.call(node(), "workspace_remove", {id = state.home})
            test.contains(tostring(home), "own folder")
            call("desktop_workspace", {id = state.desktop, workspace = workspace})
            local _, used = client.call(node(), "workspace_remove", {id = workspace})
            test.contains(tostring(used), "works in that workspace")
            call("desktop_workspace", {id = state.desktop, workspace = state.home})
            call("workspace_remove", {id = workspace})
            for _, item in ipairs(client.workspaces(call("workspaces", {}).workspaces)) do test.neq(item.id, workspace) end
        end)

        test.it("refuses a workspace that is not an absolute path and a desktop in no workspace", function()
            local _, err = client.call(node(), "workspace_add", {path = "relative/place"})
            test.contains(tostring(err), "absolute path")
            local state = watched()
            local _, missing = client.call(node(), "desktop_workspace", {id = state.desktop, workspace = "nowhere"})
            test.contains(tostring(missing), "no such workspace")
        end)

        test.it("moves a running app to another desktop and announces it", function()
            local events = assert(process.listen(client.EVENTS, {message = true}))
            local state = watched()
            local other = tostring(call("desktop_create", {}).desktop)
            local opened = call("open", {app = PROBE, desktop = state.desktop})
            local id = tostring(opened.id)
            local moved = call("move", {id = id, desktop = other})
            test.eq(moved.desktop, other)
            local announced = next_event(events, "moved")
            test.eq((announced.instance or {desktop = ""}).desktop, other)
            local _, missing = client.call(node(), "move", {id = id, desktop = "nowhere"})
            test.contains(tostring(missing), "no such desktop")
            call("close", {id = id})
            next_event(events, "closed")
            assert(desktops.close(other))
            process.unlisten(events)
        end)

        test.it("forgets a display that leaves", function()
            local state = watched()
            local created = call("desktop_create", {})
            call("show", {desktop = created.desktop})
            call("leave", {})
            call("watch", {desktop = state.desktop})
            assert(desktops.close(tostring(created.desktop)))
        end)

        test.it("shows each desktop on one display at a time", function()
            local mine = watched()
            local other = stub()
            local theirs = assert(client.state(assert(by(other, "watch", {desktop = mine.desktop}))))
            test.neq(theirs.desktop, mine.desktop)
            test.ok(shown(theirs.desktops, mine.desktop), "the snapshot marks the desktop the test display shows")
            test.ok(shown(theirs.desktops, tostring(theirs.desktop)), "the snapshot marks the stub display's own desktop")
            local _, refused = by(other, "show", {desktop = mine.desktop})
            test.contains(tostring(refused), "shown on another display")

            local events = assert(process.listen(client.EVENTS, {message = true}))
            local created = call("desktop_create", {})
            local switched = tostring(created.desktop)
            assert(by(other, "show", {desktop = switched}))
            announced(events, "the node announces the desktop the stub switched to and frees the one it left", function(desktops)
                return shown(desktops, switched) and not shown(desktops, tostring(theirs.desktop))
            end)
            assert(process.cancel(other.pid))
            announced(events, "the node frees the desktop of a display that exits", function(desktops)
                return not shown(desktops, switched)
            end)
            assert(desktops.close(tostring(created.desktop)))
            process.unlisten(events)
            process.unlisten(other.replies :: channel.Channel)
        end)

        test.it("records the desktop a display shows", function()
            local state = watched()
            local created = call("desktop_create", {})
            call("show", {desktop = created.desktop})
            local _, err = client.call(node(), "desktop_close", {id = tostring(created.desktop)})
            test.contains(tostring(err), "a display shows that desktop")
            call("show", {desktop = state.desktop})
            assert(desktops.close(tostring(created.desktop)))
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

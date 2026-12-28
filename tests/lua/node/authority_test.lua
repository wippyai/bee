-- MIT. The node owner serves the person's displays, not the apps it runs: an
-- ordinary installed app, holding only the messaging every app holds, reaches
-- the Hive supervisor and asks for each node operation and each routed
-- service, and the node refuses it, changing nothing.
local test = require("test")
local process = require("process")
local channel = require("channel")
local system = require("system")
local time = require("time")
local tty = require("tty")
local sql = require("sql")
local client = require("client")
local desktops = require("desktops")
local security = require("security")
local funcs = require("funcs")
local uuid = require("uuid")
local bounds = require("bounds")
local app_scope = require("app_scope")
local release = require("release")

local HOSTILE = "bee.tests.node:hostile_app"
local PROBE = "bee.tests.node:probe_app"
local BROKER = "bee.tests.node:broker_probe"
local INBOX = "bee.approvals.inbox.app:app"
local ESCALATING = "bee.tests.node:escalating_app"

type Object = {[string]: unknown}
type Report = {sent: boolean, ok: boolean?, value: unknown, error: string?, viewport: Object?}

local function call(op: string, args: Object): Object
    local value, err = client.call(assert(system.node.id()), op, args)
    if not value then error(op .. ": " .. tostring(err)) end
    return value
end

-- raw_event waits for the node's next event of kind; the suite's timeout
-- bounds a wait for an event that never comes.
local function raw_event(events: unknown, kind: string): Object
    local inbox = events :: channel.Channel
    while true do
        local data: unknown = (inbox:receive() :: process.Message):payload():data()
        if type(data) == "table" and data.kind == kind then return data end
    end
end

local function shows(view: tty.Viewport, row: integer, text: string, wait: string): boolean
    local updates = assert(view:updates())
    local deadline = time.after(wait)
    while true do
        local snapshot = view:snapshot()
        if snapshot and snapshot.rows[row] and snapshot.rows[row]:find(text, 1, true) then return true end
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        if selected.channel == deadline then return false end
    end
end

local function describe(report: Report): string
    local value = report.value
    local parts = {"sent=" .. tostring(report.sent), "ok=" .. tostring(report.ok), "error=" .. tostring(report.error)}
    local function flat(prefix: string, item: unknown, depth: integer)
        if type(item) ~= "table" then parts[#parts + 1] = prefix .. "=" .. tostring(item); return end
        if depth > 2 then return end
        for key, inner in pairs(item) do flat(prefix .. "." .. tostring(key), inner, depth + 1) end
    end
    flat("value", value, 0)
    local viewport = report.viewport
    if viewport then
        parts[#parts + 1] = "viewport attached=" .. tostring(viewport.attached) .. " input=" .. tostring(viewport.input)
            .. " played=" .. tostring(viewport.played) .. " stalled=" .. tostring(viewport.stalled)
            .. " rows=[" .. tostring(viewport.rows) .. "] error=" .. tostring(viewport.error or viewport.input_error)
    end
    return table.concat(parts, " ")
end

type Hostile = {id: string, pid: string, reports: channel.Channel<process.Message>}

local function hostile(desktop: string): Hostile
    local reports = assert(process.listen("bee.tests.hostile.report", {message = true}))
    local opened = call("open", {app = HOSTILE, desktop = desktop})
    return {id = tostring(opened.id), pid = tostring(opened.pid), reports = reports}
end

-- try asks the hostile app to run op through the Hive and returns what it got.
local function try(app: Hostile, op: string, args: Object, key: string?, script: {Object}?, reply_topic: string?): Report
    assert(process.send(app.pid, "bee.tests.hostile.run", {op = op, args = args, key = key, script = script, reply_topic = reply_topic}))
    local deadline = time.after("10s")
    local selected = channel.select({app.reports:case_receive(), deadline:case_receive()})
    assert(selected.channel ~= deadline, "the hostile app did not report " .. op)
    return (selected.value :: process.Message):payload():data() :: Report
end

local function refused(report: Report, op: string)
    test.is_true(report.sent == true, op .. ": the app could not reach the supervisor: " .. describe(report))
    test.is_true(report.ok ~= true, op .. " executed for an ordinary app: " .. describe(report))
end

local function running(id: string): boolean
    for _, instance in ipairs(assert(client.state(call("list", {}))).running) do
        if instance.id == id then return true end
    end
    return false
end

local function desktop_named(title: string): string?
    for _, desktop in ipairs(assert(client.state(call("list", {}))).desktops) do
        if desktop.title == title then return desktop.id end
    end
    return nil
end

local function define_tests()
    test.describe("node authority", function()
        local events: channel.Channel<process.Message>? = nil
        local app: Hostile? = nil
        local desktop = ""

        test.before_all(function()
            events = assert(process.listen(client.EVENTS, {message = true}))
            desktop = assert(assert(client.state(call("watch", {}))).desktop)
            app = hostile(desktop)
            raw_event(events, "opened")
        end)

        test.after_all(function()
            local opened = app
            if opened then
                call("close", {id = opened.id, force = true})
                process.unlisten(opened.reports)
            end
            if events then process.unlisten(events) end
        end)

        test.it("tells an app sending the supervisor an operation itself which Bee its operations need", function()
            local report = try(assert(app), "node.list", {})
            test.eq(report.error, "update Bee on both machines (this one needs operations from Bee " .. release.version
                .. " or newer)")
            test.is_nil(report.value)
        end)

        test.it("answers a refused operation only on a reply topic within the bound dispatch uses", function()
            local bounded = "bee.tests.hostile." .. string.rep("b", 160 - #"bee.tests.hostile.")
            test.contains(tostring(try(assert(app), "node.list", {}, nil, nil, bounded).error), "update Bee on both machines")
            test.eq(try(assert(app), "node.list", {}, nil, nil, bounded .. "x").error, "no reply")
        end)

        test.it("refuses an app listing the node's state, running apps and dialogs", function()
            refused(try(assert(app), "node.list", {}), "node.list")
        end)

        test.it("refuses an app watching the node as a display", function()
            refused(try(assert(app), "node.watch", {}), "node.watch")
        end)

        test.it("refuses an app listing another app's instances", function()
            refused(try(assert(app), "node.instances", {app = PROBE}), "node.instances")
        end)

        test.it("refuses an app listing the node's workspaces", function()
            refused(try(assert(app), "node.workspaces", {}), "node.workspaces")
        end)

        test.it("refuses an app attaching to another app's window, reading its screen or typing into it", function()
            local victim = tostring(call("open", {app = PROBE, desktop = desktop}).id)
            local own = assert(tty.attach(tostring(call("attach", {id = victim}).ref)))
            assert(own:resize(120, 24))
            assert(shows(own, 12, "key none", "5s"))
            local report = try(assert(app), "node.attach", {id = victim}, "z")
            local typed = shows(own, 12, "key z", "1s")
            own:close()
            call("close", {id = victim})
            raw_event(events, "closed")
            test.is_false(typed, "the app typed into another app's window: " .. describe(report))
            refused(report, "node.attach")
        end)

        test.it("refuses an app opening an app", function()
            local report = try(assert(app), "node.open", {app = PROBE, desktop = desktop})
            if report.ok and type(report.value) == "table" then
                call("close", {id = tostring((report.value :: Object).id)})
                raw_event(events, "closed")
            end
            refused(report, "node.open")
        end)

        test.it("refuses an app moving another app to another desktop", function()
            local victim = tostring(call("open", {app = PROBE, desktop = desktop}).id)
            local spare = tostring(call("desktop_create", {title = "authority spare"}).desktop)
            local report = try(assert(app), "node.move", {id = victim, desktop = spare})
            call("close", {id = victim})
            raw_event(events, "closed")
            assert(desktops.close(spare))
            refused(report, "node.move")
        end)

        test.it("refuses an app closing another app", function()
            local victim = tostring(call("open", {app = PROBE, desktop = desktop}).id)
            local report = try(assert(app), "node.close", {id = victim, force = true})
            if running(victim) then call("close", {id = victim}) end
            raw_event(events, "closed")
            refused(report, "node.close")
        end)

        test.it("refuses an app answering another app's question", function()
            local victim = tostring(call("open", {app = BROKER, desktop = desktop,
                args = {arguments = {"accept", "Name?"}}}).id)
            local view = assert(tty.attach(tostring(call("attach", {id = victim}).ref)))
            local asked = raw_event(events, "dialog").dialog :: Object
            local report = try(assert(app), "node.answer", {id = victim, request_id = asked.request_id, action = "accept", value = "forged"})
            local answered = shows(view, 2, "answer accept forged", "1s")
            view:close()
            call("close", {id = victim, force = true})
            raw_event(events, "closed")
            test.is_false(answered, "the app answered the person's question: " .. describe(report))
            refused(report, "node.answer")
        end)

        test.it("refuses an app accepting another app's close confirmation as the person", function()
            local victim = tostring(call("open", {app = BROKER, desktop = desktop, args = {arguments = {"confirm"}}}).id)
            raw_event(events, "title")
            call("close", {id = victim})
            local asked = raw_event(events, "dialog").dialog :: Object
            local report = try(assert(app), "node.answer", {id = victim, request_id = asked.request_id, action = "accept", value = "", gesture = "enter"})
            local db = assert(sql.get("bee:db"))
            local decisions = assert(db:query([[SELECT json_extract(decision_json, '$.decision_id') AS decision_id FROM bee_approval_requests
                WHERE decision_json IS NOT NULL AND json_extract(proposal_json, '$.payload.target.instance_id') = ?]], {victim}))
            db:release()
            if running(victim) then call("close", {id = victim, force = true}) end
            raw_event(events, "closed")
            test.eq(#decisions, 0, "the app recorded the person's decision: " .. describe(report))
            refused(report, "node.answer confirm")
        end)

        test.it("refuses an app creating a desktop", function()
            local report = try(assert(app), "node.desktop_create", {title = "authority hostile"})
            local planted = desktop_named("authority hostile")
            if planted then assert(desktops.close(planted)) end
            refused(report, "node.desktop_create")
        end)

        test.it("refuses an app renaming a desktop", function()
            local spare = tostring(call("desktop_create", {title = "authority victim"}).desktop)
            local report = try(assert(app), "node.desktop_rename", {id = spare, title = "renamed by app"})
            assert(desktops.close(spare))
            refused(report, "node.desktop_rename")
        end)

        test.it("refuses an app closing a desktop without the person's confirmation", function()
            local spare = tostring(call("desktop_create", {title = "authority closing"}).desktop)
            local report = try(assert(app), "node.desktop_close", {id = spare})
            if desktop_named("authority closing") then assert(desktops.close(spare)) end
            refused(report, "node.desktop_close")
        end)

        test.it("refuses an app adding a workspace", function()
            local added = try(assert(app), "node.workspace_add", {path = "/", label = "hostile root"})
            if added.ok and type(added.value) == "table" then call("workspace_remove", {id = tostring((added.value :: Object).workspace)}) end
            refused(added, "node.workspace_add")
        end)

        test.it("refuses an app pointing a desktop at another workspace", function()
            local workspace = tostring(call("workspace_add", {path = "/", label = "authority root"}).workspace)
            local spare = tostring(call("desktop_create", {title = "authority root"}).desktop)
            local report = try(assert(app), "node.desktop_workspace", {id = spare, workspace = workspace})
            assert(desktops.close(spare))
            call("workspace_remove", {id = workspace})
            refused(report, "node.desktop_workspace")
        end)

        test.it("refuses an app process the owner never started watching the node as a display", function()
            local home = assert(client.state(call("list", {}))).home
            local actor = assert(security.new_actor("bee.application:" .. home .. ":authority-child",
                {workspace_id = home, definition_id = HOSTILE, definition_revision = "1", execution_generation = 1}))
            local child = assert(process.with_options({}):with_actor(actor):with_scope(app_scope.scope(HOSTILE))
                :spawn_monitored(HOSTILE, "bee:workers"))
            local report = try({id = "", pid = tostring(child), reports = assert(app).reports}, "node.watch", {})
            process.cancel(child)
            refused(report, "node.watch from a fresh app process")
        end)

        test.it("reports whether an app may start another process of its own", function()
            local report = try(assert(app), "spawn", {})
            local value = report.value
            if report.ok and type(value) == "table" and type(value.pid) == "string" then process.cancel(value.pid) end
            test.is_true(report.ok ~= true, "an app started a process the owner does not track: " .. describe(report))
        end)

        test.it("refuses an app calling the dispatch function itself", function()
            local deadline = math.floor(time.now():unix_nano()) + 5000000000
            local report = try(assert(app), "dispatch", {node = assert(system.node.id()), op = "node.list", args = {},
                caller = assert(app).pid, reply_topic = "bee.tests.hostile.reply", ttl = 5000000000, deadline_ns = deadline})
            refused(report, "dispatch from an app")
        end)

        test.it("refuses an app handing the node owner an operation as if the supervisor had", function()
            refused(try(assert(app), "forward", {}), "a forged supervisor operation")
        end)

        test.it("refuses an app handing a demand-driven service an operation as if the supervisor had routed it", function()
            local home = assert(client.state(call("list", {}))).home
            local expires = math.floor(time.now():unix_nano()) + 60000000000
            local report = try(assert(app), "demand", {name = "bee.gateway.external", action = "dispatch",
                value = {hive = {op = "connect", args = {workspace_id = home, name = "hostile"}, expires = expires}}})
            refused(report, "a forged demand dispatch")
            test.eq(report.error, "no reply", "a service served the forged operation: " .. describe(report))
        end)

        test.it("refuses an app a process on the dispatch function's host", function()
            local report = try(assert(app), "spawn", {host = "bee.hive.binding:dispatch"})
            local value = report.value
            if report.ok and type(value) == "table" and type(value.pid) == "string" then process.cancel(value.pid) end
            test.is_true(report.ok ~= true, "an app ran a process on the dispatch host: " .. describe(report))
        end)

        test.it("refuses an app that manages call scopes a widening into a display's operations", function()
            local opened = call("open", {app = ESCALATING, desktop = desktop})
            raw_event(events, "opened")
            local reports = assert(process.listen("bee.tests.escalating.report", {message = true}))
            local node = assert(system.node.id())
            local deadline = math.floor(time.now():unix_nano()) + 5000000000
            assert(process.send(tostring(opened.pid), "bee.tests.escalating.run", {node = node, op = "node.attach", args = {id = "none"},
                caller = tostring(opened.pid), reply_topic = "bee.tests.escalating.reply", ttl = 5000000000, deadline_ns = deadline}))
            local selected = channel.select({reports:case_receive(), time.after("10s"):case_receive()})
            process.unlisten(reports)
            call("close", {id = opened.id, force = true})
            raw_event(events, "closed")
            assert(selected.channel == reports, "the escalating app did not report")
            local report = (selected.value :: process.Message):payload():data() :: Object
            local shown = string.format("policy=%s (%s) group=%s (%s) scoped=%s (%s) dispatched=%s (%s) can_attach=%s",
                tostring(report.policy), tostring(report.policy_error), tostring(report.group), tostring(report.group_error),
                tostring(report.scoped), tostring(report.scope_error), tostring(report.dispatched), tostring(report.dispatch_error),
                tostring(report.can_attach))
            test.is_false(report.policy == true, shown)
            test.is_false(report.group == true, shown)
            test.is_false(report.dispatched == true, shown)
            test.is_false(report.can_attach == true, shown)
        end)

        test.it("keeps refusing apps and serving displays after the supervisor restarts", function()
            local supervisor = tostring(assert(process.registry.lookup("bee.hive.supervisor", process.registry.LOCAL)))
            assert(process.terminate(supervisor))
            local deadline = time.after("20s")
            local current = supervisor
            while current == supervisor do
                local found = process.registry.lookup("bee.hive.supervisor", process.registry.LOCAL)
                current = found and tostring(found) or supervisor
                if current == supervisor then
                    local selected = channel.select({time.after("50ms"):case_receive(), deadline:case_receive()})
                    assert(selected.channel ~= deadline, "the supervisor did not restart")
                end
            end
            test.is_true(call("list", {}).node == assert(system.node.id()))
            refused(try(assert(app), "node.list", {}), "node.list after the supervisor restarted")
            -- The killed supervisor is a failed service, which opens Processes
            -- on the watched desktop.
            local shown = raw_event(events, "opened").instance :: Object
            while shown.app ~= "bee.apps.processes.app:app" do shown = raw_event(events, "opened").instance :: Object end
            call("close", {id = shown.id, force = true})
            while raw_event(events, "closed").id ~= shown.id do end
        end)

        test.it("refuses an app approving a pending request by typing into Needs you", function()
            local home = assert(client.state(call("list", {}))).home
            local raw, request_error = funcs.call("bee.approvals.binding:request", {workspace_id = home, idempotency_key = uuid.v7(),
                policy = "agent-access", request_kind = "permission", proposal = {kind = "operation", ref = "authority-test", revision = "1", payload = {}},
                prompt = {text = "Authority test request"}})
            assert(not request_error, tostring(request_error))
            local requested = assert(bounds.object(raw))
            assert(requested.ok == true, tostring(requested.error))
            local approval = assert(bounds.id(assert(bounds.object(requested.value)).approval_id))
            local inbox = tostring(call("open", {app = INBOX, desktop = desktop, args = {arguments = {"--approval", approval}}}).id)
            local report = try(assert(app), "node.attach", {id = inbox}, nil, {
                {wait = "Authority test request", key_type = "enter"},
                {wait = "A Approve", key_type = "runes", key = "a"}})
            local decided = false
            local state = "pending"
            local deadline = time.after("3s")
            while not decided do
                local read = assert(bounds.object(funcs.call("bee.approvals.binding:read", {approval_id = approval})))
                local record = assert(bounds.object(read.value))
                state = tostring(record.state) .. " " .. tostring(record.decision)
                decided = tostring(record.state) ~= "pending"
                if not decided then
                    local selected = channel.select({deadline:case_receive(), time.after("100ms"):case_receive()})
                    if selected.channel == deadline then break end
                end
            end
            call("close", {id = inbox, force = true})
            raw_event(events, "closed")
            if not decided then
                local pending = assert(bounds.object(assert(bounds.object(funcs.call("bee.approvals.binding:read", {approval_id = approval}))).value))
                local withdrew = assert(bounds.object(funcs.call("bee.approvals.binding:withdraw", {approval_id = approval,
                    expected_revision = pending.revision, proposal_digest = pending.proposal_digest, reviewed_digest = pending.reviewed_digest})))
                assert(withdrew.ok == true, tostring(withdrew.error))
            end
            test.is_false(decided, "the app decided the request through Needs you (" .. state .. "): " .. describe(report))
            refused(report, "node.attach to Needs you")
        end)

        test.it("refuses an app changing the person's appearance", function()
            local theme = assert(client.state(call("list", {}))).appearance.theme.id
            refused(try(assert(app), "node.appearance", {theme = theme}), "node.appearance")
        end)

        test.it("refuses an app presenting an app as what needs the person", function()
            local home = assert(client.state(call("list", {}))).home
            local report = try(assert(app), "node.present", {workspace = home, app = PROBE, arguments = {}, request = "hostile/1"})
            if report.ok and type(report.value) == "table" then
                for _, item in ipairs(((report.value :: Object).opened or {}) :: {Object}) do
                    call("close", {id = tostring(item.id)})
                    raw_event(events, "closed")
                end
            end
            refused(report, "node.present")
        end)

        test.it("refuses an app watching approvals as this node", function()
            local home = assert(client.state(call("list", {}))).home
            refused(try(assert(app), "approvals.watch", {workspace_id = home}), "approvals.watch")
        end)

        test.it("refuses an app reading the approval feed as this node", function()
            local home = assert(client.state(call("list", {}))).home
            refused(try(assert(app), "approvals.feed_snapshot", {workspace_id = home}), "approvals.feed_snapshot")
        end)

        test.it("refuses an app starting an outside client pairing", function()
            local home = assert(client.state(call("list", {}))).home
            refused(try(assert(app), "mcp.connect", {workspace_id = home, name = "hostile"}), "mcp.connect")
        end)

        test.it("refuses an app watching threads as this node", function()
            refused(try(assert(app), "threads.watch", {}), "threads.watch")
        end)

        test.it("refuses an app delivering replicas as this node", function()
            refused(try(assert(app), "sync.receive", {}), "sync.receive")
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

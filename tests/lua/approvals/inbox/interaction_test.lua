local test = require("test")
local funcs = require("funcs")
local process = require("process")
local tty = require("tty")
local channel = require("channel")
local time = require("time")
local uuid = require("uuid")
local bounds = require("bounds")
local application = require("application")
local principal = require("principal")
local security = require("security")
local thread_harness = require("thread_harness")
local registry = require("registry")
local events = require("events")
local WORKSPACE = string.rep("a", 32)
-- HIVE is the entry whose members the inbox seams report as the cluster's
-- gossip to a window spawned with the ctx key bee.test.inbox.hive.
local HIVE = "bee.tests.approvals.inbox:hive"
local PEER = "bee-0123456789abcdef0123456789abcdef"
local function await(viewport: tty.Viewport, needles: {string}, row: integer?, duration: string?): string
    local updates = assert(viewport:updates())
    local deadline = time.after(duration or "10s")
    while true do
        local snapshot = viewport:snapshot()
        local shown = snapshot and tty.text.plain(row and (snapshot.rows[row] or "") or table.concat(snapshot.rows, "\n")) or ""
        for _, needle in ipairs(needles) do if shown:find(needle, 1, true) then return shown end end
        local selected = channel.select({updates:case_receive(), deadline:case_receive()})
        assert(selected.channel ~= deadline, "No expected screen: " .. shown)
    end
end
local function key(viewport: tty.Viewport, kind: string, text: string?)
    assert(viewport:send({type = "key", action = "press", key_type = kind, key = text or ""}))
end
local function request(prompt: string, session: string?): string
    local executor = funcs.new()
    if session then executor = assert(executor:with_actor(assert(security.new_actor(session, {workspace_id = WORKSPACE})))) end
    local raw, err = executor:call("bee.approvals.binding:request", {workspace_id = WORKSPACE, idempotency_key = uuid.v7(),
        policy = "agent-access", request_kind = "permission", proposal = {kind = "operation", ref = "review-test", revision = "1", payload = {}}, prompt = {text = prompt}})
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    assert(reply.ok == true, tostring(reply.error))
    return assert(bounds.id(assert(bounds.object(reply.value)).approval_id))
end
local function state(id: string): string
    local raw = funcs.call("bee.approvals.binding:read", {approval_id = id})
    return tostring(assert(bounds.object(assert(bounds.object(raw)).value)).state)
end
local function gossip(name: string?)
    local members = {}
    if name then members[1] = {id = PEER, meta = {["bee.machine"] = "machine-peer", ["bee.machine_name"] = name}} end
    local entry = {id = HIVE, kind = "registry.entry", meta = {type = "test_support"}, data = {members = members}}
    local changes = registry.snapshot():changes()
    if registry.get(HIVE) then changes:update(entry) else changes:create(entry) end
    local applied, err = changes:apply()
    assert(applied, tostring(err))
end
local function forget_hive()
    local changes = registry.snapshot():changes()
    changes:delete(HIVE)
    assert(changes:apply())
end
local function allowance(): string
    local raw, err = funcs.call("bee.approvals.binding:request", {workspace_id = WORKSPACE, idempotency_key = uuid.v7(),
        request_kind = "question", policy = "hive-session-agents",
        proposal = {kind = "operation", ref = "bee.threads.sessions:allowance", revision = "1", payload = {peer = PEER, workspace_id = WORKSPACE, scope = "list"}},
        prompt = {text = "Allow agents from bee " .. PEER .. " to use sessions here."},
        response_schema = {type = "object", additionalProperties = false, required = {"scope"}, properties = {
            scope = {type = "string", enum = {"list", "message", "open"}}}}})
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    assert(reply.ok == true, tostring(reply.error))
    return assert(bounds.id(assert(bounds.object(reply.value)).approval_id))
end
-- hive_window opens the inbox seeing the gossip of HIVE, with each discovery
-- of the hive's workspaces held for this process.
local function hive_window(instance: string): (tty.Viewport, string)
    local viewport = assert(tty.viewport({width = 140, height = 40}))
    local identity = assert(principal.value(WORKSPACE, instance, "bee.approvals.inbox.app:app", "1", 1))
    local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
        instance_id = instance, view_id = instance, definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
        execution_generation = 1, registry_revision = "1", launch_token = "test-token", resume_schema = "", resume_state = "", arguments = {}}
    local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
        :with_scope(application.scope("bee.approvals.inbox.app:app"))
        :with_context({["bee.test.inbox.hive"] = HIVE, ["bee.test.inbox.discover"] = tostring(process.pid())})
        :spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
    return viewport, pid
end
-- discovering waits until a discovery of node, or of the whole hive when node is
-- "*", is held.
local function discovering(discoveries: Channel<process.Message>, node: string)
    while true do
        local message = assert((discoveries:receive()))
        local payload = assert(bounds.object(message:payload():data()))
        if payload.node == node then return end
    end
end
local function define_tests()
    test.describe("Needs you names hive machines from the gossip", function()
        test.it("names the machine of an access card while its discovery is held and follows a rename", function()
            gossip("antares")
            local discoveries = assert(process.listen("bee.test.inbox.discovering", {message = true}))
            allowance()
            local viewport, pid = hive_window("hive-names")
            local ok, problem = pcall(function()
                discovering(discoveries, "*")
                local line = await(viewport, {"Allow agents from antares", "Allow agents from another machine"})
                test.contains(line, "Allow agents from antares")
                gossip("vega")
                assert(events.send("cluster", "node.updated", PEER, {}))
                await(viewport, {"Allow agents from vega"})
            end)
            assert(process.cancel(pid)); viewport:close(); process.unlisten(discoveries); forget_hive()
            assert(ok, tostring(problem))
        end)
        test.it("names a machine that joins while its discovery is held", function()
            gossip(nil)
            local discoveries = assert(process.listen("bee.test.inbox.discovering", {message = true}))
            allowance()
            local viewport, pid = hive_window("hive-joins")
            local ok, problem = pcall(function()
                discovering(discoveries, "*")
                await(viewport, {"Allow agents from another machine"})
                gossip("antares")
                assert(events.send("cluster", "node.joined", PEER, {}))
                discovering(discoveries, PEER)
                await(viewport, {"Allow agents from antares"})
            end)
            assert(events.send("cluster", "node.left", PEER, {}))
            assert(process.cancel(pid)); viewport:close(); process.unlisten(discoveries); forget_hive()
            assert(ok, tostring(problem))
        end)
    end)
    test.describe("Needs you deliberate review", function()
        test.it("cannot approve arrival or replacement until that card is opened and fully shown", function()
            local journal = thread_harness.session_owner(WORKSPACE)
            local opened = thread_harness.value(journal:call("session_create", {operation_key = uuid.v7(), title = "Clock helper", route = {delivery = "hook", provider = "claude", definition = "bee.harness.app:app"}}))
            local session = assert(bounds.id(opened.session))
            local held = assert(process.listen("bee.test.inbox.review", {message = true}))
            local acted = assert(process.listen("bee.test.inbox.decide", {message = true}))
            local id = request("Review this first request?", session)
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "review-window", "bee.approvals.inbox.app:app", "1", 1))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "review-window", view_id = "review-window", definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "test-token", resume_schema = "", resume_state = "", arguments = {"--approval", id}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app"))
                :with_context({["bee.test.inbox.review"] = tostring(process.pid())})
                :spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                local list = await(viewport, {"Review this first request?"})
                test.contains(list, "Clock helper")
                local arriving = request("New approval arrives by event")
                await(viewport, {"New approval arrives by event"}, nil, "1s")
                test.eq(state(arriving), "pending")

                test.is_nil((list:find(session, 1, true)))
                key(viewport, "runes", "a")
                await(viewport, {"Open a pending request", "Recorded:"})
                test.eq(state(id), "pending", "arrival armed an unseen approval")
                key(viewport, "enter")
                local barrier = channel.select({held:case_receive(), time.after("10s"):case_receive()})
                assert(barrier.channel == held, "card did not reach its display barrier")
                key(viewport, "runes", "a")
                assert(process.send(pid, "bee.test.inbox.display", {}))
                await(viewport, {"Reviewing request"})
                test.eq(state(id), "pending", "input queued before display approved the card")
                local second = request("Review this replacement request?", session)
                assert(process.send(pid, "bee.app.navigate", {version = 1, instance_id = launch.instance_id, view_id = launch.view_id,
                    execution_generation = 1, launch_token = launch.launch_token, arguments = {"--approval", second}}))
                await(viewport, {"Review this replacement request?"})
                key(viewport, "runes", "d")
                await(viewport, {"Open a pending request", "Recorded:"})
                test.eq(state(second), "pending", "navigation armed the replacement card")
                key(viewport, "enter")
                await(viewport, {"Reviewing request"})
                assert(viewport:resize(40, 12))
                await(viewport, {"F10 More"}, 12)
                assert(viewport:resize(120, 40))
                await(viewport, {"A Approve"}, 40)
                key(viewport, "runes", "D")
                local decision = channel.select({acted:case_receive(), time.after("10s"):case_receive()})
                assert(decision.channel == acted, "the reviewed decision did not reach the owner")
                local action = assert(bounds.object(decision.value:payload():data()))
                test.eq(action.approval_id, second, "pre-display input decided a different card")
                test.eq(action.kind, "deny")
                await(viewport, {"Denied by you", "denied by you"})
                test.eq(state(second), "decided")
                test.eq(state(id), "pending")
            end)
            assert(process.cancel(pid))
            viewport:close()
            process.unlisten(held); process.unlisten(acted)
            assert(ok, tostring(problem))
        end)
        test.it("shows a permission granted outside the open window as it commits", function()
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "access-view", "bee.approvals.inbox.app:app", "1", 1))
            local person = funcs.new():with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app"))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "access-view", view_id = "access-view", definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "test-token", resume_schema = "", resume_state = "", arguments = {}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app")):spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                local id = request("Grant this access from another window?")
                await(viewport, {"Grant this access from another window?"})
                local function permissions(): integer
                    local listed = assert(bounds.object(assert(bounds.object(person:call("bee.approvals.binding:grant", {operation = "list"}))).value))
                    return #assert(bounds.array(listed.grants, 64))
                end
                local before = permissions()
                key(viewport, "runes", "u")
                await(viewport, {tostring(before) .. " permissions"})
                local pending = assert(bounds.object(assert(bounds.object(funcs.call("bee.approvals.binding:read", {approval_id = id}))).value))
                local raw, err = person:call("bee.approvals.binding:decide", {approval_id = id, expected_revision = pending.revision,
                    proposal_digest = pending.proposal_digest, reviewed_digest = pending.reviewed_digest, decision = "approved", window_ttl_ms = 1800000})
                assert(not err, tostring(err))
                local reply = assert(bounds.object(raw))
                assert(reply.ok == true, tostring(reply.error))
                test.eq(permissions(), before + 1)
                await(viewport, {tostring(before + 1) .. " permissions"})
                local window = assert(bounds.object(assert(bounds.object(reply.value)).window_grant))
                local revoked = assert(bounds.object(person:call("bee.approvals.binding:grant", {operation = "revoke", grant_id = window.grant_id, expected_revision = 1})))
                assert(revoked.ok == true, tostring(revoked.error))
                await(viewport, {" revoked "})
            end)
            assert(process.cancel(pid))
            viewport:close()
            assert(ok, tostring(problem))
        end)
        test.it("records the person shortcut without a second confirmation on a fully shown card", function()
            local queries = assert(process.listen("bee.app.query", {message = true}))
            local raw, err = funcs.call("bee.approvals.binding:request", {contract_version = 2, workspace_id = WORKSPACE,
                idempotency_key = uuid.v7(), policy = "configuration-setup", request_kind = "permission", presentation = "inbox",
                proposal = {kind = "operation", ref = "bee.approvals:confirmation", revision = "1",
                    payload = {action = "profile.folder_trust", target = {canonical_workdir = "/work"}}},
                prompt = {text = "Trust this folder for the saved profile?"}})
            assert(not err, tostring(err))
            local envelope = assert(bounds.object(raw))
            assert(envelope.ok == true, tostring(envelope.error))
            local id = assert(bounds.id(assert(bounds.object(envelope.value)).approval_id))
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "folder-review", "bee.approvals.inbox.app:app", "1", 1))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "folder-review", view_id = "folder-review", definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "test-token", resume_schema = "", resume_state = "", arguments = {"--approval", id}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app")):spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                await(viewport, {"Trust this folder for the saved profile?"})
                key(viewport, "enter")
                await(viewport, {"Reviewing request"})
                key(viewport, "runes", "a")
                await(viewport, {"Recorded:"})
                test.eq(state(id), "decided")
                test.is_true(channel.select({queries:case_receive()}, true).default, "approval asked for another confirmation")
                local answer = assert(bounds.object(assert(bounds.object(funcs.call("bee.approvals.binding:read", {approval_id = id}))).value))
                local records = assert(bounds.object(answer.lifecycle_records))
                local decisions = assert(bounds.array(records.decisions, 64))
                local decision = assert(bounds.object(decisions[#decisions]))
                test.contains(tostring(decision.assurance_json), '"gesture":"shortcut"')
                test.contains(tostring(decision.assurance_json), '"presentation":"inbox"')
            end)
            assert(process.cancel(pid))
            viewport:close()
            process.unlisten(queries)
            assert(ok, tostring(problem))
        end)
        test.it("rejects a wildcard in Settings before requesting an approval", function()
            local queries = assert(process.listen("bee.app.query", {message = true}))
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "settings-review", "bee.apps.settings.app:app", "1", 1))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "settings-review", view_id = "settings-review", definition_id = "bee.apps.settings.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "settings-token", resume_schema = "", resume_state = "", arguments = {}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.apps.settings.app:app")):with_context({["bee.test.settings.area"] = "bee.*"})
                :spawn_monitored("bee.apps.settings.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                await(viewport, {"SETTINGS"})
                for _ = 1, 3 do key(viewport, "tab") end
                await(viewport, {"No active edit grants"})
                key(viewport, "runes", "e")
                local form = await(viewport, {"Enable editing · this workspace"})
                test.contains(form, "Test area")
                test.contains(form, "Duration")
                test.is_true(channel.select({queries:case_receive()}, true).default, "area form requested confirmation before Review")
                assert(viewport:send({type = "key", action = "press", key_type = "runes", key = "s", ctrl = true}))
                await(viewport, {"exact area name"})
                local next_query = channel.select({queries:case_receive()}, true)
                test.is_true(next_query.default, "invalid input created an approval confirmation")
            end)
            assert(process.cancel(pid)); viewport:close(); process.unlisten(queries)
            assert(ok, tostring(problem))
        end)
        test.it("follows a navigation that arrives during a sync once the sync ends, without a sync status", function()
            local syncs = assert(process.listen("bee.test.inbox.sync", {message = true}))
            local id = request("Review the request a navigation opens?")
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "navigation-review", "bee.approvals.inbox.app:app", "1", 1))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "navigation-review", view_id = "navigation-review", definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "navigation-token", resume_schema = "", resume_state = "", arguments = {}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app"))
                :with_context({["bee.test.inbox.sync"] = tostring(process.pid())})
                :spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                local held = assert((syncs:receive()))
                assert(process.send(pid, "bee.app.navigate", {version = 1, instance_id = launch.instance_id, view_id = launch.view_id,
                    execution_generation = 1, launch_token = launch.launch_token, arguments = {"--review", id}}))
                assert(process.send(tostring(held:from()), "bee.test.inbox.synced", {}))
                local updates = assert(viewport:updates())
                local deadline = time.after("10s")
                while true do
                    local snapshot = viewport:snapshot()
                    local shown = snapshot and tty.text.plain(table.concat(snapshot.rows, "\n")) or ""
                    test.is_nil(shown:find("Sync in progress", 1, true), "the navigation showed a sync status")
                    if shown:find("Reviewing request", 1, true) then
                        test.contains(shown, "Review the request a navigation opens?")
                        break
                    end
                    local selected = channel.select({updates:case_receive(), syncs:case_receive(), deadline:case_receive()})
                    assert(selected.channel ~= deadline, "the navigation never opened its request: " .. shown)
                    if selected.channel == syncs then assert(process.send(tostring(selected.value:from()), "bee.test.inbox.synced", {})) end
                end
            end)
            assert(process.cancel(pid)); viewport:close(); process.unlisten(syncs)
            assert(ok, tostring(problem))
        end)
        test.it("approves a standard pending request directly from the main list in one keypress", function()
            local id = request("Approve directly from the main list?")
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "quick-list", "bee.approvals.inbox.app:app", "1", 1))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "quick-list", view_id = "quick-list", definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "quick-token", resume_schema = "", resume_state = "", arguments = {}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app"))
                :spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                local screen = await(viewport, {"Approve directly from the main list?"})
                test.contains(screen, "A Approve")
                test.contains(screen, "D Deny")
                key(viewport, "runes", "a")
                await(viewport, {"Recorded:"})
                test.eq(state(id), "decided")
            end)
            assert(process.cancel(pid)); viewport:close()
            assert(ok, tostring(problem))
        end)
        test.it("approves a navigated pending request directly from the main list in one click while keeping keyboard guard", function()
            local id = request("Approve navigated card in one click?")
            local viewport = assert(tty.viewport({width = 120, height = 40}))
            local identity = assert(principal.value(WORKSPACE, "quick-click", "bee.approvals.inbox.app:app", "1", 1))
            local launch = {version = 1, broker_pid = tostring(process.pid()), workspace_pid = tostring(process.pid()), workspace_id = WORKSPACE,
                instance_id = "quick-click", view_id = "quick-click", definition_id = "bee.approvals.inbox.app:app", definition_revision = "1",
                execution_generation = 1, registry_revision = "1", launch_token = "quick-click-token", resume_schema = "", resume_state = "", arguments = {"--approval", id}}
            local pid = assert(process.with_options({terminal = assert(viewport:grant())}):with_actor(assert(security.new_actor(identity.id, identity.metadata)))
                :with_scope(application.scope("bee.approvals.inbox.app:app"))
                :spawn_monitored("bee.approvals.inbox.app:app", "bee:workers", launch))
            local ok, problem = pcall(function()
                await(viewport, {"Approve navigated card in one click?"})
                local footer = await(viewport, {"Approve"}, 40)
                test.is_nil(footer:find("A Approve", 1, true), "keyboard shortcut must stay hidden before explicit focus")
                key(viewport, "runes", "a")
                await(viewport, {"Open a pending request"})
                test.eq(state(id), "pending")
                local col = assert(footer:find("Approve", 1, true), "Approve button missing from footer")
                assert(viewport:send({type = "mouse", action = "press", button = "left", x = col, y = 40}))
                await(viewport, {"Recorded:"})
                test.eq(state(id), "decided")
            end)
            assert(process.cancel(pid)); viewport:close()
            assert(ok, tostring(problem))
        end)
    end)
end
return test.run_cases(define_tests)

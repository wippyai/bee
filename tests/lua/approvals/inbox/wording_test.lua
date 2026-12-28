-- MIT. How the inbox words who asks, who decided and how long an approval lasts.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local tty = require("tty")
local model = require("model")
local wire = require("wire")
local view = require("view")
local question_form = require("question_form")
local review_lines = require("review_lines")
local appearance = require("appearance")
local broad = require("broad")
type Object = {[string]: unknown}
local function reply(raw: Object): model.Reply
    local decoded = wire.decode_reply(raw)
    if not decoded then error("invalid approval reply fixture") end
    return decoded
end
local function request(id: string, state: string, prompt: string): Object
    return {approval_id = id, workspace_id = "ws-1", requester_id = "bee.test.requester", request_kind = "permission", policy = "inbox-test",
        proposal = {kind = "attempt", ref = "attempt-" .. id, revision = "r1", action_id = "action-" .. id, payload = {tool_name = "Bash", correlation_id = "c-1"}},
        proposal_digest = string.rep("b", 64), prompt = {text = prompt}, revision = 1, state = state, owner_node = "node-1",
        expires_at = "2026-09-09T10:00:00.000Z", created_at = "2026-09-09T09:00:00.000Z",
        contract = {requester = {actor_id = "bee.test.requester", definition_id = "bee.tests.approvals:requester_app"}}}
end
-- new_state: an inbox state wording requests by the shipped operation displays.
local function new_state(workspaces: {string}): model.State
    local state = model.new(workspaces, "node-1")
    state.displays = model.displays(registry.find({["meta.type"] = model.DISPLAY}))
    return state
end
local function define_tests()
    test.describe("Inbox card wording", function()
        test.it("shows broad authority on the opened card in plain groups, names each part in Details and decides it only there", function()
            local statement = string.rep("acme.verb, ", 30) .. "acme.last on everything"
            local items = {{entry = "acme.lib:rules", kind = "security.policy", power = "allows", of = statement},
                {entry = "acme.lib:main", kind = "function.lua", power = "self_grant"},
                {entry = "acme.lib:main", kind = "function.lua", power = "causes"}}
            for ref, payload in pairs({["bee.hub:apply"] = {action = "install", component = "acme/lib", version = "1.0.0", permission_changes = {}},
                ["bee.gov:establish-overlay"] = {title = "Notes", version = "1.0.0", source_workspace = "notes", migrations = {}}} :: {[string]: Object}) do
                local state = new_state({"ws-1"})
                local function shown(broad: unknown, technical: boolean?): (string, boolean)
                    payload.broad = broad
                    local item = request("broad", "pending", "Install acme/lib 1.0.0 from the Hub?")
                    item.proposal = {kind = "operation", ref = ref, revision = string.rep("a", 64), input_digest = string.rep("a", 64), payload = payload}
                    state = new_state({"ws-1"})
                    model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
                    local quick = view.quick_decidable(model.rows(state)[1], state.displays)
                    model.select(state, "broad")
                    model.apply_read(state, "broad", reply({ok = true, value = item}))
                    state.technical = technical == true
                    local drawn = view.draw(100, 60, appearance.defaults(), state, model.rows(state), 0, "")
                    return (tty.text.plain(table.concat(drawn.rows, "\n")):gsub("%s+", " ")), quick
                end
                local text, quick = shown(items)
                test.is_false(quick, ref)
                test.contains(text, "Broad authority you approve")
                test.contains(text, "Can grant itself any permission (1 part)")
                test.contains(text, "Can read the raw text of failures kept on this node (1 part)")
                test.contains(text, "Is allowed " .. statement .. " (1 rule)")
                test.is_nil((text:find("acme.lib:", 1, true)), ref)
                text = shown(items, true)
                test.contains(text, "acme.lib:rules is allowed " .. statement)
                test.contains(text, "acme.lib:main can grant itself any permission")
                test.contains(text, "acme.lib:main can read the raw text of failures kept on this node")
                for _, malformed in ipairs({{count = 1}, {"acme.lib:main can grant itself any permission"}, {{entry = "acme.lib:main", kind = "function.lua", power = "unheard_of"}},
                    {{entry = "acme.lib:main", kind = "function.lua", power = "host"}}, {items[2], items[2]}} :: {unknown}) do
                    text, quick = shown(malformed)
                    test.is_false(quick, ref)
                    test.contains(text, "Review unavailable")
                end
                text = shown({})
                test.is_nil((text:find("Broad authority", 1, true)), ref)
            end
        end)
        test.it("says that a self-edit replacing shell entries inherits the raw causes", function()
            local function drawn(replaces: {string}): string
                local item = request("shell-edit", "pending", "Change Bee?")
                item.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64),
                    input_digest = string.rep("a", 64), payload = {source_workspace = "bee.shell", version = "1.0.0",
                        subject = "self_edit", replaces = replaces}}
                local state = new_state({"ws-1"})
                model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
                model.select(state, "shell-edit")
                model.apply_read(state, "shell-edit", reply({ok = true, value = item}))
                local frame = view.draw(120, 60, appearance.defaults(), state, model.rows(state), 0, "")
                return (tty.text.plain(table.concat(frame.rows, "\n")):gsub("[%s│]+", " "))
            end
            local warning = "The shell can read the raw text of failures kept on this node"
            test.contains(drawn({"bee.shell.display:actions"}), warning)
            test.contains(drawn({"bee.apps.settings.app:view", "bee.shell:main"}), warning)
            test.is_nil((drawn({"bee.apps.settings.app:view"}):find(warning, 1, true)))
        end)
        test.it("reads the card of a library with many powerful parts as six short lines, most powerful first", function()
            local items: {Object} = {}
            local function add(entry: string, kind: string, power: string, of: string?) items[#items + 1] = {entry = "wippy.llm." .. entry, kind = kind, power = power, of = of} end
            for _, service in ipairs({"bedrock:credential_refresher.service", "google.oauth2:token_refresher.service"}) do
                add(service, "process.service", "group", "wippy.security:process of wippy/security")
                add(service, "process.service", "host", "bee:workers")
                add(service, "process.service", "starts")
            end
            add("bedrock:system_env", "env.storage.os", "environment"); add("env:envs", "env.storage.os", "environment")
            add("discovery:models", "library.lua", "registry"); add("discovery:providers", "library.lua", "registry")
            add("openai:client", "library.lua", "self_grant"); add("openai_compat:client", "library.lua", "self_grant")
            local state = new_state({"ws-1"})
            local item = request("llm", "pending", "Install wippy/llm 0.5.32 from the Hub? It asks for broad authority:\nCan grant itself any permission (2 parts)")
            item.proposal = {kind = "operation", ref = "bee.hub:apply", revision = string.rep("a", 64), input_digest = string.rep("a", 64),
                payload = {action = "install", component = "wippy/llm", version = "0.5.32", permission_changes = {}, broad = items,
                    review = {title = "Install wippy/llm 0.5.32 from the Hub?"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(88, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(listed, "◆ Can grant itself any permission (2 parts) · ◆ Runs in Bee's own worker group")
            model.select(state, "llm")
            model.apply_read(state, "llm", reply({ok = true, value = item}))
            local lines: {string} = {}
            for _, row in ipairs(view.draw(88, 30, appearance.defaults(), state, model.rows(state), 0, "").rows) do
                lines[#lines + 1] = (tty.text.plain(row):gsub("›", ""):gsub("^%s+", ""):gsub("%s+$", ""))
            end
            test.eq(table.concat(lines, "\n", 3, 12), table.concat({"Install wippy/llm 0.5.32 from the Hub?", "", "From: App", "Access: This action",
                "Broad authority you approve · Details names each part",
                "◆ Can grant itself any permission (2 parts)",
                "◆ Runs in Bee's own worker group with all its permissions (2 services)",
                "◆ Can read and change Bee's registry (2 parts)",
                "◆ Starts 2 background services by itself",
                "◆ Reads this machine's environment variables (2 parts)"}, "\n"))
            state.technical = true
            local named = tty.text.plain(table.concat(view.draw(120, 60, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n")):gsub("%s+", " ")
            for _, one in ipairs(assert(broad.items(items))) do test.contains(named, broad.statement(one)) end
        end)
        test.it("names the asking agent on a question card and quotes the agent's own words", function()
            local state = new_state({"ws-1"})
            local item = request("agent-question", "pending", "You asked me to list sessions on bee-fed-1. Please approve the request.")
            item.request_kind = "question"
            item.requesting_session = "bs:n:w:s"
            item.proposal = {kind = "operation", ref = "bee.approvals:question", revision = "1",
                payload = {binding_id = "b-1", attempt_id = "a-1", requester_name = "pi · fin2 · rel on bee-fed-2"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.is_nil((listed:find("From: Agent session", 1, true)))
            model.select(state, "agent-question")
            model.apply_read(state, "agent-question", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(opened, "From: pi · fin2 · rel on bee-fed-2")
            test.contains(opened, "Reason: \"You asked me to list sessions on bee-fed-1. Please approve the request.\"")
            test.is_nil((opened:find("│›You asked me", 1, true)))
            test.contains(opened, "An agent asks you a question")
        end)
        test.it("reads a requester label stored with a blank part as its parts alone", function()
            local state = new_state({"ws-1"})
            local item = request("old-label", "pending", "pi · fin2 ·    on bee-fed-2 asks to list sessions on bee remote-box.")
            item.request_kind, item.policy = "question", "hive-session-agents"
            item.proposal = {kind = "operation", ref = "bee.threads.sessions:peer_access", revision = "1",
                payload = {agent = "pi · fin2 ·    on bee-fed-2", requester_name = "pi · fin2 ·    on bee-fed-2", peer = "remote-box", scope = "list"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "old-label")
            model.apply_read(state, "old-label", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(opened, "From: pi · fin2 on bee-fed-2")
            test.is_nil((opened:find("·    on", 1, true)))
            test.contains(opened, "pi · fin2 on bee-fed-2 asks to list sessions on another machine")
        end)
        test.it("lists a settled confirmation without naming its action identifier as access", function()
            local state = new_state({"ws-1"})
            local item = request("settled-confirmation", "withdrawn", "Remove this profile?")
            item.proposal = {kind = "operation", ref = "bee.approvals:confirmation", revision = "1",
                payload = {action = "profile.remove", target = {profile_id = "p-1"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(listed, "Remove this profile?")
            test.is_nil((listed:find("Can use profile.remove", 1, true)))
            test.is_nil((listed:find("Remove this profile? Remove this profile?", 1, true)))
        end)
        test.it("words a single action's approval as for this action", function()
            local state = new_state({"ws-1"})
            local item = request("single-action", "pending", "Run the API")
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(listed, "pending · for this action ·")
            test.is_nil((listed:find("once", 1, true)))
        end)
        test.it("names a decision a hive peer's person made by that machine, never by an identifier", function()
            local state = new_state({"ws-1"})
            state.machines = {["node-a05c59e3"] = "bee-fed-1"}
            local item = request("decided-by-peer", "decided", "Allow this agent to list sessions")
            item.decision = "denied"
            item.decider_id = "bee.approvals.peer.node-a05c59e3"
            item.decided_at = "2026-09-09T09:30:00.000Z"
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(listed, "Denied on bee-fed-1 by its person")
            test.is_nil((listed:find("bee.approvals.peer", 1, true)))
            model.select(state, "decided-by-peer")
            model.apply_read(state, "decided-by-peer", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(opened, "Denied on bee-fed-1 by its person")
            test.is_nil((opened:find("bee.approvals.peer", 1, true)))
            state.machines = {}
            test.contains(model.decision_line(item.proposal and model.rows(state)[1].view, state.displays, state), "Denied on another machine by its person")
        end)
        test.it("says you only for a decision made on this bee", function()
            local state = new_state({"ws-1"})
            state.machines = {["node-1"] = "studio", ["node-2"] = "laptop"}
            local function decided(owner: string, decider: string): string
                local item = request("decided", "decided", "Allow this agent to list sessions")
                item.owner_node, item.decision, item.decider_id, item.decided_at = owner, "approved", decider, "2026-09-09T09:30:00.000Z"
                item.lifecycle_records = {decisions = {{decider_json = '{"actor_id":"' .. decider .. '"'
                    .. (decider:match("^bee%.application:") and ',"definition_id":"bee.approvals.inbox.app:app"' or "") .. "}"}}, grants = {}}
                local current = new_state({"ws-1"})
                current.machines = state.machines
                model.apply_inbox(current, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
                return tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), current, model.rows(current), 0, "").rows, "\n"))
            end
            test.contains(decided("node-1", "bee.application:w:inbox"), "Approved by you")
            -- The person of the other bee decided its own request there.
            test.contains(decided("node-2", "bee.application:w:inbox"), "Approved on laptop by its person")
            -- This bee's person decided the other bee's request from here.
            test.contains(decided("node-2", "bee.approvals.peer.node-1"), "Approved by you")
            test.contains(decided("node-1", "bee.approvals.peer.node-2"), "Approved on laptop by its person")
        end)
        test.it("lists a package's broad authority once and names its maker only when it has one", function()
            local state = new_state({"ws-1"})
            local item = request("broad-once", "pending", "Install acme/lib 1.0.0 from the Hub? It asks for broad authority:\nCan grant itself any permission (1 part)")
            item.proposal = {kind = "operation", ref = "bee.hub:apply", revision = string.rep("a", 64), input_digest = string.rep("a", 64),
                payload = {action = "install", component = "acme/lib", version = "1.0.0", permission_changes = {},
                    review = {title = "Install acme/lib 1.0.0 from the Hub?"}, broad = {{entry = "acme.lib:main", kind = "library.lua", power = "self_grant"}},
                    databases = {{component = "acme/lib", id = "bee.gov.grants:database.a", migrations = {"acme.lib:one", "acme.lib:two"}}}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "broad-once")
            model.apply_read(state, "broad-once", reply({ok = true, value = item}))
            local text = tty.text.plain(table.concat(view.draw(120, 40, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            local _, count = text:gsub("Can grant itself any permission", "")
            test.eq(count, 1)
            test.contains(text, "◆ Keeps its own database, which stays after removal (2 migrations)")
            test.is_nil((text:find("bee.gov.grants:", 1, true)))
            local card = assert(review_lines.card(assert(wire.decode_view((function()
                local install = request("made", "pending", "Install Notes?")
                install.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64), input_digest = string.rep("a", 64),
                    payload = {title = "Notes", version = "1.0.0", maker = "", source_workspace = "notes", migrations = {}}}
                return install
            end)()), {})))
            test.eq(card.maker, "this bee")
        end)
        test.it("counts in its header only the requests still waiting for the person", function()
            local state = new_state({"ws-1"})
            local lapsed = request("lapsed", "pending", "Run the API")
            local open_request = request("open", "pending", "Run the shell")
            open_request.expires_at = "2100-01-01T00:00:00.000Z"
            local settled = request("settled", "withdrawn", "Run the tests")
            for index, item in ipairs({lapsed, open_request, settled}) do
                model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = index, request = item}}, next_seq = index, more = false}}))
            end
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(listed, "1 pending · 3 shown")
        end)
        test.it("brings a request that starts waiting into view above an older selection", function()
            local state = new_state({"ws-1"})
            local first = request("first", "withdrawn", "Run the API")
            first.created_at = "2026-09-09T08:00:00.000Z"
            local second = request("second", "withdrawn", "Run the shell")
            second.created_at = "2026-09-09T07:00:00.000Z"
            for index, item in ipairs({first, second}) do
                model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = index, request = item}}, next_seq = index, more = false}}))
            end
            test.is_false(model.arrive(state, model.rows(state)))
            model.select(state, "second")
            local waiting = request("waiting", "pending", "Run the tests")
            waiting.created_at = "2026-09-09T09:00:00.000Z"
            waiting.expires_at = "2100-01-01T00:00:00.000Z"
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 3, request = waiting}}, next_seq = 3, more = false}}))
            test.is_true(model.arrive(state, model.rows(state)))
            test.eq(state.selected, "waiting")
            test.is_false(model.arrive(state, model.rows(state)))
            local listed = tty.text.plain(table.concat(view.draw(120, 12, appearance.defaults(), state, model.rows(state), 0, "").rows, "\n"))
            test.contains(listed, "Run the tests")
        end)
        test.it("shows agent question text and choices on the main list and expands single-choice forms", function()
            local state = new_state({"ws-1"})
            local q = request("q-first", "pending", "Ship release v0.2.1?")
            q.request_kind = "question"
            q.proposal = {kind = "operation", ref = model.QUESTION, revision = "1", payload = {}}
            q.response_schema = {type = "object", required = {"release"}, properties = {release = {type = "string", enum = {"yes", "no"}}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = q}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(140, 24, appearance.defaults(), state, model.rows(state), 0, "", nil, true).rows, "\n"))
            test.contains(listed, "Question: Ship release v0.2.1?")
            test.contains(listed, "Answer: release (yes | no)")
            model.select(state, "q-first")
            model.apply_read(state, "q-first", reply({ok = true, value = q}))
            local form = question_form.new(assert(state.detail))
            test.is_true(assert(form.form.fields[1].select).open)
            test.eq(assert(form.form.fields[1].select).highlighted, 2)
        end)
    end)
end
return test.run_cases(define_tests)

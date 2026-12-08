-- MIT. The inbox frame fits every terminal size, keeps hits inside it,
-- leads with the proposed effect, and lets no control sequence from a
-- request through.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local tty = require("tty")
local model = require("model")
local wire = require("wire")
local leases = require("leases")
local view = require("view")
local question_form = require("question_form")
local frames = require("frames")
local appearance = require("appearance")
local review_lines = require("review_lines")
type Object = {[string]: unknown}
local function reply(raw: Object): model.Reply
    local decoded = wire.decode_reply(raw)
    if not decoded then error("invalid approval reply fixture") end
    return decoded
end
local function request(id: string, state: string, prompt: string): Object
    return {approval_id = id, workspace_id = "ws-1", requester_id = "bee.test.requester", request_kind = "permission", policy = "inbox-test",
        proposal = {kind = "attempt", ref = "attempt-" .. id, revision = "r1", action_id = "action-" .. id, payload = {tool_name = "Bash", correlation_id = "c-1"}},
        proposal_digest = string.rep("b", 64), prompt = {text = prompt}, revision = 1, state = state, owner_node = "node-1", owner_incarnation = 2,
        expires_at = "2026-09-09T10:00:00.000Z", created_at = "2026-09-09T09:00:00.000Z",
        contract = {requester = {actor_id = "bee.test.requester", definition_id = "bee.tests.approvals:requester_app"}}}
end
-- new_state: an inbox state wording requests by the shipped operation displays.
local function new_state(workspaces: {string}): model.State
    local state = model.new(workspaces)
    state.displays = model.displays(registry.find({["meta.type"] = model.DISPLAY}))
    state.owners = model.owners(registry.find({["meta.type"] = model.OWNER_ACTOR}))
    return state
end
-- by_person records the decision as the owner does for a person deciding
-- through an application.
local function by_person(item: Object)
    item.lifecycle_records = {decisions = {{decider_json = '{"actor_id":"' .. tostring(item.decider_id) .. '","definition_id":"bee.approvals.inbox.app:app"}'}}, grants = {}}
end
local function define_tests()
    test.describe("Inbox frame", function()
        test.it("separates an access question into labelled facts and a local deadline", function()
            local state = new_state({"ws-1"})
            local item = request("access-card", "pending", "Misleading legacy prompt must not supply card facts")
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {requester_name = "Claude Code", review = {title = "Let this agent session use Hub and Library?", access = "Hub and Library", reason = "Read the installed applications to find the progress app."}}}
            state.requester_names = {["bee.test.requester"] = "Claude Code · hi"}
            model.select(state, "access-card")
            model.apply_read(state, "access-card", reply({ok = true, value = item}))
            local shown = view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local text = tty.text.plain(table.concat(shown.rows, "\n"))
            for _, expected in ipairs({"Let this agent session use Hub and Library?", "From: Claude Code · hi",
                "Access: Hub and Library", "Reason: Read the installed applications to find the progress app.",
                "Lasts: For this agent session", "Decide by:"}) do test.contains(text, expected) end
            test.is_nil((text:find("It asks:", 1, true)))
            test.is_nil((text:find("Asked by", 1, true)))
            test.is_nil((text:find("Decide before", 1, true)))
            local first = tty.text.plain(shown.rows[3])
            test.contains(first, "Let this agent session use")
            for _, hit in ipairs(shown.hits) do
                if hit.kind == "approve" or hit.kind == "deny" then test.eq(hit.y, 30) end
            end
            local compact = view.draw(40, 12, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            for _, hit in ipairs(compact.hits) do test.is_false(hit.kind == "approve" or hit.kind == "deny") end
        end)
        test.it("names the machine of a request that comes from another machine and keeps a local request to its folder", function()
            local state = new_state({"ws-1", "ws-2"})
            local remote = request("remote", "pending", "Remote?")
            remote.workspace_id = "ws-2"
            local near = request("near", "pending", "Near?")
            for _, item in ipairs({remote, near}) do
                item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {review = {title = "Use Progress? " .. item.approval_id, access = "Progress", reason = "Track"}}}
                model.apply_inbox(state, tostring(item.workspace_id), reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            end
            local names: {[string]: wire.Workspace} = {
                ["ws-1"] = {label = "work", folder = "root/work", machine = nil},
                ["ws-2"] = {label = "work", folder = "root/work", machine = "studio"}}
            local listed = tty.text.plain(table.concat(view.draw(160, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new(), names).rows, "\n"))
            test.contains(listed, "studio · work")
            test.contains(listed, "work / root/work")
            test.is_nil((listed:find("studio · work / ", 1, true)))
        end)
        test.it("names the machine an install came from, never its node", function()
            local state = new_state({"ws-1"})
            state.machines = {["node-far"] = "studio"}
            local item = request("install-far", "pending", "Install Notes")
            item.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64),
                input_digest = string.rep("a", 64), payload = {title = "Notes", version = "1.0.0", source_node = "node-far",
                    maker = "made by Claude Code", source_workspace = "notes",
                    resolved_capabilities = {"Use an isolated application database named notes"}, migrations = {}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "install-far", revision = 1, request = item}}, next_seq = 1, more = false}, replayed = false}))
            model.select(state, "install-far")
            model.apply_read(state, "install-far", reply({ok = true, error = nil, value = item, replayed = false}))
            local text = tty.text.plain(table.concat(view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(text, "made by Claude Code · from studio")
            test.is_nil((text:find("node-far", 1, true)))
            state.machines = {}
            local unnamed = tty.text.plain(table.concat(view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(unnamed, "from another machine")
        end)
        test.it("uses proposal fields in list rows and offers Details on the opened card", function()
            local state = new_state({"ws-1"})
            local item = request("structured", "pending", "Let this agent session use Wrong? It asks: Wrong reason")
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {review = {title = "Use Progress?", access = "Progress", reason = "Track the build"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Use Progress?")
            test.contains(listed, "Can use Progress")
            test.is_nil((listed:find("Wrong", 1, true)))
            model.select(state, "structured")
            model.apply_read(state, "structured", reply({ok = true, value = item}))
            local opened = view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local found = false
            for _, button in ipairs(assert(opened.controls).overflow) do if button.kind == "technical" and button.key == "T" and button.label == "Details" then found = true end end
            test.is_true(found)
        end)
        test.it("names the asking agent on a sender question card", function()
            local state = new_state({"ws-1"})
            local item = request("sender-question", "pending", "pi · agentB on home-box asks to message and await sessions on bee remote-box.")
            item.proposal = {kind = "operation", ref = "bee.threads.sessions:peer_access", revision = "1",
                payload = {agent = "pi · agentB on home-box", requester_name = "pi · agentB on home-box", peer = "remote-box"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "sender-question")
            model.apply_read(state, "sender-question", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(opened, "From: pi · agentB on home-box")
        end)
        test.it("names the asking agent on a question card and quotes the agent's own words", function()
            local state = new_state({"ws-1"})
            local item = request("agent-question", "pending", "You asked me to list sessions on bee-fed-1. Please approve the request.")
            item.request_kind = "question"
            item.requesting_session = "bs:n:w:s"
            item.proposal = {kind = "operation", ref = "bee.approvals:question", revision = "1",
                payload = {binding_id = "b-1", attempt_id = "a-1", requester_name = "pi · fin2 · rel on bee-fed-2"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.is_nil((listed:find("From: Agent session", 1, true)))
            model.select(state, "agent-question")
            model.apply_read(state, "agent-question", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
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
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(opened, "From: pi · fin2 on bee-fed-2")
            test.is_nil((opened:find("·    on", 1, true)))
            test.contains(opened, "pi · fin2 on bee-fed-2 asks to list sessions on another machine")
        end)
        test.it("names the requesting agent session once when its title begins with its profile", function()
            local state = new_state({"ws-1"})
            local item = request("session-card", "pending", "Let this agent session use Hive Tasks?")
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {review = {title = "Let this agent session use Hive Tasks?", access = "Hive Tasks"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "session-card")
            model.apply_read(state, "session-card", reply({ok = true, value = item}))
            state.requester_names = {["bee.test.requester"] = model.session_requester("fin2", "fin2 · list tasks")}
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(opened, "From: fin2 · list tasks")
            test.is_nil((opened:find("fin2 · fin2", 1, true)))
            test.eq(model.session_requester("fin2", "fin2"), "fin2")
            test.eq(model.session_requester("  ", "fin2"), "fin2")
            test.eq(model.session_requester("fin2", "review notes"), "fin2 · review notes")
        end)
        test.it("lists a settled confirmation without naming its action identifier as access", function()
            local state = new_state({"ws-1"})
            local item = request("settled-confirmation", "withdrawn", "Remove this profile?")
            item.proposal = {kind = "operation", ref = "bee.approvals:confirmation", revision = "1",
                payload = {action = "profile.remove", target = {profile_id = "p-1"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Remove this profile?")
            test.is_nil((listed:find("Can use profile.remove", 1, true)))
            test.is_nil((listed:find("Remove this profile? Remove this profile?", 1, true)))
        end)
        test.it("words a single action's approval as for this action", function()
            local state = new_state({"ws-1"})
            local item = request("single-action", "pending", "Run the API")
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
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
            local listed = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Denied on bee-fed-1 by its person")
            test.is_nil((listed:find("bee.approvals.peer", 1, true)))
            model.select(state, "decided-by-peer")
            model.apply_read(state, "decided-by-peer", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(opened, "Denied on bee-fed-1 by its person")
            test.is_nil((opened:find("bee.approvals.peer", 1, true)))
            state.machines = {}
            test.contains(model.decision_line(item.proposal and model.rows(state)[1].view, state.displays, state.owners, state.machines), "Denied on another machine by its person")
        end)
        test.it("names a decision Bee recorded on the person's answer as Bee's, never by a service identity", function()
            local state = new_state({"ws-1"})
            local item = request("decided-by-bee", "decided", "Allow this agent to message and await sessions on bee remote-box")
            item.proposal = {kind = "operation", ref = "bee.threads.sessions:peer_access", revision = "1", payload = {}}
            item.decision = "approved"
            item.decider_id = "bee.sessions.allowance.owner"
            item.decided_at = "2026-09-09T09:30:00.000Z"
            item.lifecycle_records = {decisions = {{decider_json = '{"actor_id":"bee.sessions.allowance.owner","actor_kind":"bee_owner"}'}}, grants = {}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Approved by Bee on your answer")
            test.is_nil((listed:find("bee.sessions.allowance.owner", 1, true)))
        end)
        test.it("names an older decision of an actor declared a Bee owner as Bee's when its record holds no actor kind", function()
            local state = new_state({"ws-1"})
            local item = request("decided-old", "decided", "Allow this agent to message and await sessions on bee remote-box")
            item.proposal = {kind = "operation", ref = "bee.threads.sessions:peer_access", revision = "1", payload = {}}
            item.decision = "approved"
            item.decider_id = "bee.sessions.allowance.owner"
            item.decided_at = "2026-09-09T09:30:00.000Z"
            item.lifecycle_records = {decisions = {{decider_json = '{"actor_id":"bee.sessions.allowance.owner","provenance":"authenticated_local_actor"}'}}, grants = {}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Approved by Bee on your answer")
            test.is_nil((listed:find("bee.sessions.allowance.owner", 1, true)))
        end)
        test.it("shows the lifetime the person chose on an approved allowance answer", function()
            local function answered(id: string, response: Object): string
                local state = new_state({"ws-1"})
                local item = request(id, "decided", "An agent asks to message and await sessions on bee remote-box")
                item.request_kind = "question"
                item.policy = "hive-session-agents"
                item.proposal = {kind = "operation", ref = "bee.threads.sessions:peer_access", revision = "1", payload = {agent = "pi · fin2 on home-box", peer = "remote-box", scope = "message"}}
                item.decision = "approved"
                item.decider_id = "bee.application:01a06e56ba587c5aa2ab9b0b63c0f001:inbox-instance"
                item.decided_at = "2026-09-09T09:30:00.000Z"
                item.response = response
                by_person(item)
                model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
                return tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            end
            local forever = answered("answered-forever", {scope = "message"})
            test.contains(forever, "until you revoke it · Approved by you")
            test.is_nil((forever:find("once", 1, true)))
            test.contains(answered("answered-hour", {scope = "message", duration_ms = 3600000}), "1 hour · Approved by you")
        end)
        test.it("shows no lifetime on a pending allowance question until the person chooses one", function()
            local state = new_state({"ws-1"})
            local item = request("pending-allowance", "pending", "Allow agents from bee remote-box to use sessions here.")
            item.request_kind = "question"
            item.policy = "hive-session-agents"
            item.proposal = {kind = "operation", ref = "bee.threads.sessions:allowance", revision = "1", payload = {peer = "remote-box", scope = "open"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "lifetime: you choose")
            test.is_nil((listed:find("once", 1, true)))
        end)
        test.it("keeps the name of a decider that is not a Bee owner", function()
            local state = new_state({"ws-1"})
            local item = request("decided-by-alice", "decided", "Let this agent session use Hub and Library?")
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {}}
            item.decision = "approved"
            item.decider_id = "bee.test.alice"
            item.decided_at = "2026-09-09T09:30:00.000Z"
            item.lifecycle_records = {decisions = {{decider_json = '{"actor_id":"bee.test.alice"}'}}, grants = {}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Approved by bee.test.alice")
            test.is_nil((listed:find("Bee on your answer", 1, true)))
        end)
        test.it("shows who decided a request and when instead of its deadline", function()
            local state = new_state({"ws-1"})
            local item = request("decided-access", "decided", "Let this agent session use Hub and Library?")
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {review = {title = "Let this agent session use Hub and Library?", access = "Hub and Library"}}}
            item.decision = "approved"
            item.decider_id = "bee.application:01a06e56ba587c5aa2ab9b0b63c0f001:inbox-instance"
            item.decided_at = "2026-09-09T09:30:00.000Z"
            by_person(item)
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local listed = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(listed, "Let this agent session use Hub and Library?")
            test.contains(listed, "Approved by you · 2026-09-09")
            test.is_nil((listed:find("Decide by", 1, true)))
            model.select(state, "decided-access")
            model.apply_read(state, "decided-access", reply({ok = true, value = item}))
            local opened = tty.text.plain(table.concat(view.draw(120, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(opened, "Approved by you · 2026-09-09")
            test.is_nil((opened:find("Decide by", 1, true)))
        end)
        test.it("shows the whole question before enabling a decision", function()
            local state = new_state({"ws-1"})
            local item = request("long-review", "pending", string.rep("Read these terms carefully. ", 14) .. "Last consequence: files change.")
            model.select(state, "long-review")
            model.apply_read(state, "long-review", reply({ok = true, value = item}))
            local shown = view.draw(40, 12, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            for _, hit in ipairs(shown.hits) do test.is_false(hit.kind == "approve" or hit.kind == "deny") end
        end)
        test.it("cannot decide when a wide character does not fit the review", function()
            local state = new_state({"ws-1"})
            local item = request("wide-text", "pending", "Review 🧭 navigation?")
            model.select(state, "wide-text")
            model.apply_read(state, "wide-text", reply({ok = true, value = item}))
            for _, width in ipairs({1, 2, 3}) do
                local drawn = view.draw(width, 40, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
                test.eq(#drawn.rows, 40)
                test.is_nil(drawn.review_total)
                for _, hit in ipairs(drawn.hits) do test.is_false(hit.kind == "approve" or hit.kind == "deny") end
            end
        end)
        test.it("uses a person's app name instead of raw request and session identities", function()
            local state = new_state({"ws-1"})
            local item = request("identity-card", "pending", "Let this agent session use Hub and Library? It asks: Install a clock.")
            item.requester_id = "bs:node:workspace:session"
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {requester_name = "Clock helper", duration = "For this agent session", access_summary = "Find and install apps"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local shown = tty.text.plain(table.concat(view.draw(120, 40, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
            test.contains(shown, "Clock helper")
            test.contains(shown, "For this agent session")
            test.is_nil((shown:find("bs:node", 1, true)))
        end)
        test.it("renders a typed question form with answer controls at narrow and wide sizes", function()
            local item = request("question-form", "pending", "Choose a count and mode")
            item.request_kind = "question"
            item.response_schema = {type = "object", required = {"count", "mode"}, properties = {
                count = {type = "integer"}, mode = {type = "string", enum = {"one", "two"}}}}
            local state = new_state({"ws-1"})
            model.select(state, "question-form")
            model.apply_read(state, "question-form", reply({ok = true, value = item}))
            local opened = question_form.new(assert(state.detail))
            question_form.input(opened, {type = "paste", text = "3"}, {rows = {}, hits = {}})
            test.eq(assert(opened.form.fields[1].text).value, "3")
            for _, width in ipairs({32, 80, 160}) do
                local drawn = question_form.draw(width, 24, appearance.defaults(), opened)
                test.contains(tty.text.plain(table.concat(drawn.rows, "\n")), "count *")
                test.contains(tty.text.plain(table.concat(drawn.rows, "\n")), "mode *")
                local submit = false
                for _, hit in ipairs(drawn.hits) do if hit.kind == "submit" then submit = true end end
                test.is_true(submit)
                for _, row in ipairs(drawn.rows) do test.eq(tty.text.width(row), width) end
            end
        end)
        test.it("never presents a snapshot reset as an unavailable workspace", function()
            local state = new_state({"ws-1"})
            test.is_true(model.apply_inbox(state, "ws-1", {kind = "failure", code = "RESET_REQUIRED", message = "approval snapshot identity mismatch"}))
            local shown = view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            test.contains(table.concat(shown.rows, "\n"), "Refreshing approvals")
            for _, row in ipairs(shown.rows) do
                test.is_nil((tty.text.plain(row):find("unavailable", 1, true)))
                test.is_nil((tty.text.plain(row):find("RESET_REQUIRED", 1, true)))
            end
        end)
        test.it("shows a permanent snapshot failure instead of an unfinished refresh", function()
            local state = new_state({"ws-1"})
            test.is_false(model.apply_inbox(state, "ws-1", {kind = "failure", code = "UNAVAILABLE", message = "approval snapshot identity mismatch"}))
            local shown = view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local text = tty.text.plain(table.concat(shown.rows, "\n"))
            test.contains(text, "unavailable: approval snapshot identity mismatch")
            test.is_nil((text:find("Refreshing approvals", 1, true)))
        end)
        test.it("leads MCP pairing cards with the client name and the requested trait summary", function()
            local state = new_state({"ws-1"})
            local item = request("mcp-card", "pending", "A legacy paragraph with different content")
            item.proposal = {kind = "operation", ref = "bee.gateway:access", revision = "1", payload = {review = {title = "Pair external MCP client Terminal Claude", access = "Read Bee documentation and this client's thread", reason = "Pair this terminal"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            local shown = view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            test.contains(tty.text.plain(shown.rows[3]), "Pair external MCP client Terminal Claude")
            test.contains(tty.text.plain(shown.rows[4]), "Can use Read Bee documentation and this client's thread")
            test.is_nil((tty.text.plain(shown.rows[4]):find("attempt", 1, true)))
        end)
        test.it("lays out complete request cards and drops the summary first on narrow screens", function()
            local state = new_state({"ws-1"})
            local item = request("small-card", "pending", "Run the API checks?")
            item.window_max_ttl_ms = 1800000
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            for _, width in ipairs({32, 48, 80, 160}) do
                local shown = view.draw(width, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
                local hit = frames.hit(shown.hits, 2, 3)
                test.eq(hit and hit.kind, "row")
                test.eq(hit and hit.height, width < 60 and 2 or 3)
                local title = shown.rows[3]:gsub("\27%[[0-9;]*m", "")
                test.contains(title, "◷")
                test.contains(title, "Run the API")
                test.is_true(shown.rows[3]:find("\27%[[%d;]*;1m") ~= nil or shown.rows[3]:find("\27[1m", 1, true) ~= nil)
                local last = math.floor(width < 60 and 4 or 5)
                test.contains(shown.rows[last], "pending")
                test.contains(shown.rows[last], "for this action")
                if width >= 60 then
                    test.contains(title, "App")
                    test.contains(shown.rows[4], "Bash")
                    test.contains(shown.rows[5], "Decide by:")
                end
                for y = 3, last do
                    local target = frames.hit(shown.hits, 2, y)
                    test.eq(target and target.key, "small-card")
                end
                test.is_nil(frames.hit(shown.hits, 2, last + 1))
                for _, row in ipairs(shown.rows) do test.eq(tty.text.width(row), width) end
            end
        end)
        test.it("moves selection and scroll offsets by whole cards", function()
            local state = new_state({"ws-1"})
            local changes: {Object} = {}
            for index = 1, 12 do changes[index] = {seq = index, request = request("card-" .. tostring(index), "pending", "Request " .. tostring(index))} end
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = changes, next_seq = 12, more = false}}))
            for _, width in ipairs({40, 80, 160}) do
                local rows = model.rows(state)
                model.select(state, rows[1].approval_id)
                local first = view.draw(width, 18, appearance.defaults(), state, rows, 0, "", leases.new())
                test.eq(first.capacity, width < 60 and 4 or 3)
                model.move(state, first.capacity)
                local next = view.draw(width, 18, appearance.defaults(), state, rows, first.offset, "", leases.new())
                test.eq(next.offset, 1)
                local selected = assert(model.selected_row(state))
                local count = 0
                for _, hit in ipairs(next.hits) do
                    if hit.kind == "row" then
                        count = count + 1
                        test.eq(hit.index, next.offset + count)
                        test.eq(hit.height, width < 60 and 2 or 3)
                        for y = hit.y, hit.y + hit.height - 1 do test.eq(frames.hit(next.hits, 2, y).key, hit.key) end
                        if hit.key == selected.approval_id then test.eq(hit.index, first.capacity + 1) end
                    end
                end
                test.eq(count, next.capacity)
                local clicked = frames.hit(next.hits, 2, 4)
                model.select(state, assert(clicked).key)
                test.eq(model.selected_row(state).approval_id, rows[next.offset + 1].approval_id)
                model.move(state, -1)
                local back = view.draw(width, 18, appearance.defaults(), state, rows, next.offset, "", leases.new())
                test.eq(back.offset, 0)
            end
        end)
        test.it("offers only capped windows and one-key re-allow choices on a short prompt", function()
            local state = new_state({"ws-1"})
            local item = request("window", "pending", "Write exactly one file")
            item.window_max_ttl_ms = 1800000
            item.reallow = true
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "window")
            model.apply_read(state, "window", reply({ok = true, value = item}))
            local drawn = view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local text = table.concat(drawn.rows):gsub("\27%[[0-9;]*m", "")
            -- The prompt leads with the question; identities and scope are details.
            test.ok(text:find("Write exactly one file", 1, true) ~= nil)
            test.is_nil((text:find("Subject:", 1, true)))
            test.ok(text:find("Access: Bash", 1, true) ~= nil)
            test.is_nil((text:find("attempt-window", 1, true)))
            local thirty = false
            for _, button in ipairs(assert(drawn.controls).overflow) do if button.label == "Re-allow 30 min" then thirty = true end end
            test.is_true(thirty)
            state.technical = true
            local technical = table.concat(view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows):gsub("\27%[[0-9;]*m", "")
            test.ok(technical:find("bee.test.requester", 1, true) ~= nil)
            state.technical = false
            for _, hit in ipairs(drawn.hits) do test.ok(hit.kind ~= "allow_longer") end
            item.window_max_ttl_ms = 14400000
            model.apply_read(state, "window", reply({ok = true, value = item}))
            drawn = view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            text = table.concat(drawn.rows)
            local longer = false
            for _, button in ipairs(assert(drawn.controls).overflow) do if button.label == "Re-allow longer" then longer = true end end
            test.is_true(longer)
        end)

        test.it("names a governance lease grant App updates in Your access", function()
            local state, slice = new_state({"ws-1"}), leases.new()
            state.grants_view = true
            state.grants = {{grant_id = "lease-1", domain = "governance_lease", owner_node = "node-1", workspace_id = "ws-1",
                requester_id = "node-1", granted_by = "person", subject = {principal_id = "node-1"},
                scope = {type = "exact", parameters = {target = "app"}}, terms = {kind = "until_revoked", time_basis = "absolute"},
                provenance = {kind = "legacy"}, metadata = {}, state = "active", revision = 1, used = 0, reserved = 0,
                created_at = "2026-09-09T09:00:00.000Z"}}
            local drawn = view.draw(120, 36, appearance.defaults(), state, {}, 0, "", slice)
            test.contains(table.concat(drawn.rows), "App updates for")
        end)

        test.it("keeps Grants discoverable and selectable through shared More at both sizes", function()
            for _, size in ipairs({{80, 24}, {120, 36}}) do
                local state, slice = new_state({"ws-1"}), leases.new()
                local menu = frames.menu()
                local drawn = view.draw(size[1], size[2], appearance.defaults(), state, {}, 0, "Open a pending request before deciding", slice)
                frames.render(drawn, menu, appearance.defaults())
                test.contains(drawn.rows[math.floor(size[2])], "R Refresh")
                test.is_true(drawn.rows[math.floor(size[2])]:find("? help", 1, true) ~= nil)
                test.contains(drawn.rows[math.floor(size[2])], "F10 More")
                frames.route(menu, {type = "key", action = "press", key_type = "f10"})
                drawn = view.draw(size[1], size[2], appearance.defaults(), state, {}, 0, "", slice)
                frames.render(drawn, menu, appearance.defaults())
                test.is_true(table.concat(drawn.rows):find("U  Your access", 1, true) ~= nil)
                local event = frames.route(menu, {type = "key", action = "press", key_type = "runes", key = "U"})
                test.eq(event and event.type, "mouse")
                local hit = event and frames.hit(drawn.hits, event.x or 0, event.y or 0)
                test.eq(hit and hit.kind, "windows")
                for _, row in ipairs(drawn.rows) do test.eq(tty.text.width(row), size[1]) end
                frames.route(menu, {type = "key", action = "press", key_type = "runes", key = "?"})
                drawn = view.draw(size[1], size[2], appearance.defaults(), state, {}, 0, "", slice)
                frames.render(drawn, menu, appearance.defaults())
                test.is_true(table.concat(drawn.rows):find("U  Your access", 1, true) ~= nil)
                test.is_nil((table.concat(drawn.rows):find("Approve 0", 1, true)))
            end
        end)
        test.it("asks to install an exact app version with approve or deny only, the question first", function()
            local state = new_state({"ws-1"})
            local item = request("install", "pending", "Install Bee application tally 1.0.0. It adds no permissions.")
            item.proposal = {kind = "operation", ref = leases.ACTIVATION, revision = "r1", payload = {version = "1.0.0"}}
            item.window_max_ttl_ms = 14400000
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "install")
            model.apply_read(state, "install", reply({ok = true, value = item}))
            local drawn = view.draw(120, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local rows: {string} = {}
            for index, row in ipairs(drawn.rows) do rows[index] = row:gsub("\27%[[0-9;]*m", "") end
            test.ok(table.concat(rows):find("Install Bee application tally 1.0.0", 1, true) ~= nil)
            local text = table.concat(rows)
            test.is_nil((text:find("Duration:", 1, true)))
            test.ok(rows[24]:find("A Approve", 1, true) ~= nil)
            test.ok(rows[24]:find("D Deny", 1, true) ~= nil)
            for _, hit in ipairs(drawn.hits) do test.ok(hit.kind ~= "allow_30" and hit.kind ~= "allow_longer") end
            test.is_nil((rows[24]:find("allow once", 1, true)))
        end)
        test.it("keeps lease and grant decisions out of the primary row", function()
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local shown = view.draw(size[1], size[2], appearance.defaults(), new_state({"ws-1"}), {}, 0, "", leases.new())
                local row = shown.rows[math.floor(size[2])]
                test.is_nil((row:find("Approve", 1, true)))
                test.is_nil((row:find("Deny", 1, true)))
                test.is_nil((row:find("Lease", 1, true)))
                test.is_nil((row:find("Grant", 1, true)))
                test.is_true(row:find("More", 1, true) ~= nil)
            end
        end)
        test.it("shows the command and effect after a long session and workspace identity", function()
            local session = "bs:" .. string.rep("n", 36) .. ":" .. string.rep("w", 32) .. ":" .. string.rep("s", 36)
            local prompt = "Session " .. session .. " in workspace " .. string.rep("w", 32)
                .. " asks Bash {\"command\":\"touch inbox-proof.txt\"} (leave the requested marker)"
            local state = new_state({"ws-1"})
            local item = request("permission-command", "pending", prompt)
            model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
            model.select(state, "permission-command")
            model.apply_read(state, "permission-command", reply({ok = true, value = item}))
            for _, width in ipairs({80, 160}) do
                local shown = view.draw(width, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
                local plain = table.concat(shown.rows, "\n"):gsub("\27%[[0-9;]*m", "")
                test.ok(plain:find("inbox-proof.txt", 1, true) ~= nil, plain)
                test.ok(plain:find("requested%s+marker") ~= nil, plain)
            end
        end)
        test.it("keeps rows, detail and hits inside every terminal size and strips hostile text", function()
            local state = new_state({"ws-1"})
            local changes: {Object} = {}
            for index = 1, 12 do
                changes[#changes + 1] = {seq = index, approval_id = "r" .. tostring(index), revision = 1, request = request("r" .. tostring(index), index % 3 == 0 and "expired" or "pending", "touch proof.txt \27[31mred\27[0m\r\7 line")}
            end
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {changes = changes, next_seq = 12, more = false}, replayed = false}))
            model.select(state, "r5")
            model.apply_read(state, "r5", reply({ok = true, error = nil, value = request("r5", "pending", "touch proof.txt \27[2J"), replayed = false}))
            model.toggle_technical(state)
            for _, width in ipairs({1, 12, 40, 80, 140}) do
                for _, height in ipairs({1, 3, 8, 14, 30}) do
                    local frame = view.draw(width, height, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
                    test.eq(#frame.rows, height)
                    for _, row in ipairs(frame.rows) do
                        test.eq(tty.text.width(row), width)
                        test.is_nil((row:find("\27[31m", 1, true)))
                        test.is_nil((row:find("\27[2J", 1, true)))
                        test.is_nil((row:find("\r", 1, true)))
                        test.is_nil((row:find("\7", 1, true)))
                    end
                    for _, hit in ipairs(frame.hits) do
                        test.is_true(hit.x >= 1 and hit.y >= 1)
                        test.is_true(hit.x + hit.width - 1 <= width)
                        test.is_true(hit.y + hit.height - 1 <= height)
                        test.not_nil(frames.hit(frame.hits, hit.x, hit.y))
                    end
                end
            end
            local frame = view.draw(100, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local text = table.concat(frame.rows, "\n")
            test.is_true(text:find("Effect: Bash", 1, true) ~= nil)
            test.is_true(text:find("Digest", 1, true) ~= nil)
            test.is_nil((text:find("Allow once", 1, true)))
            local approve = false
            for _, hit in ipairs(frame.hits) do if hit.kind == "approve" then approve = true end end
            test.is_false(approve)
            model.toggle_technical(state)
            test.contains(table.concat(view.draw(100, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"), "A Approve")
        end)
        test.it("shows saved workspace names and effect cards at both frame sizes", function()
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local state = new_state({"ws-1"})
                local item = request("card-1", "pending", "Run the API checks?")
                model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
                local shown = view.draw(size[1], size[2], appearance.defaults(), state, model.rows(state), 0, "Decision needed", leases.new(),
                    {["ws-1"] = {label = "Bee", folder = "bee-uisessions"}})
                test.eq(#shown.rows, size[2])
                for _, row in ipairs(shown.rows) do test.eq(tty.text.width(row), size[1]) end
                local plain = table.concat(shown.rows, "\n"):gsub("\27%[[0-9;]*m", "")
                test.is_true(plain:find("NEEDS YOU", 1, true) ~= nil)
                test.is_true(plain:find("Bee / bee-uisessions", 1, true) ~= nil)
                test.is_nil((plain:find("attempt-card-1", 1, true)))
                test.is_true(shown.rows[math.floor(size[2])]:find("Enter Open", 1, true) ~= nil)
            end
        end)
        test.it("shows catalog capability and delta on the ordinary approval screen", function()
            local state = new_state({"ws-1"})
            local item = request("grant-1", "pending", "Install Tally?")
            local proposal = assert(bounds.object(item.proposal))
            proposal.payload = {permission_changes = {"added: Read owned threads"},
                resolved_capabilities = {"Read owned threads"}}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "grant-1", revision = 1, request = item}},
                next_seq = 1, more = false}, replayed = false}))
            model.select(state, "grant-1")
            model.apply_read(state, "grant-1", reply({ok = true, error = nil, value = item, replayed = false}))
            local frame = view.draw(100, 24, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local visible = table.concat(frame.rows, "\n")
            test.is_true(visible:find("Change: added: Read owned threads", 1, true) ~= nil)
            test.is_true(visible:find("Allows: Read owned threads", 1, true) ~= nil)
        end)
        test.it("asks an install question once, with each fact on its own line and the tools agents see", function()
            local state = new_state({"ws-1"})
            local item = request("install-1", "pending", "Install Notes 1.0.0 (made by Claude Code · this bee)? It adds: ...")
            item.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64),
                input_digest = string.rep("a", 64), payload = {title = "Notes", version = "1.0.0",
                    maker = "made by Claude Code", source_workspace = "notes",
                    permission_changes = {"added: Use an isolated application database named notes"},
                    resolved_capabilities = {"Use an isolated application database named notes",
                        "Let agents you enable call notes_add, notes_list as this application, with this application's grants"},
                    migrations = {{id = "app.notes:create_notes", target_db = "notes"}}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "install-1", revision = 1, request = item}}, next_seq = 1, more = false}, replayed = false}))
            model.select(state, "install-1")
            model.apply_read(state, "install-1", reply({ok = true, error = nil, value = item, replayed = false}))
            local drawn = view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local rows: {string} = {}
            for index, row in ipairs(drawn.rows) do rows[index] = row:gsub("\27%[[0-9;]*m", "") end
            local text = table.concat(rows, "\n")
            test.is_true(text:find("▣ Install Notes 1.0.0", 1, true) ~= nil)
            test.is_true(text:find("made by Claude Code · this bee", 1, true) ~= nil)
            test.is_true(text:find("It can", 1, true) ~= nil)
            test.is_true(text:find("◆ Use an isolated application database named notes", 1, true) ~= nil)
            test.is_true(text:find("call notes_add, notes_list", 1, true) ~= nil)
            test.is_true(text:find("It changes your data", 1, true) ~= nil)
            test.is_true(text:find("◆ changes the \"notes\" database (create_notes) — this stays after removal", 1, true) ~= nil)
            test.is_true(text:find("For this version in this workspace.", 1, true) ~= nil)
            -- Each fact once: no paragraph, no change list, no repeated capability.
            test.is_nil((text:find("It adds:", 1, true)))
            test.is_nil((text:find("Change:", 1, true)))
            test.is_nil((text:find("added:", 1, true)))
            local first = text:find("Use an isolated application database named notes", 1, true)
            test.is_nil((text:find("Use an isolated application database named notes", (first or 0) + 1, true)))
            test.is_nil((text:find("app.notes:", 1, true)))
            local approve, deny = false, false
            for _, hit in ipairs(drawn.hits) do
                if hit.kind == "approve" then approve = true end
                if hit.kind == "deny" then deny = true end
            end
            test.is_true(approve and deny)
            test.is_true(rows[36]:find("F10 More", 1, true) ~= nil)
            for _, row in ipairs(drawn.rows) do test.eq(tty.text.width(row), 120) end
        end)
        test.it("shows a decided install with the same card, one decision line and raw ids only under T", function()
            local state = new_state({"ws-1"})
            local item = request("decided-1", "decided", "Install Tasks 1.0.0 (made by Claude Code · this bee)? It adds: ...")
            item.decision = "approved"
            item.decider_id = "bee.application:01a06e56ba587c5aa2ab9b0b63c0f001:inbox-instance"
            by_person(item)
            item.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64),
                input_digest = string.rep("a", 64), payload = {title = "Tasks", version = "1.0.0",
                    maker = "made by Claude Code", source_workspace = "tasks",
                    permission_changes = {"added: Use an isolated application database named tasks"},
                    resolved_capabilities = {"Use an isolated application database named tasks"},
                    migrations = {{id = "app.tasks:create_tasks", target_db = "tasks"}}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "decided-1", revision = 1, request = item}}, next_seq = 1, more = false}, replayed = false}))
            model.select(state, "decided-1")
            model.apply_read(state, "decided-1", reply({ok = true, error = nil, value = item, replayed = false}))
            local function drawn_text(): string
                local rows = view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows
                local plain: {string} = {}
                for index, row in ipairs(rows) do plain[index] = row:gsub("\27%[[0-9;]*m", "") end
                return table.concat(plain, "\n")
            end
            local text = drawn_text()
            test.is_true(text:find("▣ Install Tasks 1.0.0", 1, true) ~= nil)
            test.is_true(text:find("made by Claude Code · this bee", 1, true) ~= nil)
            test.is_true(text:find("It can", 1, true) ~= nil)
            test.is_true(text:find("It changes your data", 1, true) ~= nil)
            test.is_true(text:find("For this version in this workspace.", 1, true) ~= nil)
            test.is_true(text:find("Approved by you", 1, true) ~= nil)
            test.is_nil((text:find("Change:", 1, true)))
            test.is_nil((text:find("Capability:", 1, true)))
            test.is_nil((text:find("Migration:", 1, true)))
            test.is_nil((text:find("bee.application:", 1, true)))
            local first = text:find("Use an isolated application database named tasks", 1, true)
            local second = text:find("Use an isolated application database named tasks", (first or 0) + 1, true)
            test.is_nil(second)
            local summary_row = view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows[3]
            test.contains(tty.text.plain(summary_row), "Install Tasks")
            model.toggle_technical(state)
            test.is_true(drawn_text():find("bee.application:01a06e56ba587c5aa2ab9b0b63c0f001:inbox-instance", 1, true) ~= nil)
        end)
        test.it("names what an upgrade adds under Now also and keeps the technical lines behind T", function()
            local state = new_state({"ws-1"})
            local item = request("upgrade-1", "pending", "Install Notes 1.1.0?")
            item.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64),
                input_digest = string.rep("a", 64), payload = {title = "Notes", version = "1.1.0", source_workspace = "notes",
                    grant_predecessor_digest = string.rep("c", 64),
                    permission_changes = {"added: Read owned threads"},
                    resolved_capabilities = {"Use an isolated application database named notes", "Read owned threads"}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "upgrade-1", revision = 1, request = item}}, next_seq = 1, more = false}, replayed = false}))
            model.select(state, "upgrade-1")
            model.apply_read(state, "upgrade-1", reply({ok = true, error = nil, value = item, replayed = false}))
            local text = table.concat(view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n")
            test.is_true(text:find("Now also", 1, true) ~= nil)
            test.is_true(text:find("◆ Read owned threads", 1, true) ~= nil)
            test.is_nil((text:find("added:", 1, true)))
            model.toggle_technical(state)
            local technical = table.concat(view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n")
            test.is_true(technical:find("Allows: Read owned threads", 1, true) ~= nil)
        end)
        test.it("shows a driver install with the driver glyph and a list row without the paragraph", function()
            local state = new_state({"ws-1"})
            local item = request("driver-1", "pending", "Install agent driver stub 1.0.0? It adds no permissions. Applies to this exact version.")
            item.proposal = {kind = "operation", ref = "bee.gov:establish-overlay", revision = string.rep("a", 64),
                input_digest = string.rep("a", 64), payload = {title = "Stub", version = "1.0.0", subject = "driver",
                    source_workspace = "stub", resolved_capabilities = {}, permission_changes = {}}}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "driver-1", revision = 1, request = item}}, next_seq = 1, more = false}, replayed = false}))
            local listed = table.concat(view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n")
            local listed_rows = view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows
            test.contains(tty.text.plain(listed_rows[3]), "◷")
            test.contains(tty.text.plain(listed_rows[5]), "pending")
            test.is_true(listed:find("Install driver Stub 1.0.0", 1, true) ~= nil)
            test.is_nil((listed:find("Applies to this exact version", 1, true)))
            model.select(state, "driver-1")
            model.apply_read(state, "driver-1", reply({ok = true, error = nil, value = item, replayed = false}))
            local text = table.concat(view.draw(120, 36, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n")
            test.is_true(text:find("⌁ Install driver Stub 1.0.0", 1, true) ~= nil)
        end)
        test.it("keeps the full bounded capability review visible at desktop height", function()
            local state = new_state({"ws-1"})
            local item = request("grant-many", "pending", "Install the requested capabilities?")
            local changes: {string} = {}
            local resolved: {string} = {}
            for index = 1, 8 do
                changes[index] = "added: Capability " .. tostring(index)
                resolved[index] = "Capability " .. tostring(index)
            end
            local proposal = assert(bounds.object(item.proposal))
            proposal.payload = {permission_changes = changes, resolved_capabilities = resolved}
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {
                changes = {{seq = 1, approval_id = "grant-many", revision = 1, request = item}},
                next_seq = 1, more = false}, replayed = false}))
            model.select(state, "grant-many")
            model.apply_read(state, "grant-many", reply({ok = true, error = nil, value = item, replayed = false}))
            local visible = table.concat(view.draw(100, 30, appearance.defaults(), state,
                model.rows(state), 0, "", leases.new()).rows, "\n")
            test.is_true(visible:find("Change: added: Capability 8", 1, true) ~= nil)
            test.is_true(visible:find("Allows: Capability 8", 1, true) ~= nil)
        end)
        test.it("offers no decision without an opened pending request or while one awaits the owner", function()
            local state = new_state({"ws-1"})
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {changes = {{seq = 1, approval_id = "r1", revision = 1, request = request("r1", "pending", "x")}}, next_seq = 1, more = false}, replayed = false}))
            model.select(state, "r1")
            local function offers(kind: string): boolean
                local frame = view.draw(100, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
                for _, hit in ipairs(frame.hits) do if hit.kind == kind then return true end end
                return false
            end
            test.is_false(offers("approve"))
            model.apply_read(state, "r1", reply({ok = true, error = nil, value = request("r1", "pending", "x"), replayed = false}))
            test.is_true(offers("approve"))
            test.not_nil(model.decision_intent(state, "q1", "approved"))
            test.is_false(offers("approve"))
            test.is_false(offers("refresh"))
        end)
        test.it("names the empty inbox's next action and keeps hints beside a status", function()
            local state = new_state({"ws-1"})
            local empty = view.draw(100, 20, appearance.defaults(), state, model.rows(state), 0, "Refreshed", leases.new())
            local rows: {string} = {}
            for index, row in ipairs(empty.rows) do rows[index] = row:gsub("\27%[[0-9;]*m", "") end
            test.is_true(rows[3]:find("No decisions needed", 1, true) ~= nil)
            test.is_true(rows[4]:find("R refreshes", 1, true) ~= nil)
            test.is_true(rows[18]:find("Refreshed", 1, true) ~= nil)
            test.contains(rows[20], "R Refresh")
            local idle = view.draw(80, 20, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows[20]:gsub("\27%[[0-9;]*m", "")
            test.contains(idle, "R Refresh")
            test.is_true(idle:find("? help", 1, true) ~= nil)
            test.is_nil((idle:find("…", 1, true)))
        end)
        test.it("marks the selected request without color and counts pending requests in the header", function()
            local state = new_state({"ws-1"})
            model.apply_inbox(state, "ws-1", reply({ok = true, error = nil, value = {changes = {
                {seq = 1, approval_id = "r1", revision = 1, request = request("r1", "pending", "x")},
                {seq = 2, approval_id = "r2", revision = 1, request = request("r2", "pending", "y")}}, next_seq = 2, more = false}, replayed = false}))
            model.select(state, "r2")
            local drawn = view.draw(100, 20, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            local rows: {string} = {}
            for index, row in ipairs(drawn.rows) do rows[index] = row:gsub("\27%[[0-9;]*m", "") end
            test.is_true(rows[1]:find("2 pending · 2 shown", 1, true) ~= nil)
            test.eq(rows[3]:sub(1, 1), " ")
            test.eq(rows[7]:sub(1, #"›"), "›")
            model.apply_read(state, "r2", reply({ok = true, error = nil, value = request("r2", "pending", "y"), replayed = false}))
            model.toggle_technical(state)
            local detailed = table.concat(view.draw(100, 20, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n")
            test.is_true(detailed:find("F10 More", 1, true) ~= nil)
            local details_button = false
            for _, button in ipairs(assert(view.draw(100, 20, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).controls).overflow) do
                if button.kind == "technical" and button.label == "Hide details" then details_button = true end
            end
            test.is_true(details_button)
        end)
        test.describe("a hive session allowance request", function()
            local function allowance(ref: string, kind: string, payload: Object, prompt: string): Object
                local item = request("allow-" .. kind, "pending", prompt)
                item.request_kind = kind
                item.policy = "hive-session-agents"
                item.proposal = {kind = "operation", ref = ref, revision = "1", payload = payload}
                return item
            end
            local function drawn(state: model.State, item: Object): (string, string)
                model.apply_inbox(state, "ws-1", reply({ok = true, value = {changes = {{seq = 1, request = item}}, next_seq = 1, more = false}}))
                local listed = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
                model.select(state, tostring(item.approval_id))
                model.apply_read(state, tostring(item.approval_id), reply({ok = true, value = item}))
                local opened = tty.text.plain(table.concat(view.draw(140, 30, appearance.defaults(), state, model.rows(state), 0, "", leases.new()).rows, "\n"))
                return listed, opened
            end
            local stored = "Allow agents from bee node-far to use sessions here. Choose List sessions, Message and await, or Open sessions, and how long."
            test.it("names the machine of an inbound request in the row and the detail, never its node", function()
                local state = new_state({"ws-1"})
                state.machines = {["node-far"] = "studio"}
                local listed, opened = drawn(state, allowance("bee.threads.sessions:allowance", "question",
                    {peer = "node-far", workspace_id = "ws-1", scope = "message"}, stored))
                for _, text in ipairs({listed, opened}) do
                    test.contains(text, "Allow agents from studio")
                    test.is_nil((text:find("node-far", 1, true)))
                    test.is_nil((text:find("bee node", 1, true)))
                end
            end)
            test.it("names an unknown machine another machine", function()
                local state = new_state({"ws-1"})
                local listed, opened = drawn(state, allowance("bee.threads.sessions:allowance", "question",
                    {peer = "node-far", workspace_id = "ws-1"}, stored))
                for _, text in ipairs({listed, opened}) do
                    test.contains(text, "Allow agents from another machine")
                    test.is_nil((text:find("node-far", 1, true)))
                end
            end)
            test.it("names the machine an agent asks to use", function()
                local state = new_state({"ws-1"})
                state.machines = {["node-far"] = "studio"}
                local listed, opened = drawn(state, allowance("bee.threads.sessions:peer_access", "question",
                    {peer = "node-far", workspace_id = "ws-1", destination = "d", subject = "s", scope = "open", agent = "An agent in notes on this bee"},
                    "An agent in notes on this bee asks to open and control sessions on bee node-far."))
                for _, text in ipairs({listed, opened}) do
                    test.contains(text, "An agent in notes on this bee asks to open and control sessions on studio")
                    test.is_nil((text:find("node-far", 1, true)))
                end
            end)
            test.it("words a stored window request from its payload", function()
                local machines = {["node-far"] = "studio"}
                local outbound = allowance("bee.threads.sessions:peer_access", "permission",
                    {peer = "node-far", workspace_id = "ws-1", destination = "d", subject = "s", scope = "list", agent = "An agent"},
                    "Allow this agent to use sessions on bee node-far with list scope; person consent: x")
                test.eq(review_lines.allowance_text(outbound, machines), "Allow this agent to list sessions on studio")
                local inbound = allowance("bee.threads.sessions:allowance", "permission",
                    {peer = "node-far", workspace_id = "ws-1", scope = "message"}, "Allow agents from bee node-far with message scope; person consent: x")
                test.eq(review_lines.allowance_text(inbound, {}), "Allow agents from another machine to message and await sessions")
                test.is_nil(review_lines.allowance_text(request("other", "pending", "Other"), machines))
            end)
        end)
        test.it("shows keyboard guidance when no operation needs attention", function()
            local state = new_state({"ws-1"})
            local frame = view.draw(100, 20, appearance.defaults(), state, model.rows(state), 0, "", leases.new())
            test.is_true(table.concat(frame.rows, "\n"):find("R refreshes", 1, true) ~= nil)
        end)
    end)
end
return test.run_cases(define_tests)

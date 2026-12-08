-- MIT
local test = require("test")
local security = require("security")
local bounds = require("bounds")
local funcs = require("funcs")
local registry = require("registry")
local json = require("json")
local hash = require("hash")
local allowances = require("allowances")
local harness = require("harness")
local WORKSPACE = string.rep("a", 32)
local APP = "bee.harness.app:app"
local function request(operation: string, arguments: {[string]: unknown}?): {[string]: unknown}
    return {application = APP, workspace_id = WORKSPACE, service = "sessions", operation = operation,
        arguments = arguments or {}, idempotency_key = arguments and arguments.operation_key or "test-key"}
end
local function asking(operation: string, peer: string, arguments: {[string]: unknown}?): {[string]: unknown}
    local asked = request(operation, arguments)
    asked.origin = {session = "bs:" .. peer .. ":" .. WORKSPACE .. ":agent", thread_id = "thread-" .. peer, workspace_id = WORKSPACE}
    return asked
end
local function consent(scope: string, duration: integer?): {[string]: unknown}
    local raw, err = funcs.call("bee.threads.sessions.binding:allowance", {operation = "grant", peer = "peer-a",
        workspace_id = WORKSPACE, scope = scope, duration_ms = duration})
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end
local function revoke()
    assert(funcs.call("bee.threads.sessions.binding:allowance", {operation = "revoke", peer = "peer-a", workspace_id = WORKSPACE}))
end
local function authorized(asked: {[string]: unknown}, caller: string, node: string): (unknown?, string?)
    local raw, err = funcs.new():with_actor(assert(security.new_actor("bee.hive.supervisor"))):call("bee.tests.threads.sessions:hive_authorize_probe",
        {request = asked, caller = caller, node = node})
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    return reply.ok == true and {} or nil, type(reply.error) == "string" and reply.error or nil
end
local function authority(method: string, request: {[string]: unknown}): {[string]: unknown}
    local caller = funcs.new():with_actor(assert(security.new_actor("bee.sessions.allowance.owner", {workspace_id = WORKSPACE})))
    local raw, err = caller:call("bee.approvals.binding:" .. method, request)
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    assert(reply.ok == true, assert(json.encode(reply)))
    return assert(bounds.object(reply.value))
end
local function needs(peer: string): {[string]: unknown}
    local listed = authority("list", {workspace_id = WORKSPACE})
    for _, raw in ipairs(assert(bounds.array(listed.requests, 64))) do
        local view = assert(bounds.object(raw))
        local proposal = assert(bounds.object(view.proposal))
        local payload = assert(bounds.object(proposal.payload))
        if payload.peer == peer and view.request_kind == "question" then return view end
    end
    error("peer has no Needs you request")
end
local function answer(view: {[string]: unknown}, revision: unknown, response: unknown): {[string]: unknown}
    local caller = funcs.new():with_actor(assert(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
        {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"})))
    local raw, err = caller:call("bee.approvals.binding:decide", {approval_id = view.approval_id, expected_revision = revision,
        proposal_digest = view.proposal_digest, decision = "approved", response = response})
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end
local function decide(view: {[string]: unknown}, revision: unknown): {[string]: unknown}
    return answer(view, revision, {scope = "message", duration_ms = 3600000})
end
local function directory(): {[string]: unknown}
    local raw, err = funcs.call("bee.threads.sessions.binding:allowance", {operation = "list", workspace_id = WORKSPACE})
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end
local DESTINATION = string.rep("b", 32)
local function deny(view: {[string]: unknown}): {[string]: unknown}
    local caller = funcs.new():with_actor(assert(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
        {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"})))
    local raw, err = caller:call("bee.approvals.binding:decide", {approval_id = view.approval_id, expected_revision = view.revision,
        proposal_digest = view.proposal_digest, decision = "denied"})
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end
local function outbound(operation: string, subject: string?, action: string?): {[string]: unknown}
    local raw, err = funcs.call("bee.threads.sessions.binding:peer_access", {workspace_id = WORKSPACE, subject = subject or "agent-out",
        peer = "receiver-node", destination = DESTINATION, operation = operation, action = action})
    assert(not err, tostring(err))
    return assert(bounds.object(raw))
end
local function outbound_question_of(subject: string): {[string]: unknown}
    local listed = authority("list", {workspace_id = WORKSPACE})
    for _, raw in ipairs(assert(bounds.array(listed.requests, 64))) do
        local view = assert(bounds.object(raw))
        local proposal = assert(bounds.object(view.proposal))
        local payload = assert(bounds.object(proposal.payload))
        if proposal.ref == "bee.threads.sessions:peer_access" and payload.subject == subject then return view end
    end
    error("no outbound question of " .. subject)
end
local function outbound_question(subject: string?): {[string]: unknown}
    local listed = authority("list", {workspace_id = WORKSPACE})
    for _, raw in ipairs(assert(bounds.array(listed.requests, 64))) do
        local view = assert(bounds.object(raw))
        local proposal = assert(bounds.object(view.proposal))
        local payload = assert(bounds.object(proposal.payload))
        if proposal.ref == "bee.threads.sessions:peer_access" and view.state == "pending" and (subject == nil or payload.subject == subject) then return view end
    end
    error("no outbound question")
end
local function define_tests()
    test.describe("Hive Sessions authorization", function()
        test.it("projects exact exposure and workspace authority from a trusted grant", function()
            local actor = assert(security.new_actor("bee.hive.member.peer-a", {node = "peer-a", workspace_id = WORKSPACE,
                session_operations = {"bee.threads.sessions.binding:list"}, workspace_permissions = {"bee.sessions.workspace.list"}}))
            local exposure = assert(security.policy("bee.security.hive:session_exposure"))
            test.eq(exposure:evaluate(actor, "hive.expose.policy", "bee.threads.sessions.binding:list"), "allow")
            test.eq(assert(security.named_scope("bee.security.hive:hive_exposure_scope")):evaluate(actor, "hive.expose.policy", "bee.threads.sessions.binding:list"), "allow")
            test.is_true(exposure:evaluate(actor, "hive.expose.policy", "bee.threads.sessions.binding:send") ~= "allow")
            local workspace = assert(security.policy("bee.threads.sessions.security:peer_workspace_policy"))
            test.eq(workspace:evaluate(actor, "bee.sessions.workspace.list", WORKSPACE), "allow")
            test.is_true(workspace:evaluate(actor, "bee.sessions.workspace.send", WORKSPACE) ~= "allow")
        end)
        test.it("refuses peers without destination allowance", function()
            local invocation, err = authorized(request("list"), "{peer-a@workers|1}", "receiver")
            test.is_nil(invocation)
            test.contains(tostring(err), "allowance")
        end)
        test.it("uses common grants and observes central revocation immediately", function()
            test.eq(consent("message", 3600000).ok, true)
            test.eq(#assert(registry.find({["meta.type"] = "bee.sessions.allowance"})), 0)
            local listed = authority("grant", {operation = "list", workspace_id = WORKSPACE})
            local found = false
            for _, raw in ipairs(assert(bounds.array(listed.grants, 64))) do
                local grant = assert(bounds.object(raw))
                if grant.domain == "approval_window" then
                local view = authority("read", {approval_id = grant.approval_id})
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.peer == "peer-a" then
                    found = true
                    test.eq(payload.scope, "message")
                    local decisions = assert(bounds.array(assert(bounds.object(view.lifecycle_records)).decisions, 8))
                    test.contains(tostring(assert(bounds.object(decisions[#decisions])).decider_json), '"actor_kind":"bee_owner"')
                    authority("grant", {operation = "revoke", grant_id = grant.grant_id,expected_revision = grant.revision})
                end
                end
            end
            test.is_true(found)
            test.is_nil(authorized(request("list"), "{peer-a@workers|1}", "receiver"))
        end)
        test.it("raises no question for a peer call that no agent session made", function()
            test.is_nil(authorized(request("list"), "{peer-browse@workers|1}", "receiver"))
            local listed = authority("list", {workspace_id = WORKSPACE})
            for _, raw in ipairs(assert(bounds.array(listed.requests, 64))) do
                local view = assert(bounds.object(raw))
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                test.is_true(payload.peer ~= "peer-browse")
            end
        end)
        test.it("records one Needs you request and gives agents no consent management authority", function()
            local asked = asking("list", "peer-request")
            authorized(asked, "{peer-request@workers|1}", "receiver")
            authorized(asked, "{peer-request@workers|2}", "receiver")
            local listed = authority("list", {workspace_id = WORKSPACE})
            local found = 0
            for _, raw in ipairs(assert(bounds.array(listed.requests, 64))) do
                local view = assert(bounds.object(raw))
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.peer == "peer-request" then found = found + 1 end
            end
            test.eq(found, 1)
            test.eq(#assert(registry.find({["meta.type"] = "bee.sessions.allowance"})), 0)
            local policy = assert(security.policy("bee.threads.sessions.security:person_allowance_policy"))
            local actor = assert(security.new_actor("bee.hive.member.peer-request", {workspace_id = WORKSPACE, node = "peer-request"}))
            test.is_true(policy:evaluate(actor, "bee.sessions.allowance.manage", WORKSPACE) ~= "allow")
        end)
        test.it("consumes the person's revision-bound scope and duration answer", function()
            test.is_nil(authorized(asking("list", "peer-answer"), "{peer-answer@workers|1}", "receiver"))
            local view = needs("peer-answer")
            test.eq(decide(view, 0).ok, false)
            test.eq(decide(view, view.revision).ok, true)
            test.not_nil(authorized(asking("send", "peer-answer", {session = "bs:receiver:" .. WORKSPACE .. ":s", input = "hi", operation_key = "answer-k"}), "{peer-answer@workers|2}", "receiver"))
            test.is_nil(authorized(asking("open", "peer-answer", {spec = {definition = "d"}, operation_key = "answer-open"}), "{peer-answer@workers|2}", "receiver"))
            local active = authority("grant_window", {operation = "list", workspace_id = WORKSPACE})
            local found = false
            for _, raw in ipairs(assert(bounds.array(active.grants, 64))) do
                local grant = assert(bounds.object(raw))
                local view = authority("read", {approval_id = grant.grant_id})
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.peer == "peer-answer" then
                    found = true
                    test.eq(payload.scope, "message")
                    test.eq(grant.until_ms, assert(bounds.integer(grant.granted_ms)) + 3600000)
                end
            end
            test.is_true(found)
            test.eq(#assert(registry.find({["meta.type"] = "bee.sessions.allowance"})), 0)
        end)
        test.it("resumes a centrally consumed consent without recreating a revoked window", function()
            test.is_nil(authorized(asking("list", "peer-resume"), "{peer-resume@workers|1}", "receiver"))
            local view = needs("peer-resume")
            test.eq(decide(view, view.revision).ok, true)
            view = needs("peer-resume")
            local permission = authority("request", {workspace_id = WORKSPACE, idempotency_key = tostring(view.approval_id) .. ".window",
                request_kind = "permission", policy = "hive-session-agents",
                proposal = {kind = "operation", ref = "bee.threads.sessions:allowance", revision = "1",
                    payload = {peer = "peer-resume", workspace_id = WORKSPACE, scope = "message"}},
                prompt = {text = "Allow agents from bee peer-resume with message scope; person consent: " .. tostring(view.approval_id)}})
            authority("consume", {approval_id = view.approval_id, proposal_digest = view.proposal_digest,
                effect_key = permission.approval_id, owner_incarnation = view.owner_incarnation})
            test.not_nil(authorized(asking("list", "peer-resume"), "{peer-resume@workers|1}", "receiver"))
            authority("grant_window", {operation = "revoke", grant_id = permission.approval_id})
            test.is_nil(authorized(asking("list", "peer-resume"), "{peer-resume@workers|1}", "receiver"))
            test.is_nil(authorized(asking("list", "peer-resume"), "{peer-resume@workers|1}", "receiver"))
        end)
        test.it("downgrades a peer scope and revokes every central window for that peer", function()
            test.eq(consent("open", 3600000).ok, true)
            test.eq(consent("list", 3600000).ok, true)
            test.not_nil(authorized(request("list"), "{peer-a@workers|1}", "receiver"))
            test.is_nil(authorized(request("send", {session = "bs:receiver:" .. WORKSPACE .. ":s", input = "hi", operation_key = "downgrade"}), "{peer-a@workers|1}", "receiver"))
            local listed = authority("grant_window", {operation = "list", workspace_id = WORKSPACE})
            local found = 0
            for _, raw in ipairs(assert(bounds.array(listed.grants, 64))) do
                local window = assert(bounds.object(raw))
                local permission = authority("read", {approval_id = window.grant_id})
                local data = assert(bounds.object(assert(bounds.object(permission.proposal)).payload))
                if data.peer == "peer-a" then found = found + 1; test.eq(data.scope, "list") end
            end
            test.eq(found, 1)
            revoke()
            test.is_nil(authorized(request("list"), "{peer-a@workers|1}", "receiver"))
        end)
        test.it("withdraws a pending question when consent is revoked through the Sessions contract", function()
            authorized(asking("list", "peer-withdraw"), "{peer-withdraw@workers|1}", "receiver")
            local view = needs("peer-withdraw")
            local raw, err = funcs.call("bee.threads.sessions.binding:allowance", {operation = "revoke", peer = "peer-withdraw", workspace_id = WORKSPACE})
            test.is_nil(err)
            test.eq(assert(bounds.object(raw)).ok, true)
            local caller = funcs.new():with_actor(assert(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
                {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"})))
            local read = assert(bounds.object((caller:call("bee.approvals.binding:read", {approval_id = view.approval_id}))))
            test.eq(assert(bounds.object(read.value)).state, "withdrawn")
            test.eq(decide(view, view.revision).ok, false)
            test.is_nil(authorized(asking("list", "peer-withdraw"), "{peer-withdraw@workers|2}", "receiver"))
        end)
        test.it("answers a denied peer question as declined for the asking session and asks again for another session", function()
            local function from(session: string): {[string]: unknown}
                local asked = request("list")
                asked.origin = {session = "bs:peer-deny:" .. WORKSPACE .. ":" .. session, thread_id = "thread-" .. session, workspace_id = WORKSPACE}
                return asked
            end
            local _, held = authorized(from("one"), "{peer-deny@workers|1}", "receiver")
            test.contains(tostring(held), "Needs you holds the request")
            local first = needs("peer-deny")
            test.eq(deny(first).ok, true)
            local _, declined = authorized(from("one"), "{peer-deny@workers|2}", "receiver")
            test.contains(tostring(declined), "declined")
            test.is_true(tostring(declined):find("Needs you holds", 1, true) == nil)
            local _, again = authorized(from("one"), "{peer-deny@workers|3}", "receiver")
            test.contains(tostring(again), "declined")
            local count = 0
            for _, item in ipairs(assert(bounds.array(authority("list", {workspace_id = WORKSPACE}).requests, 64))) do
                local view = assert(bounds.object(item))
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.peer == "peer-deny" then count = count + 1 end
            end
            test.eq(count, 1)
            local _, other = authorized(from("two"), "{peer-deny@workers|4}", "receiver")
            test.contains(tostring(other), "Needs you holds the request")
            test.eq(needs("peer-deny").state, "pending")
        end)
        test.it("asks again when the peer's earlier question was withdrawn and reports only a pending request as held", function()
            authorized(asking("list", "peer-again"), "{peer-again@workers|1}", "receiver")
            local first = needs("peer-again")
            local raw = funcs.call("bee.threads.sessions.binding:allowance", {operation = "revoke", peer = "peer-again", workspace_id = WORKSPACE})
            test.eq(assert(bounds.object(raw)).ok, true)
            local _, err = authorized(asking("list", "peer-again"), "{peer-again@workers|2}", "receiver")
            test.contains(tostring(err), "Needs you holds the request")
            local pending = 0
            for _, item in ipairs(assert(bounds.array(authority("list", {workspace_id = WORKSPACE}).requests, 64))) do
                local view = assert(bounds.object(item))
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.peer == "peer-again" and view.state == "pending" then
                    pending = pending + 1
                    test.is_true(view.approval_id ~= first.approval_id)
                end
            end
            test.eq(pending, 1)
            authorized(asking("list", "peer-again"), "{peer-again@workers|3}", "receiver")
            local count = 0
            for _, item in ipairs(assert(bounds.array(authority("list", {workspace_id = WORKSPACE}).requests, 64))) do
                local view = assert(bounds.object(item))
                local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
                if payload.peer == "peer-again" then count = count + 1 end
            end
            test.eq(count, 2)
        end)
        test.it("holds one question for an agent that may not use sessions on another bee and grants it once answered", function()
            local first = outbound("bee.threads.sessions:contract.send")
            test.eq(first.ok, true)
            test.eq(assert(bounds.object(first.value)).granted, false)
            local view = outbound_question()
            local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
            test.eq(payload.scope, "message")
            test.eq(payload.destination, DESTINATION)
            test.is_nil((tostring(json.encode(view)):find("bee.workspaces", 1, true)))
            test.eq(outbound("bee.threads.sessions:contract.send").ok, true)
            test.eq(outbound_question().approval_id, view.approval_id)
            test.eq(answer(view, view.revision, {scope = "message", duration_ms = 3600000}).ok, true)
            test.eq(assert(bounds.object(outbound("bee.threads.sessions:contract.send").value)).granted, true)
            test.eq(assert(bounds.object(outbound("bee.threads.sessions:contract.await").value)).granted, true)
            test.eq(assert(bounds.object(outbound("bee.threads.sessions:contract.open").value)).granted, false)
            test.eq(assert(bounds.object(outbound("bee.threads.sessions:contract.send", "other-agent").value)).granted, false)
            local raw = funcs.call("bee.threads.sessions.binding:allowance", {operation = "list", workspace_id = WORKSPACE, subject = "agent-out"})
            local items = assert(bounds.array(assert(bounds.object(assert(bounds.object(raw)).value)).items, 64))
            test.eq(#items, 1)
            local item = assert(bounds.object(items[1]))
            test.eq(item.peer, "receiver-node")
            test.eq(item.scope, "message")
            local other = funcs.call("bee.threads.sessions.binding:allowance", {operation = "list", workspace_id = WORKSPACE, subject = "other-agent"})
            test.eq(#assert(bounds.array(assert(bounds.object(assert(bounds.object(other)).value)).items, 64)), 0)
            test.eq(directory().ok, true)
        end)
        test.it("answers a denied peer request as declined and asks again only for a new action", function()
            local subject = "agent-denied"
            local send = "bee.threads.sessions:contract.send"
            local first = assert(bounds.object(outbound(send, subject, "action-1").value))
            test.eq(first.granted, false)
            test.eq(first.outcome, "pending")
            local view = outbound_question(subject)
            test.eq(deny(view).ok, true)
            local retry = assert(bounds.object(outbound(send, subject, "action-1").value))
            test.eq(retry.granted, false)
            test.eq(retry.outcome, "denied")
            test.eq(retry.approval_id, view.approval_id)
            local again = assert(bounds.object(outbound(send, subject, "action-1").value))
            test.eq(again.outcome, "denied")
            local asked = assert(bounds.object(outbound(send, subject, "action-2").value))
            test.eq(asked.outcome, "pending")
            test.is_true(asked.approval_id ~= view.approval_id)
            test.eq(outbound_question(subject).approval_id, asked.approval_id)
        end)
        test.it("withdraws the pending request an agent's newer action replaces", function()
            local subject = "agent-superseded"
            local send = "bee.threads.sessions:contract.send"
            local first = assert(bounds.object(outbound(send, subject, "action-1").value))
            local second = assert(bounds.object(outbound(send, subject, "action-2").value))
            test.is_true(first.approval_id ~= second.approval_id)
            local old = authority("read", {approval_id = first.approval_id})
            test.eq(old.state, "withdrawn")
            test.eq(authority("read", {approval_id = second.approval_id}).state, "pending")
        end)
        test.it("lets the Sessions owner read the application overlays a profile's traits live in", function()
            local policy = assert(security.policy("bee.threads.sessions.security:owner_registry_read_policy"))
            local actor = assert(security.new_actor("bee.hive.member.peer-a", {node = "peer-a", workspace_id = WORKSPACE}))
            test.eq(policy:evaluate(actor, "registry.overlay.get", "bee.gov.apps:overlay.hivetasks"), "allow")
        end)
        test.it("names the asking agent by its driver, title and machine and never by an identifier", function()
            test.eq(allowances.agent_label({provider = "pi", title = "agentB"}, "bee-fed-3"), "pi · agentB on bee-fed-3")
            test.eq(allowances.agent_label({title = "agentB"}, nil), "agentB")
            test.eq(allowances.agent_label({provider = " ", title = "fin2"}, "bee-fed-3"), "fin2 on bee-fed-3")
            test.eq(allowances.agent_label({provider = "pi", title = " "}, "bee-fed-3"), "pi on bee-fed-3")
            test.eq(allowances.agent_label(nil, "bee-fed-3"), "An agent on bee-fed-3")
            test.eq(allowances.agent_label({provider = "pi", title = "rel", effective_profile = {name = "fin2"}}, "bee-fed-2"), "pi · fin2 · rel on bee-fed-2")
            test.eq(allowances.agent_label({provider = "pi", title = "fin2 · list", effective_profile = {name = "fin2"}}, "bee-fed-2"), "pi · fin2 · list on bee-fed-2")
            test.eq(allowances.agent_label({provider = "pi", title = "fin2", effective_profile = {name = " "}}, nil), "pi · fin2")
            outbound("bee.threads.sessions:contract.send", "action:" .. string.rep("e", 64))
            local view = outbound_question()
            local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
            test.is_true(type(payload.agent) == "string" and payload.agent:find("action:", 1, true) == nil)
        end)
        test.it("names the asking session in the question the person reads when the gateway asks without an actor of its own", function()
            local created = harness.value(harness.session_owner(WORKSPACE):call("session_create", {operation_key = harness.key(), title = "agentB", route = {}}))
            local session = assert(bounds.id(created.session))
            local gateway = funcs.new():with_scope(security.new_scope({assert(security.policy("bee.gateway.security:peer_access_call_policy"))}))
            local raw, err = gateway:call("bee.threads.sessions.binding:peer_access", {workspace_id = WORKSPACE, subject = session,
                peer = "receiver-node", destination = DESTINATION, operation = "bee.threads.sessions:contract.send"})
            assert(not err, tostring(err))
            test.eq(assert(bounds.object(raw)).ok, true)
            local view = outbound_question(session)
            local payload = assert(bounds.object(assert(bounds.object(view.proposal)).payload))
            test.contains(tostring(payload.agent), "agentB")
            test.eq(payload.requester_name, payload.agent)
        end)
        test.it("names a session for the question it asks the person by driver, profile, title and machine", function()
            local created = harness.value(harness.session_owner(WORKSPACE):call("session_create", {operation_key = harness.key(), title = "namedAgent", route = {}}))
            local session = assert(bounds.id(created.session))
            local gateway = funcs.new():with_scope(security.new_scope({assert(security.policy("bee.gateway.security:peer_access_call_policy"))}))
            local raw, err = gateway:call("bee.threads.sessions.binding:agent_name", {workspace_id = WORKSPACE, session = session})
            assert(not err, tostring(err))
            local reply = assert(bounds.object(raw))
            test.eq(reply.ok, true)
            test.contains(tostring(assert(bounds.object(reply.value)).name), "namedAgent")
        end)
        test.it("lists the access a session was just granted before the agent asks again", function()
            local created = harness.value(harness.session_owner(WORKSPACE):call("session_create", {operation_key = harness.key(), title = "grantedAgent", route = {}}))
            local session = assert(bounds.id(created.session))
            local gateway = funcs.new():with_scope(security.new_scope({assert(security.policy("bee.gateway.security:peer_access_call_policy"))}))
            local raw, err = gateway:call("bee.threads.sessions.binding:peer_access", {workspace_id = WORKSPACE, subject = session,
                peer = "receiver-node", destination = DESTINATION, operation = "bee.threads.sessions:contract.send"})
            assert(not err, tostring(err))
            local view = outbound_question_of(session)
            local answered = answer(view, view.revision, {scope = "message"})
            test.eq(answered.ok, true)
            local listed, list_error = funcs.call("bee.threads.sessions.binding:allowance", {operation = "list", workspace_id = WORKSPACE, subject = session})
            assert(not list_error, tostring(list_error))
            local items = assert(bounds.array(assert(bounds.object(assert(bounds.object(listed)).value)).items, 64))
            test.eq(#items, 1)
            test.eq(assert(bounds.object(items[1])).scope, "message")
        end)
        test.it("withdraws the pending question of a session that ended and keeps one a live session still asks", function()
            local gateway = funcs.new():with_scope(security.new_scope({assert(security.policy("bee.gateway.security:peer_access_call_policy"))}))
            local owner = harness.session_owner(WORKSPACE)
            local function asking(title: string): string
                local created = harness.value(owner:call("session_create", {operation_key = harness.key(), title = title, route = {}}))
                local session = assert(bounds.id(created.session))
                local raw, err = gateway:call("bee.threads.sessions.binding:peer_access", {workspace_id = WORKSPACE, subject = session,
                    peer = "receiver-node", destination = DESTINATION, operation = "bee.threads.sessions:contract.send"})
                assert(not err, tostring(err))
                test.eq(assert(bounds.object(raw)).ok, true)
                return session
            end
            local ended = asking("endingAgent")
            local live = asking("liveAgent")
            local stopped = asking("stoppedAgent")
            harness.value(owner:call("session_transition", {session = stopped, state = "suspended", operation_key = harness.key()}))
            local closing = owner:call("session_transition", {session = ended, state = "closing", operation_key = harness.key()})
            harness.value(closing)
            local raw, err = funcs.call("bee.threads.sessions.binding:withdraw_stale", {workspace_id = WORKSPACE})
            assert(not err, tostring(err))
            local reply = assert(bounds.object(raw))
            test.eq(reply.ok, true)
            test.eq(authority("read", {approval_id = outbound_question_of(ended).approval_id}).state, "withdrawn")
            test.eq(authority("read", {approval_id = outbound_question_of(stopped).approval_id}).state, "withdrawn")
            test.eq(authority("read", {approval_id = outbound_question_of(live).approval_id}).state, "pending")
        end)
        test.it("withdraws a pending peer question of a previous run that names no asking session", function()
            authority("request", {workspace_id = WORKSPACE, idempotency_key = "peer-unnamed", request_kind = "question", policy = "hive-session-agents",
                proposal = {kind = "operation", ref = "bee.threads.sessions:allowance", revision = "1", payload = {peer = "peer-unnamed", workspace_id = WORKSPACE, scope = "list"}},
                prompt = {text = "Allow agents from bee peer-unnamed to use sessions here."},
                response_schema = {type = "object", additionalProperties = false, required = {"scope"}, properties = {scope = {type = "string", enum = {"list", "message", "open"}}}}})
            local view = needs("peer-unnamed")
            test.eq(view.state, "pending")
            local kept, kept_error = funcs.call("bee.threads.sessions.binding:withdraw_stale", {workspace_id = WORKSPACE})
            assert(not kept_error, tostring(kept_error))
            test.eq(assert(bounds.object(kept)).ok, true)
            test.eq(authority("read", {approval_id = view.approval_id}).state, "pending")
            local raw, err = funcs.call("bee.threads.sessions.binding:withdraw_stale", {workspace_id = WORKSPACE, unattributed = true})
            assert(not err, tostring(err))
            test.eq(assert(bounds.object(raw)).ok, true)
            test.eq(authority("read", {approval_id = view.approval_id}).state, "withdrawn")
        end)
        test.it("asks for the minimum level the requested operation needs", function()
            test.is_nil(authorized(asking("send", "peer-min", {session = "bs:receiver:" .. WORKSPACE .. ":s", input = "hi", operation_key = "min"}), "{peer-min@workers|1}", "receiver"))
            local payload = assert(bounds.object(assert(bounds.object(needs("peer-min").proposal)).payload))
            test.eq(payload.scope, "message")
        end)
        test.it("refuses a malformed answer at submission and keeps the question open", function()
            test.is_nil(authorized(asking("list", "peer-bad"), "{peer-bad@workers|1}", "receiver"))
            local view = needs("peer-bad")
            for _, response in ipairs({{text = "scope message"}, {scope = "root"}, {scope = "list", duration_ms = 0},
                {scope = "list", duration_ms = 2592000001}, {scope = "list", extra = true}, {duration_ms = 1000}}) do
                local reply = answer(view, view.revision, response)
                test.eq(reply.ok, false)
                test.contains(json.encode(reply), "answer does not match its response schema")
            end
            local open = needs("peer-bad")
            test.eq(open.state, "pending")
            test.eq(open.revision, view.revision)
            test.eq(directory().ok, true)
            test.eq(consent("list").ok, true)
            revoke()
            local raw = funcs.call("bee.threads.sessions.binding:allowance", {operation = "revoke", peer = "peer-bad", workspace_id = WORKSPACE})
            test.eq(assert(bounds.object(raw)).ok, true)
        end)
        test.it("records a stored malformed answer as a refused effect with its reason", function()
            local forged = authority("request", {workspace_id = WORKSPACE, request_kind = "question", policy = "hive-session-agents",
                idempotency_key = "bee.threads.sessions.allowances:" .. assert(hash.sha256("peer-stored\n" .. WORKSPACE)),
                proposal = {kind = "operation", ref = "bee.threads.sessions:allowance", revision = "1",
                    payload = {peer = "peer-stored", workspace_id = WORKSPACE}},
                prompt = {text = "Allow agents from bee peer-stored"},
                response_schema = {type = "object", required = {"text"}, properties = {text = {type = "string"}}}})
            test.eq(answer(forged, forged.revision, {text = "scope message"}).ok, true)
            local listed = directory()
            test.eq(listed.ok, true)
            local read = authority("read", {approval_id = forged.approval_id})
            local effect = assert(bounds.object(read.effect))
            test.eq(effect.state, "failed")
            test.contains(assert(json.encode(read)), "invalid allowance answer")
            test.eq(directory().ok, true)
            test.eq(consent("list").ok, true)
            revoke()
        end)
        test.it("limits list-only allowance and rejects forged peer fields", function()
            test.eq(consent("list").ok, true)
            test.not_nil(authorized(request("list"), "{peer-a@workers|1}", "receiver"))
            test.is_nil(authorized(request("send", {session = "bs:receiver:" .. WORKSPACE .. ":s", input = "hi", operation_key = "k"}), "{peer-a@workers|1}", "receiver"))
            local own_origin = request("list")
            own_origin.origin = {session = "bs:peer-a:" .. WORKSPACE .. ":agent", thread_id = "source-thread", workspace_id = WORKSPACE}
            test.not_nil(authorized(own_origin, "{peer-a@workers|1}", "receiver"))
            local wrong_origin = request("list")
            wrong_origin.origin = {session = "bs:another-bee:" .. WORKSPACE .. ":s", thread_id = "source-thread", workspace_id = WORKSPACE}
            test.is_nil(authorized(wrong_origin, "{peer-a@workers|1}", "receiver"))
            wrong_origin.origin = {session = "bs:peer-a:", thread_id = "source-thread"}
            test.is_nil(authorized(wrong_origin, "{peer-a@workers|1}", "receiver"))
            local forged = request("list")
            forged.peer = "peer-a"
            test.is_nil(authorized(forged, "{peer-b@workers|1}", "receiver"))
            test.is_nil(authorized(request("list", {peer = "peer-a"}), "{peer-b@workers|1}", "receiver"))
            revoke()
        end)
        test.it("permits message and await without launch or control", function()
            test.eq(consent("message").ok, true)
            test.not_nil(authorized(request("send", {session = "bs:receiver:" .. WORKSPACE .. ":s", input = "hi", operation_key = "k"}), "{peer-a@workers|1}", "receiver"))
            test.not_nil(authorized(request("await", {subject = "bw:receiver:" .. WORKSPACE .. ":w", timeout_ms = 0}), "{peer-a@workers|1}", "receiver"))
            test.is_nil(authorized(request("open", {spec = {definition = "d"}, operation_key = "k"}), "{peer-a@workers|1}", "receiver"))
            test.is_nil(authorized(request("close", {session = "bs:receiver:" .. WORKSPACE .. ":s", operation_key = "k"}), "{peer-a@workers|1}", "receiver"))
            test.is_nil(authorized(request("remove", {session = "bs:receiver:" .. WORKSPACE .. ":s", operation_key = "k"}), "{peer-a@workers|1}", "receiver"))
            revoke()
        end)
        test.it("requires receiving workspace permission in addition to a live allowance", function()
            test.eq(consent("list").ok, true)
            local entry = assert(registry.get("bee.threads.sessions.security:peer_workspace_policy"))
            local changed = assert(bounds.object(entry.data))
            local policy = assert(bounds.object(changed.policy))
            local saved_actions = policy.actions
            policy.actions = {"hive.expose.policy"}
            local changes = assert(registry.snapshot()):changes()
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = changed})
            assert(changes:apply())
            local invocation, err = authorized(request("list"), "{peer-a@workers|1}", "receiver")
            test.is_nil(invocation)
            test.contains(tostring(err), "workspace session permission")
            policy.actions = saved_actions
            changes = assert(registry.snapshot()):changes()
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = changed})
            assert(changes:apply())
            revoke()
        end)
        test.it("requires the receiver mutation key to match the durable owner key", function()
            test.eq(consent("message").ok, true)
            local asked = request("send", {session = "bs:receiver:" .. WORKSPACE .. ":s", input = "hi", operation_key = "owner-key"})
            asked.idempotency_key = nil
            test.is_nil(authorized(asked, "{peer-a@workers|1}", "receiver"))
            asked.idempotency_key = "other-key"
            test.is_nil(authorized(asked, "{peer-a@workers|1}", "receiver"))
            asked.idempotency_key = "owner-key"
            test.not_nil(authorized(asked, "{peer-a@workers|1}", "receiver"))
            revoke()
        end)
        test.it("rechecks revocation, workspace bounds and expiry", function()
            test.eq(consent("open").ok, true)
            local args = {spec = {definition = "d"}, operation_key = "k"}
            test.not_nil(authorized(request("open", args), "{peer-a@workers|1}", "receiver"))
            test.not_nil(authorized(request("remove", {session = "bs:receiver:" .. WORKSPACE .. ":s", operation_key = "k"}), "{peer-a@workers|1}", "receiver"))
            test.is_nil(authorized(request("get", {session = "bs:receiver:" .. string.rep("b", 32) .. ":s"}), "{peer-a@workers|1}", "receiver"))
            revoke()
            test.is_nil(authorized(request("list"), "{peer-a@workers|1}", "receiver"))
            test.eq(consent("list", 1).ok, true)
            test.is_nil(authorized(request("list"), "{peer-a@workers|1}", "receiver"))
            revoke()
        end)
    end)
end
return test.run_cases(define_tests)

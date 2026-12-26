-- MIT
local registry = require("registry")
local security = require("security")
local hash = require("hash")
local funcs = require("funcs")
local ctx = require("ctx")
local system = require("system")
local uuid = require("uuid")
local workspaces = require("workspaces")
local bounds = require("bounds")
local sql = require("sql")
local clock = require("clock")
local database = require("database")
local transaction = require("transaction")
local grants = require("grants")
local ended = require("ended")
local replies = require("replies")
local machines = require("machines")
local journal = require("journal")
local titles = require("titles")
local M = {}
M.APP = "bee.harness.app:app"
M.INBOUND = "bee.threads.sessions:allowance"
M.OUTBOUND = "bee.threads.sessions:peer_access"
M.DOMAIN = "session_access"
M.OWNER = "bee.sessions.allowance.owner"
M.SCOPES = {list = {"list", "get", "history", "catalog"}, message = {"list", "get", "history", "catalog", "send", "await", "join"},
    open = {"list", "get", "history", "catalog", "send", "await", "join", "open", "run", "cancel", "close", "remove"}}
type Object = {[string]: unknown}
local function id(peer: string, workspace: string, round: integer?): string
    local seed = peer .. "\n" .. workspace
    if round and round > 0 then seed = seed .. "\n" .. tostring(round) end
    return "bee.threads.sessions.allowances:" .. assert(hash.sha256(seed))
end
local function permitted(scope: string, operation: string): boolean
    for _, name in ipairs(M.SCOPES[scope] or {}) do if name == operation then return true end end
    return false
end
local function failure(message: string): Object return {ok = false, error = message} end
local function approval(method: string, request: Object, workspace: string): (Object?, string?, Object?)
    local actor = assert(security.new_actor(M.OWNER, {workspace_id = workspace, actor_kind = "bee_owner"}))
    local raw, err = funcs.new():with_actor(actor):call("bee.approvals.binding:" .. method, request)
    local reply = bounds.object(raw)
    if err or not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, tostring(err or (fault and fault.message) or "approval owner refused"), reply
    end
    return bounds.object(reply.value), nil
end
local function minimum(operation: string): string?
    for _, scope in ipairs({"list", "message", "open"}) do
        if permitted(scope, operation) then return scope end
    end
    return nil
end
local function ask(peer: string, workspace: string, operation: string, round: integer, source: string?): (Object?, string?)
    return approval("request", {workspace_id = workspace, idempotency_key = id(peer, workspace, round),
        request_kind = "question", policy = "hive-session-agents",
        proposal = {kind = "operation", ref = "bee.threads.sessions:allowance", revision = "1", payload = {peer = peer, workspace_id = workspace, scope = minimum(operation), session = source}},
        prompt = {text = "Allow agents from bee " .. peer .. " to use sessions here. Choose List sessions, Message and await, or Open sessions, and how long. You can revoke in Agents."},
        response_schema = {type = "object", additionalProperties = false, required = {"scope"}, properties = {
            scope = {type = "string", enum = {"list", "message", "open"}, description = "list: see agents; message: also message and await; open: also open and control sessions"},
            duration_ms = {type = "integer", minimum = 1, maximum = 2592000000, description = "Milliseconds the allowance lasts; leave empty for permanent"}}}}, workspace)
end
local function payload(view: Object): (Object?, string?)
    local proposal = bounds.object(view.proposal)
    if view.policy ~= "hive-session-agents" or not proposal then return nil, nil end
    local ref = proposal.ref
    if ref ~= M.INBOUND and ref ~= M.OUTBOUND then return nil, nil end
    local data = bounds.object(proposal.payload)
    if not data or not bounds.id(data.peer) or data.workspace_id ~= view.workspace_id then return nil, nil end
    if ref == M.OUTBOUND and (not bounds.id(data.destination) or not bounds.id(data.subject)) then return nil, nil end
    return data, tostring(ref)
end
-- access is the exact authority one bee's agents hold: over sessions here, or
-- for one agent here over sessions of another bee.
local function access(ref: string, data: Object, scope: string, duration: integer?, now: integer): grants.Terms
    return {domain = M.DOMAIN, terms = {kind = duration and "window" or "until_revoked", time_basis = "absolute"},
        scope = {type = "exact", parameters = {kind = "operation", ref = ref, revision = "1", payload = {peer = data.peer, workspace_id = data.workspace_id,
            destination = data.destination, subject = data.subject, requester_name = data.agent, scope = scope}}},
        metadata = {ref = ref, granted_ms = now}, until_ms = duration and now + duration or nil, permanent = true}
end
-- decided grants what the person answered to an allowance question.
function M.decided(issue: grants.Issue, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local data, answer = request.payload, bounds.object(request.response)
    local scope = answer and bounds.member(answer.scope, {"list", "message", "open"}) or nil
    local duration = answer and answer.duration_ms ~= nil and bounds.integer(answer.duration_ms) or nil
    if not answer or not scope or bounds.fields(answer, {"scope", "duration_ms"})
        or (answer.duration_ms ~= nil and (not duration or duration < 1 or duration > 2592000000)) then
        return "INVALID_ARGUMENT: invalid allowance answer: expected a scope of list, message or open and an optional duration"
    end
    if not bounds.id(data.peer) or data.workspace_id ~= request.workspace_id
        or (request.operation == M.OUTBOUND and (not bounds.id(data.destination) or not bounds.id(data.subject))) then
        return "INVALID_STATE: the allowance request is malformed"
    end
    return issue(access(request.operation, data, scope, duration, clock.milliseconds()))
end
local function active_access(workspace: string, ref: string): ({Object}?, string?)
    local node, node_error = system.node.id()
    if not node then return nil, tostring(node_error) end
    local db, open_error = database.open()
    if not db then return nil, open_error end
    local found, read_error = grants.find(db, {domain = M.DOMAIN, owner_node = node, workspace_id = workspace, metadata_key = "ref", metadata_value = ref, active = true})
    db:release()
    if not found then return nil, read_error end
    local rows: {Object} = {}
    for _, grant in ipairs(found) do
        local proposal = bounds.object(grant.scope.parameters)
        local data = proposal and bounds.object(proposal.payload)
        local scope = data and bounds.member(data.scope, {"list", "message", "open"})
        if not data or not scope then return nil, "session access grant is corrupt" end
        if grants.state(grant, clock.milliseconds()) == "active" then
            rows[#rows + 1] = {peer = data.peer, destination = data.destination, subject = data.subject, workspace_id = workspace, scope = scope,
                allowed = true, approval_id = grant.approval_id, grant_id = grant.grant_id, revision = grant.metadata.granted_ms,
                grant_revision = grant.revision, expires_ms = grant.until_ms}
        end
    end
    table.sort(rows, function(a: Object, b: Object): boolean return tostring(a.peer) < tostring(b.peer) end)
    return rows, nil
end
-- replace_inbound ends every live allowance of a peer and, with a scope, grants
-- the person's new one, together.
local function replace_inbound(peer: string, workspace: string, person: string, scope: string?, duration: integer?): (string?, string?)
    local node, node_error = system.node.id()
    if not node then return nil, tostring(node_error) end
    local db, open_error = database.open()
    if not db then return nil, open_error end
    local now = clock.milliseconds()
    local granted: string? = nil
    local result = transaction.release(db, "session access", transaction.write(db, "session access", function(tx: sql.Transaction): transaction.Result
        local found, read_error = grants.find(tx, {domain = M.DOMAIN, owner_node = node, workspace_id = workspace, metadata_key = "ref", metadata_value = M.INBOUND, active = true})
        if not found then return transaction.failure("STORAGE", read_error or "read session access") end
        for _, grant in ipairs(found) do
            local proposal = bounds.object(grant.scope.parameters)
            local data = proposal and bounds.object(proposal.payload)
            if data and data.peer == peer then
                local revoke_error = grants.revoke(tx, grant, grant.revision, person, now)
                if revoke_error then return transaction.failure("STORAGE", revoke_error) end
            end
        end
        if scope then
            local terms = access(M.INBOUND, {peer = peer, workspace_id = workspace}, scope, duration, now)
            local _, definition = grants.principal(person)
            granted = grants.identity(M.DOMAIN, node, workspace, assert(uuid.v7()))
            local create_error = grants.create(tx, {grant_id = granted, domain = M.DOMAIN, owner_node = node, workspace_id = workspace,
                requester_id = M.OWNER, granted_by = person, granted_definition = definition, subject = {principal_id = peer}, scope = assert(terms.scope),
                terms = terms.terms, provenance = {kind = "consent", source = "sessions", consenting_actor = person}, metadata = terms.metadata,
                state = "active", revision = 1, used = 0, until_ms = terms.until_ms, created_at = clock.stamp(now)}, true)
            if create_error then return transaction.failure("STORAGE", create_error) end
        end
        return transaction.success(true, false)
    end))
    return granted, not result.ok and (result.message or "replace session access") or nil
end
local LEVELS: {[string]: string} = {list = "list sessions", message = "message and await sessions", open = "open and control sessions"}
local function outbound_key(subject: string, peer: string, destination: string, scope: string, action: string?): string
    return "bee.threads.sessions.peer_access:" .. assert(hash.sha256(subject .. "\n" .. peer .. "\n" .. destination .. "\n" .. scope .. (action and ("\n" .. action) or "")))
end
local function ask_outbound(data: Object, workspace: string, scope: string): (Object?, string?)
    local terms: Object = {}
    for name, value in pairs(data) do terms[name] = value end
    terms.scope = scope
    terms.requester_name = data.agent
    return approval("request", {workspace_id = workspace, idempotency_key = outbound_key(tostring(data.subject), tostring(data.peer), tostring(data.destination), scope, bounds.id(data.action)),
        request_kind = "question", policy = "hive-session-agents",
        proposal = {kind = "operation", ref = M.OUTBOUND, revision = "1", payload = terms},
        prompt = {text = tostring(data.agent) .. " asks to " .. LEVELS[scope] .. " on bee " .. tostring(data.peer) .. ". Choose List sessions, Message and await, or Open sessions, and how long. You can revoke in Agents."},
        response_schema = {type = "object", additionalProperties = false, required = {"scope"}, properties = {
            scope = {type = "string", enum = {"list", "message", "open"}},
            duration_ms = {type = "integer", minimum = 1, maximum = 2592000000}}}}, workspace)
end
-- agent_label names an agent as the person knows it: its driver, saved
-- profile and session title, then the machine it runs on. A title that
-- begins with the profile name stands for both.
function M.agent_label(session: Object?, machine: string?): string
    local title = session and bounds.line(session.title, 80)
    local provider = session and bounds.line(session.provider, 40)
    local profile = session and bounds.object(session.effective_profile)
    local profile_name = profile and bounds.line(profile.name, 80)
    local named = titles.join({profile_name})
    if title and named ~= "" and (title == named or title:find(named .. " · ", 1, true) == 1) then named = "" end
    local name = titles.join({provider, named, title})
    if name == "" then name = "An agent" end
    return machine and (name .. " on " .. machine) or name
end
local function agent_of(subject: string, workspace: string): string
    local session: Object? = nil
    if subject:match("^bs:") then
        local actor = assert(security.new_actor(M.OWNER, {workspace_id = workspace}))
        session = replies.describe(subject, funcs.new():with_actor(actor))
    end
    return M.agent_label(session, machines.read()[system.node.id()])
end
-- agent_name: the label of the agent session that asks the person something,
-- worded where its session and machine are known.
function M.agent_name(raw: unknown): Object
    local asked = bounds.object(raw)
    if not asked or bounds.fields(asked, {"session", "workspace_id"}) then return failure("invalid agent name request") end
    local session, workspace = bounds.id(asked.session), bounds.id(asked.workspace_id)
    if not session or not workspace or not session:match("^bs:") then return failure("invalid agent name request") end
    return {ok = true, value = {name = agent_of(session, workspace)}}
end
-- outcome words the state of the question an agent's request holds: pending in
-- Needs you, denied by the person, or ended without an answer.
local function outcome(view: Object): string
    if view.state == "pending" then return "pending" end
    if view.state == "decided" and view.decision == "denied" then return "denied" end
    return "ended"
end
-- peer_access: the gateway asks whether one agent may use sessions on another
-- bee. An answer grants the access; a missing one opens the
-- question in Needs you once per agent action, bee and level. The question
-- keeps its outcome for the rest of that action, so a denial answers every
-- retry; the agent's next action asks again, and the question of an earlier
-- action still pending is withdrawn.
function M.peer_access(raw: unknown): Object
    local asked = bounds.object(raw)
    if not asked or bounds.fields(asked, {"workspace_id", "subject", "peer", "destination", "operation", "action"}) then return failure("invalid peer access request") end
    local action = asked.action ~= nil and bounds.id(asked.action) or nil
    if asked.action ~= nil and not action then return failure("invalid peer access request") end
    local workspace, subject, peer, destination = bounds.id(asked.workspace_id), bounds.id(asked.subject), bounds.id(asked.peer), bounds.id(asked.destination)
    local operation = type(asked.operation) == "string" and (asked.operation):match("([^.]+)$") or nil
    local scope = operation and minimum(operation)
    if not workspace or not subject or not peer or not destination or not scope or peer:find("[^A-Za-z0-9_.-]") then return failure("invalid peer access request") end
    local listed, list_error = approval("list", {workspace_id = workspace, limit = 64}, workspace)
    if not listed then return failure(tostring(list_error)) end
    local active, active_error = active_access(workspace, M.OUTBOUND)
    if not active then return failure(tostring(active_error)) end
    for _, item in ipairs(active) do
        if item.subject == subject and item.peer == peer and item.destination == destination and permitted(tostring(item.scope), assert(operation)) then
            return {ok = true, value = {granted = true, scope = item.scope}}
        end
    end
    for _, item in ipairs(bounds.dense_list(listed.requests, 64, "approval requests") or {}) do
        local view = bounds.object(item)
        local data, ref = nil, nil
        if view then data, ref = payload(view) end
        if view and data and ref == M.OUTBOUND and view.state == "pending" and data.subject == subject and data.peer == peer
            and data.destination == destination and data.action ~= action then
            local withdrawn, withdraw_error = approval("withdraw", {approval_id = view.approval_id, expected_revision = view.revision,
                proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest}, workspace)
            if not withdrawn then return failure(tostring(withdraw_error)) end
        end
    end
    local view, ask_error = ask_outbound({peer = peer, workspace_id = workspace, destination = destination, subject = subject, action = action, agent = agent_of(subject, workspace)}, workspace, scope)
    if not view then return failure(tostring(ask_error)) end
    return {ok = true, value = {granted = false, state = view.state, outcome = outcome(view), approval_id = view.approval_id}}
end
-- ended_reason says why the session behind a pending cross-bee question has
-- nothing to gain from its answer: a question of this bee's agent whose
-- session was removed, closed or stopped or, when unattributed is set, an inbound
-- question of a previous run that names its asking session nowhere. A
-- question whose session is unreadable stays.
local function ended_reason(data: Object, ref: string, workspace: string, unattributed: boolean): (string?, string?)
    if ref == M.INBOUND then
        if unattributed and data.session == nil then return "the question names no asking session", nil end
        return nil, nil
    end
    local subject = bounds.id(data.subject)
    if not subject or not subject:match("^bs:") then return nil, nil end
    local actor = assert(security.new_actor(M.OWNER, {workspace_id = workspace}))
    local value, fault = journal.call("session_describe", {session = subject}, funcs.new():with_actor(actor))
    if fault then
        if fault.code == "NOT_FOUND" then return "the asking session was removed", nil end
        return nil, fault.message
    end
    local session = bounds.object(value)
    if session and (session.state == "closing" or session.state == "closed") then return "the asking session ended", nil end
    if session and session.state == "suspended" then return "the asking session stopped", nil end
    return nil, nil
end
-- withdraw_stale ends the pending cross-bee questions of every workspace
-- whose asking session has ended, each with its reason; a workspace_id limits
-- it to one workspace, and unattributed also ends the inbound questions that
-- name no asking session.
function M.withdraw_stale(raw: unknown): Object
    local asked = bounds.object(raw)
    if not asked or bounds.fields(asked, {"workspace_id", "unattributed"}) or (asked.unattributed ~= nil and type(asked.unattributed) ~= "boolean") then
        return failure("withdraw_stale takes a workspace_id and unattributed")
    end
    local only = asked.workspace_id ~= nil and bounds.id(asked.workspace_id) or nil
    if asked.workspace_id ~= nil and not only then return failure("workspace_id is malformed") end
    local rows: {{id: string}} = {}
    if only then rows[1] = {id = only}
    else
        local listed, rows_error = workspaces.list()
        if not listed then return failure(tostring(rows_error)) end
        rows = listed
    end
    local withdrawn = 0
    local problem: string? = nil
    for _, row in ipairs(rows) do
        local listed, list_error = approval("list", {workspace_id = row.id, limit = 64}, row.id)
        if not listed then problem = problem or list_error
        else
            for _, item in ipairs(bounds.dense_list(listed.requests, 64, "approval requests") or {}) do
                local view = bounds.object(item)
                local data, ref = nil, nil
                if view then data, ref = payload(view) end
                if view and data and ref and view.request_kind == "question" and view.state == "pending" then
                    local reason, read_error = ended_reason(data, ref, row.id, asked.unattributed == true)
                    if read_error then problem = problem or read_error end
                    if reason then
                        local settled, withdraw_error = approval("withdraw", {approval_id = view.approval_id, expected_revision = view.revision,
                            proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest, reason = reason}, row.id)
                        if settled then withdrawn = withdrawn + 1 else problem = problem or withdraw_error end
                    end
                end
            end
        end
    end
    if problem then return failure(problem) end
    return {ok = true, value = {withdrawn = withdrawn}}
end
local function entries(workspace: string): ({Object}?, string?)
    local listed, list_error = approval("list", {workspace_id = workspace, limit = 64}, workspace)
    if not listed then return nil, list_error end
    local requests = bounds.dense_list(listed.requests, 64, "approval requests")
    local by_peer: {[string]: Object} = {}
    for _, raw in ipairs(requests or {}) do
        local view = bounds.object(raw)
        local data, ref = nil, nil
        if view then data, ref = payload(view) end
        if view and data and ref == M.INBOUND and view.request_kind == "question" then
            local peer = tostring(data.peer)
            local earlier = by_peer[peer]
            local asked = (earlier and bounds.integer(earlier.asked) or 0) + 1
            if not earlier or earlier.state ~= "pending" or view.state == "pending" then
                by_peer[peer] = {peer = peer, workspace_id = workspace, approval_id = view.approval_id, allowed = false, state = view.state, asked = asked,
                    declined = view.state == "decided" and view.decision == "denied", source = bounds.id(data.session)}
            else
                earlier.asked = asked
            end
        end
    end
    local active, active_error = active_access(workspace, M.INBOUND)
    if not active then return nil, active_error end
    for _, item in ipairs(active) do
        local peer = tostring(item.peer)
        local previous = by_peer[peer]
        if not previous or previous.allowed ~= true or (bounds.integer(previous.revision) or 0) < (bounds.integer(item.revision) or 0) then by_peer[peer] = item end
    end
    local rows: {Object} = {}
    for _, item in pairs(by_peer) do rows[#rows + 1] = item end
    table.sort(rows, function(a: Object, b: Object): boolean return tostring(a.peer) < tostring(b.peer) end)
    return rows, nil
end
function M.manage(raw: unknown): Object
    local asked = bounds.object(raw)
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta())
    local workspace = asked and bounds.id(asked.workspace_id) or meta and bounds.id(meta.workspace_id)
    if not asked or not workspace or not security.can("bee.sessions.allowance.manage", workspace) then return failure("allowance management is denied") end
    if bounds.fields(asked, {"operation", "workspace_id", "peer", "scope", "duration_ms", "subject"}) then return failure("unknown allowance field") end
    if asked.subject ~= nil then
        local subject = bounds.id(asked.subject)
        if asked.operation ~= "list" or not subject then return failure("subject is accepted only by list") end
        local granted, granted_error = active_access(workspace, M.OUTBOUND)
        if not granted then return failure(tostring(granted_error)) end
        local mine: {Object} = {}
        for _, item in ipairs(granted) do if item.subject == subject then mine[#mine + 1] = item end end
        return {ok = true, value = {items = mine}}
    end
    local rows, directory_error = entries(workspace)
    if not rows then return failure(tostring(directory_error)) end
    if asked.operation == "list" then return {ok = true, value = {items = rows}} end
    local peer = bounds.id(asked.peer)
    if not peer or peer:find("[^A-Za-z0-9_.-]") then return failure("peer is malformed") end
    if asked.operation ~= "grant" and asked.operation ~= "revoke" then return failure("unknown allowance operation") end
    local scope = bounds.member(asked.scope, {"list", "message", "open"})
    local duration = asked.duration_ms == nil and nil or bounds.integer(asked.duration_ms)
    if asked.operation == "grant" and (not scope or (asked.duration_ms ~= nil and (not duration or duration < 1 or duration > 2592000000))) then
        return failure("allowance scope or duration is invalid")
    end
    local listed, list_error = approval("list", {workspace_id = workspace, limit = 64}, workspace)
    if not listed then return failure(tostring(list_error)) end
    for _, raw in ipairs(bounds.dense_list(listed.requests, 64, "approval requests") or {}) do
        local view = bounds.object(raw)
        local data, ref = nil, nil
        if view then data, ref = payload(view) end
        if view and data and ref == M.INBOUND and data.peer == peer and view.request_kind == "question" and view.state == "pending" then
            local withdrawn, withdraw_error = approval("withdraw", {approval_id = view.approval_id,
                expected_revision = view.revision, proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest}, workspace)
            if not withdrawn then return failure(tostring(withdraw_error)) end
        end
    end
    local granted, replace_error = replace_inbound(peer, workspace, actor and actor:id() or M.OWNER, asked.operation == "grant" and scope or nil, duration)
    if replace_error then return failure(replace_error) end
    if asked.operation == "revoke" then return {ok = true, value = {peer = peer, workspace_id = workspace, revoked = true}} end
    return {ok = true, value = {peer = peer, workspace_id = workspace, scope = scope, grant_id = granted}}
end
local function destination(request: Object): (string?, string?)
    local workspace = bounds.id(request.workspace_id)
    if workspace and workspace ~= "" then return workspace, nil end
    local rows, err = workspaces.list()
    if not rows then return nil, err end
    local cwd = system.process.cwd()
    for _, row in ipairs(rows) do if row.path == cwd then return row.id, nil end end
    return nil, "receiving workspace is unavailable"
end
function M.authorize(raw: unknown): Object
    local asked = bounds.object(raw)
    local caller = bounds.object(ctx.get("bee.hive.caller"))
    local actor = security.actor()
    if not asked or not caller or not actor or actor:id() ~= "bee.hive.supervisor" then return failure("trusted Hive peer identity is required") end
    local peer = bounds.id(caller.node)
    local workspace, err = destination(asked)
    local arguments = bounds.object(asked.arguments)
    if not peer or not workspace or not arguments then return failure(err or "invalid peer request") end
    local origin = bounds.object(asked.origin)
    if asked.origin ~= nil then
        local session = origin and bounds.id(origin.session)
        local source_node: string? = nil
        local source_workspace: string? = nil
        if session then source_node, source_workspace = session:match("^bs:([^:]+):([^:]+):[^:]+$") end
        if not origin or bounds.fields(origin, {"session", "thread_id", "workspace_id"}) or not bounds.id(origin.thread_id)
            or not source_node or source_node ~= peer or source_workspace ~= origin.workspace_id then
            return failure("source session does not belong to the authenticated peer")
        end
    end
    local operation = bounds.id(asked.operation)
    local inspected = asked.inspection == true and asked.operation == nil
    if not operation and not inspected then return failure("unknown session operation") end
    for _, field in ipairs({"session", "work", "subject", "operation"}) do
        local ref = arguments[field]
        if type(ref) == "string" then
            local target = ref:match("^[a-z]+:[^:]+:([^:]+):[^:]+$")
            if target and target ~= workspace then return failure("receiving workspace session permission is denied") end
        end
    end
    local works = bounds.dense_list(arguments.works, 64, "works")
    for _, ref in ipairs(works or {}) do
        if type(ref) ~= "string" or ref:match("^[a-z]+:[^:]+:([^:]+):[^:]+$") ~= workspace then return failure("join is outside the receiving workspace") end
    end
    local filter, spec = bounds.object(arguments.filter), bounds.object(arguments.spec)
    if (filter and filter.workspace ~= nil and filter.workspace ~= workspace) or (spec and spec.workspace ~= nil and spec.workspace ~= workspace) then
        return failure("receiving workspace session permission is denied")
    end
    local directory, directory_error = entries(workspace)
    if not directory then return failure(tostring(directory_error)) end
    local allowance: Object? = nil
    local previous: Object? = nil
    for _, item in ipairs(directory) do
        if item.peer == peer then
            previous = item
            if item.allowed == true then allowance = item end
        end
    end
    if not allowance then
        local source = origin and bounds.id(origin.session) or nil
        if not source then return failure("peer has no live allowance on this bee; the person allows it in Agents") end
        if previous and previous.declined == true and previous.source == source then
            return failure("the person declined agents from " .. (machines.read()[peer] or peer) .. " on this bee; another agent's request asks again")
        end
        local request_error: string? = nil
        if not previous or previous.state ~= "pending" then
            _, request_error = ask(peer, workspace, tostring(operation), previous and bounds.integer(previous.asked) or 0, source)
        end
        return failure("peer has no live allowance on this bee" .. (request_error and (": " .. request_error) or "; Needs you holds the request"))
    end
    if operation and not permitted(tostring(allowance.scope), operation) then return failure("allowance does not include this operation") end
    local refs: {string} = {}
    local actions: {string} = {}
    for _, name in ipairs(M.SCOPES[tostring(allowance.scope)]) do actions[#actions + 1] = "bee.sessions.workspace." .. name end
    for _, entry in ipairs(assert(registry.find({["meta.application_ref"] = M.APP, ["meta.hive_service"] = "sessions"}))) do
        local meta = bounds.object(entry.meta)
        local op = meta and bounds.object(meta.hive_operation)
        if op and type(op.name) == "string" and permitted(tostring(allowance.scope), op.name) then refs[#refs + 1] = entry.id end
    end
    local subject = "bee.hive.member." .. peer
    if origin and type(origin.session) == "string" then subject = subject .. ":" .. assert(hash.sha256(origin.session)) end
    return {ok = true, value = {subject = subject, workspace_id = workspace, allowance_revision = allowance.revision, origin = origin, session_operations = refs, workspace_permissions = actions,
        policies = {"bee.threads.sessions.security:peer_session_policy", "bee.threads.sessions.security:peer_workspace_policy"}}}
end
return M

-- MIT. Remote workspace authorization and target-side execution. The target
-- node is the sole authority: every remote call carries an origin attested on
-- its source node, is checked by the target's Hive supervisor and central
-- approval windows under hive-workspace-agents, and executes locally on the
-- target node owner as a canonical remote actor derived from the authenticated
-- requester, originating node and originating workspace.
local security = require("security")
local hash = require("hash")
local funcs = require("funcs")
local ctx = require("ctx")
local system = require("system")
local bounds = require("bounds")
local workspaces = require("workspaces")
local windows = require("windows")
local machines = require("machines")
local workspace_core = require("workspace_core")

local M = {}
M.APP = "bee.gateway.app:app"
M.SERVICE = "workspace"
M.POLICY = "hive-workspace-agents"
M.REF = "bee.node:workspace_allowance"
M.OWNER_ACTOR = "bee.node.workspace.owner"
M.SUBJECT_PREFIX = "bee.hive.workspace."
M.MAX_DURATION_MS = 2592000000

M.SCOPES = {
    list = {"list"},
    desktops = {"list", "desktop_create", "desktop_rename", "desktop_workspace", "window_open", "window_move", "window_close"},
    arrange = {"list", "folder_add", "desktop_create", "desktop_rename", "desktop_workspace", "window_open", "window_move", "window_close"},
}

local SCOPE_ORDER = {"list", "desktops", "arrange"}
local SCOPE_TEXT: {[string]: string} = {
    list = "list only this workspace's folder, desktops and windows",
    desktops = "create and rename desktops in this workspace, and open, move and close only its own windows in this workspace",
    arrange = "register new folders on this machine as workspaces (folder_add, without granting filesystem access or access to their desktops or windows), create and rename desktops in this workspace, and open, move and close only its own windows in this workspace",
}

type Object = {[string]: unknown}
type Origin = {source_node: string, source_workspace: string, subject: string, binding_id: string, requester_name: string}
type BindingFields = {source_node: string, source_workspace: string, subject: string, binding_id: string,
    target_node: string, target_workspace: string}
type Proposal = {source_node: string, source_workspace: string, subject: string, binding_id: string,
    target_node: string, target_workspace: string, scope: string, requester_name: string}
type ActiveGrant = {source_node: string, source_workspace: string, subject: string, binding_id: string,
    target_node: string, target_workspace: string, scope: string, grant_id: string, revision: integer?, grant_revision: integer?}

local function failure(message: string): Object
    return {ok = false, error = message}
end

local function permitted(scope: string, operation: string): boolean
    for _, name in ipairs(M.SCOPES[scope] or {}) do
        if name == operation then return true end
    end
    return false
end

local function minimum_scope(operation: string): string?
    for _, scope in ipairs(SCOPE_ORDER) do
        if permitted(scope, operation) then return scope end
    end
    return nil
end

local function remote_ref(operation: string): string
    return "bee.node.binding:workspace_remote_" .. operation
end

-- remote_actor derives the canonical opener identity on the target node from
-- the Hive-authenticated peer node, originating workspace, subject, exact
-- approved binding and target workspace.
function M.remote_actor(peer: string, source_workspace: string, subject: string, binding_id: string, target_workspace: string): string
    return M.SUBJECT_PREFIX .. peer .. ":" .. assert(hash.sha256(source_workspace .. "\n" .. subject .. "\n" .. binding_id .. "\n" .. target_workspace))
end

local function question_key(peer: string, source_workspace: string, subject: string, binding_id: string, target_node: string, target_workspace: string, round: integer): string
    local seed = peer .. "\n" .. source_workspace .. "\n" .. subject .. "\n" .. binding_id .. "\n" .. target_node .. "\n" .. target_workspace
    if round > 0 then seed = seed .. "\n" .. tostring(round) end
    return "bee.node.workspace.allowance:" .. assert(hash.sha256(seed))
end

local function approval(method: string, request: Object, workspace: string): (Object?, string?, Object?)
    local actor = assert(security.new_actor(M.OWNER_ACTOR, {workspace_id = workspace, actor_kind = "bee_owner"}))
    local raw, err = funcs.new():with_actor(actor):call("bee.approvals.binding:" .. method, request)
    local reply = bounds.object(raw)
    if err or not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, tostring(err or (fault and fault.message) or "approval owner refused"), reply
    end
    return bounds.object(reply.value), nil, nil
end

local function decode_origin(raw: unknown, peer: string): (Origin?, string?)
    local object = bounds.object(raw)
    if not object or bounds.fields(object, {"source_node", "source_workspace", "subject", "binding_id", "requester_name"}) then
        return nil, "requester origin is malformed"
    end
    local source_node = bounds.id(object.source_node)
    local source_workspace = bounds.id(object.source_workspace)
    local subject = bounds.id(object.subject)
    local binding_id = bounds.id(object.binding_id)
    local requester_name = bounds.line(object.requester_name, 160)
    if not source_node or not source_workspace or not subject or not binding_id or not requester_name then
        return nil, "requester origin is incomplete"
    end
    if source_node ~= peer then return nil, "requester origin node does not match authenticated peer" end
    if subject:sub(1, #M.SUBJECT_PREFIX) == M.SUBJECT_PREFIX then return nil, "requester subject is invalid" end
    if subject:match("^bs:") then
        local sn, sw = subject:match("^bs:([^:]+):([^:]+):[^:]+$")
        if sn ~= peer or sw ~= source_workspace then
            return nil, "source session does not belong to the authenticated peer workspace"
        end
    end
    return {source_node = source_node, source_workspace = source_workspace, subject = subject,
        binding_id = binding_id, requester_name = requester_name}, nil
end

local function decode_proposal(view: Object): Proposal?
    local proposal = bounds.object(view.proposal)
    if view.policy ~= M.POLICY or not proposal or proposal.ref ~= M.REF then return nil end
    local data = bounds.object(proposal.payload)
    if not data then return nil end
    local source_node = bounds.id(data.source_node)
    local source_workspace = bounds.id(data.source_workspace)
    local subject = bounds.id(data.subject)
    local binding_id = bounds.id(data.binding_id)
    local target_node = bounds.id(data.target_node)
    local target_workspace = bounds.id(data.target_workspace)
    local scope = bounds.member(data.scope, SCOPE_ORDER)
    local requester_name = bounds.line(data.requester_name, 160)
    if not source_node or not source_workspace or not subject or not binding_id
        or not target_node or not target_workspace or not scope or not requester_name then
        return nil
    end
    if target_workspace ~= view.workspace_id then return nil end
    return {source_node = source_node, source_workspace = source_workspace, subject = subject,
        binding_id = binding_id, target_node = target_node, target_workspace = target_workspace,
        scope = scope, requester_name = requester_name}
end

local function matches_binding(data: BindingFields, origin: Origin, target_node: string, target_workspace: string): boolean
    return data.source_node == origin.source_node
        and data.source_workspace == origin.source_workspace
        and data.subject == origin.subject
        and data.binding_id == origin.binding_id
        and data.target_node == target_node
        and data.target_workspace == target_workspace
end

local function window_request(data: Proposal, scope: string, key: string, evidence: string): (Object?, string?)
    local terms: Object = {
        source_node = data.source_node, source_workspace = data.source_workspace, subject = data.subject,
        binding_id = data.binding_id, target_node = data.target_node, target_workspace = data.target_workspace,
        scope = scope, requester_name = data.requester_name,
    }
    local text = "Allow " .. data.requester_name .. " from " .. data.source_node .. " (workspace "
        .. data.source_workspace .. ", subject " .. data.subject .. ", binding " .. data.binding_id .. ") to "
        .. SCOPE_TEXT[scope] .. " on " .. data.target_node .. " (workspace " .. data.target_workspace
        .. "); person consent: " .. evidence
    return approval("request", {workspace_id = data.target_workspace, idempotency_key = key, request_kind = "permission",
        policy = M.POLICY, proposal = {kind = "operation", ref = M.REF, revision = "1", payload = terms},
        prompt = {text = text}}, data.target_workspace)
end

local function window_decide(view: Object, workspace: string, duration: integer?): (Object?, string?)
    return approval("decide", {approval_id = view.approval_id, expected_revision = view.revision,
        proposal_digest = view.proposal_digest, decision = "approved", window_ttl_ms = duration,
        window_permanent = duration == nil}, workspace)
end

local function claim(view: Object, workspace: string, key: string): string?
    local effect: Object = {approval_id = view.approval_id, proposal_digest = view.proposal_digest,
        effect_key = key, owner_incarnation = view.owner_incarnation}
    local consumed, consume_error, refusal = approval("consume", effect, workspace)
    local fault = refusal and bounds.object(refusal.error)
    if not consumed and fault and fault.code == "REVALIDATE" then
        local evidence = refusal and bounds.object(refusal.value)
        local current = evidence and bounds.integer(evidence.current_incarnation)
        if not current then return "approval authority incarnation is unavailable" end
        local checked, check_error = approval("revalidate", {approval_id = view.approval_id,
            proposal_digest = view.proposal_digest, owner_incarnation = current}, workspace)
        if not checked then return check_error end
        effect.owner_incarnation = current
        consumed, consume_error = approval("consume", effect, workspace)
    end
    if not consumed then return consume_error end
    return nil
end

local function refuse_answer(view: Object, workspace: string, reason: string): string?
    if view.consumed_effect ~= nil then return nil end
    local key = tostring(view.approval_id) .. ".refused"
    local claim_error = claim(view, workspace, key)
    if claim_error then return claim_error end
    local _, complete_error = approval("effect", {operation = "complete", approval_id = view.approval_id,
        proposal_digest = view.proposal_digest, effect_key = key, state = "failed",
        result = {ok = false, error = reason}}, workspace)
    return complete_error
end

-- resolved materializes one approved Needs you question into a central
-- approval_window grant once; an already-consumed question never recreates a
-- revoked window.
local function resolved(view: Object, data: Proposal, workspace: string): string?
    if view.request_kind ~= "question" or view.state ~= "decided" or view.decision ~= "approved" then return nil end
    local answer = bounds.object(view.response)
    local scope = answer and bounds.member(answer.scope, SCOPE_ORDER) or nil
    local duration = answer and answer.duration_ms ~= nil and bounds.integer(answer.duration_ms) or nil
    if not answer or not scope or bounds.fields(answer, {"scope", "duration_ms"})
        or (answer.duration_ms ~= nil and (not duration or duration < 1 or duration > M.MAX_DURATION_MS)) then
        return refuse_answer(view, workspace, "invalid remote workspace answer: expected scope list, desktops or arrange and an optional duration_ms")
    end
    if view.consumed_effect ~= nil then
        local existing, read_error, refusal = approval("read", {approval_id = view.consumed_effect}, workspace)
        local fault = refusal and bounds.object(refusal.error)
        if not existing and fault and fault.code == "NOT_FOUND" then return nil end
        if not existing then return read_error end
        if existing.state ~= "pending" then return nil end
        local created, create_error = window_decide(existing, workspace, duration)
        return created and nil or create_error
    end
    local permission, permission_error = window_request(data, scope, tostring(view.approval_id) .. ".window", tostring(view.approval_id))
    if not permission then return permission_error end
    local claim_error = claim(view, workspace, tostring(permission.approval_id))
    if claim_error then return claim_error end
    local created, create_error = window_decide(permission, workspace, duration)
    if not created then return create_error end
    return nil
end

local function active_windows(workspace: string): ({ActiveGrant}?, string?)
    local rows: {ActiveGrant} = {}
    local after: string? = nil
    for _ = 1, 16 do
        local active, active_error = approval("grant", {operation = "list", workspace_id = workspace, after_id = after}, workspace)
        if not active then return nil, active_error end
        for _, raw in ipairs(bounds.dense_list(active.grants, 64, "approval windows") or {}) do
            local window = bounds.object(raw)
            local metadata = window and bounds.object(window.metadata)
            if window and metadata and window.domain == "approval_window" and window.state == "active" and metadata.policy == M.POLICY then
                local view, read_error = approval("read", {approval_id = window.grant_id}, workspace)
                if not view then return nil, read_error end
                local data = decode_proposal(view)
                if data then
                    rows[#rows + 1] = {
                        source_node = data.source_node, source_workspace = data.source_workspace, subject = data.subject,
                        binding_id = data.binding_id, target_node = data.target_node, target_workspace = data.target_workspace,
                        scope = data.scope, grant_id = tostring(window.grant_id), revision = bounds.integer(metadata.granted_ms),
                        grant_revision = bounds.integer(window.revision),
                    }
                end
            end
        end
        if active.more ~= true then return rows, nil end
        after = bounds.id(active.next_id)
        if not after then return nil, "approval windows pagination is invalid" end
    end
    return nil, "approval windows exceed the workspace directory bound"
end

local function ask(origin: Origin, target_node: string, target_workspace: string, scope: string, round: integer): (Object?, string?)
    local names = machines.read()
    local source_label = names[origin.source_node] and (names[origin.source_node] .. " (" .. origin.source_node .. ")") or origin.source_node
    local target_label = names[target_node] and (names[target_node] .. " (" .. target_node .. ")") or target_node
    local payload: Object = {
        source_node = origin.source_node, source_workspace = origin.source_workspace, subject = origin.subject,
        binding_id = origin.binding_id, target_node = target_node, target_workspace = target_workspace,
        scope = scope, requester_name = origin.requester_name,
    }
    local prompt = origin.requester_name .. " from " .. source_label .. " (workspace " .. origin.source_workspace
        .. ", subject " .. origin.subject .. ", binding " .. origin.binding_id .. ") asks to " .. SCOPE_TEXT[scope]
        .. " on " .. target_label .. " (workspace " .. target_workspace .. "). Choose scope: "
        .. "list (read-only: see only workspace " .. target_workspace .. "'s folder, desktops and windows), "
        .. "desktops (create/rename desktops in workspace " .. target_workspace .. " and open/move/close only its own windows in workspace " .. target_workspace .. "), "
        .. "or arrange (same as desktops, plus folder_add to register new absolute folders on this machine as workspaces without granting filesystem access or access to those workspaces). "
        .. "Never accesses other workspaces' desktops or windows, moves or closes other actors' windows, closes desktops, removes workspaces, "
        .. "controls displays, runs terminal commands, answers or attaches. Leave duration_ms empty until revoked."
    return approval("request", {
        workspace_id = target_workspace,
        idempotency_key = question_key(origin.source_node, origin.source_workspace, origin.subject, origin.binding_id, target_node, target_workspace, round),
        request_kind = "question",
        policy = M.POLICY,
        proposal = {kind = "operation", ref = M.REF, revision = "1", payload = payload},
        prompt = {text = prompt},
        response_schema = {type = "object", additionalProperties = false, required = {"scope"}, properties = {
            scope = {type = "string", enum = SCOPE_ORDER,
                description = "list: read-only view of this workspace's folder, desktops and windows; desktops: also create/rename desktops and open/move/close only its own windows in this workspace; arrange: also folder_add to register new folders on this machine as workspaces (without access to them)"},
            duration_ms = {type = "integer", minimum = 1, maximum = M.MAX_DURATION_MS,
                description = "Milliseconds the grant lasts; leave empty until revoked"}}},
    }, target_workspace)
end

local function target_workspace_of(raw_workspace: unknown): (string?, string?)
    if raw_workspace ~= nil and raw_workspace ~= "" then
        local explicit = bounds.id(raw_workspace)
        if not explicit then return nil, "target workspace is malformed" end
        local existing, err = workspaces.workspace(explicit)
        if not existing then return nil, err or "target workspace does not exist" end
        return existing.id, nil
    end
    local rows, err = workspaces.list()
    if not rows then return nil, err end
    local cwd = workspaces.normalize(assert(system.process.cwd()))
    for _, row in ipairs(rows) do
        if row.path == cwd then return row.id, nil end
    end
    return nil, "target home workspace is unavailable"
end

-- origin runs on the originating node inside bee.hive.binding:call to stamp
-- the authenticated gateway requester identity; never accepts caller fields.
function M.origin(raw: unknown): Object
    local asked = bounds.object(raw)
    if not asked or bounds.fields(asked, {}) then return failure("workspace origin takes no fields") end
    local actor = security.actor()
    local subject = actor and bounds.id(actor:id()) or nil
    local binding = bounds.object(ctx.get("bee.gateway.binding"))
    local source_workspace = binding and bounds.id(binding.workspace_id) or nil
    local binding_id = binding and bounds.id(binding.binding_id) or nil
    if not subject or not binding or binding.subject ~= subject or not source_workspace or not binding_id then
        return failure("remote workspace control requires an authenticated gateway requester")
    end
    local source_node = assert(system.node.id())
    if subject:match("^bs:") then
        local sn, sw = subject:match("^bs:([^:]+):([^:]+):[^:]+$")
        if sn ~= source_node or sw ~= source_workspace then
            return failure("source session does not belong to this node and workspace")
        end
    end
    local machine = machines.read()[source_node]
    local requester_name: string? = nil
    if subject:match("^bs:") then
        local named_raw, name_error = funcs.call("bee.threads.sessions.binding:agent_name", {workspace_id = source_workspace, session = subject})
        local named = not name_error and bounds.object(named_raw)
        local value = named and named.ok == true and bounds.object(named.value)
        requester_name = value and bounds.line(value.name, 160) or nil
        if not requester_name then requester_name = machine and ("Agent session on " .. machine) or "Agent session" end
    elseif subject:match("^bee%.mcp:") then
        requester_name = machine and ("Paired MCP client on " .. machine) or "Paired MCP client"
    else
        requester_name = machine and ("Agent on " .. machine) or "Agent"
    end
    return {ok = true, value = {
        source_node = source_node, source_workspace = source_workspace, subject = subject,
        binding_id = binding_id, requester_name = requester_name,
    }}
end

-- authorize runs on the target node under bee.hive.supervisor to verify a live
-- central workspace grant bound to peer, origin workspace, subject, target
-- node, target workspace and operation scope, raising Needs you when absent.
function M.authorize(raw: unknown): Object
    local asked = bounds.object(raw)
    local caller = bounds.object(ctx.get("bee.hive.caller"))
    local actor = security.actor()
    if not asked or not caller or not actor or actor:id() ~= "bee.hive.supervisor" then
        return failure("trusted Hive peer identity is required")
    end
    local peer = bounds.id(caller.node)
    if not peer then return failure("authenticated peer node is required") end
    if asked.inspection == true or asked.operation == nil or asked.origin == nil then
        return failure("remote workspace control requires an attributed operation")
    end
    local operation = bounds.member(asked.operation, M.SCOPES.arrange)
    local min_scope = operation and minimum_scope(operation) or nil
    if not operation or not min_scope then return failure("unknown workspace operation") end
    local origin, origin_error = decode_origin(asked.origin, peer)
    if not origin then return failure(origin_error or "invalid requester origin") end
    local target_node = assert(system.node.id())
    local target_workspace, ws_error = target_workspace_of(asked.workspace_id)
    if not target_workspace then return failure(ws_error or "target workspace is unavailable") end
    local listed, list_error = approval("list", {workspace_id = target_workspace, limit = 64}, target_workspace)
    if not listed then return failure(tostring(list_error)) end
    local pending = false
    local declined_same_binding = false
    local asked_count = 0
    for _, item in ipairs(bounds.dense_list(listed.requests, 64, "approval requests") or {}) do
        local view = bounds.object(item)
        local data = view and decode_proposal(view) or nil
        if view and data and view.request_kind == "question" and matches_binding(data, origin, target_node, target_workspace) then
            local apply_error = resolved(view, data, target_workspace)
            if apply_error then return failure(apply_error) end
            asked_count = asked_count + 1
            if view.state == "pending" then pending = true end
            if view.state == "decided" and view.decision == "denied" then
                declined_same_binding = true
            end
        end
    end
    local active, active_error = active_windows(target_workspace)
    if not active then return failure(tostring(active_error)) end
    local selected: ActiveGrant? = nil
    for _, grant in ipairs(active) do
        if matches_binding(grant, origin, target_node, target_workspace) then
            if not selected or (selected.revision or 0) < (grant.revision or 0) then selected = grant end
        end
    end
    if not selected then
        if pending then
            return failure("remote workspace access is not yet approved on this machine; Needs you holds the request")
        end
        if declined_same_binding then
            return failure("the person declined remote workspace access for this agent on this machine")
        end
        local _, ask_error = ask(origin, target_node, target_workspace, min_scope, asked_count)
        return failure("remote workspace access requires approval on this machine"
            .. (ask_error and (": " .. ask_error) or "; Needs you holds the request"))
    end
    if not permitted(selected.scope, operation) then
        return failure("remote workspace grant (" .. selected.scope .. ") does not permit " .. operation)
    end
    local refs: {string} = {}
    local actions: {string} = {}
    for _, name in ipairs(M.SCOPES[selected.scope]) do
        refs[#refs + 1] = remote_ref(name)
        actions[#actions + 1] = "bee.node.workspace." .. name
    end
    return {ok = true, value = {
        subject = M.remote_actor(peer, origin.source_workspace, origin.subject, origin.binding_id, target_workspace),
        workspace_id = target_workspace,
        allowance_revision = selected.revision,
        origin = origin,
        workspace_operations = refs,
        workspace_permissions = actions,
        policies = {"bee.node.security:peer_workspace_policy"},
    }}
end

-- run executes one target-authorized remote workspace operation locally on the
-- target node owner as the authenticated remote actor.
function M.run(operation: string, raw: unknown): workspace_core.Reply
    local actor = security.actor()
    local agent = actor and actor:id() or ""
    if agent:sub(1, #M.SUBJECT_PREFIX) ~= M.SUBJECT_PREFIX then
        return {ok = false, value = nil, error = {code = "DENIED", message = "remote workspace operation requires a target-authorized actor"}}
    end
    local workspace_id = bounds.id(ctx.get("bee.workspace_id"))
    if not workspace_id or not security.can("bee.node.workspace." .. operation, workspace_id) then
        return {ok = false, value = nil, error = {code = "DENIED", message = "remote workspace operation permission is denied"}}
    end
    local arguments = bounds.object(raw)
    if not arguments then
        return {ok = false, value = nil, error = {code = "INVALID", message = "workspace operation arguments must be an object"}}
    end
    local clean: Object = {}
    for key, value in pairs(arguments) do
        if key ~= "operation_key" then clean[key] = value end
    end
    return workspace_core.execute(assert(system.node.id()), agent, operation, clean, workspace_id)
end

return M

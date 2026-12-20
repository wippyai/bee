-- MIT. Remote workspace authorization and target-side execution. The target
-- node is the sole authority: every remote call carries an origin attested on
-- its source node, is checked by the target's Hive supervisor against one
-- central human-reviewed approval window under hive-workspace-agents, and
-- executes locally on the target node owner as a canonical remote actor derived
-- from the authenticated requester, originating node, workspace and binding.
local security = require("security")
local hash = require("hash")
local funcs = require("funcs")
local ctx = require("ctx")
local system = require("system")
local bounds = require("bounds")
local workspaces = require("workspaces")
local machines = require("machines")
local workspace_core = require("workspace_core")

local M = {}
M.APP = "bee.gateway.app:app"
M.SERVICE = "workspace"
M.POLICY = "hive-workspace-agents"
M.REF = "bee.node:workspace_allowance"
M.SUPERVISOR = "bee.hive.supervisor"
M.SUBJECT_PREFIX = "bee.hive.workspace."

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
type Proposal = {source_node: string, source_workspace: string, subject: string, binding_id: string,
    target_node: string, target_workspace: string, scope: string}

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

local function request_key(origin: Origin, target_node: string, target_workspace: string, prior_id: string?): string
    local seed = origin.source_node .. "\n" .. origin.source_workspace .. "\n" .. origin.subject .. "\n"
        .. origin.binding_id .. "\n" .. target_node .. "\n" .. target_workspace
    if prior_id then seed = seed .. "\n" .. prior_id end
    return "bee.node.workspace.allowance:" .. assert(hash.sha256(seed))
end

local function approval(method: string, request: Object): (Object?, string?)
    local raw, err = funcs.call("bee.approvals.binding:" .. method, request)
    local reply = bounds.object(raw)
    if err or not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, tostring(err or (fault and fault.message) or "approval owner refused")
    end
    return bounds.object(reply.value), nil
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
    if view.policy ~= M.POLICY or view.request_kind ~= "permission" or not proposal or proposal.ref ~= M.REF then return nil end
    local data = bounds.object(proposal.payload)
    if not data or bounds.fields(data, {"source_node", "source_workspace", "subject", "binding_id",
        "target_node", "target_workspace", "scope"}) then
        return nil
    end
    local source_node = bounds.id(data.source_node)
    local source_workspace = bounds.id(data.source_workspace)
    local subject = bounds.id(data.subject)
    local binding_id = bounds.id(data.binding_id)
    local target_node = bounds.id(data.target_node)
    local target_workspace = bounds.id(data.target_workspace)
    local scope = bounds.member(data.scope, SCOPE_ORDER)
    if not source_node or not source_workspace or not subject or not binding_id
        or not target_node or not target_workspace or not scope then
        return nil
    end
    if target_workspace ~= view.workspace_id then return nil end
    return {source_node = source_node, source_workspace = source_workspace, subject = subject,
        binding_id = binding_id, target_node = target_node, target_workspace = target_workspace, scope = scope}
end

local function binding_match(origin: Origin, target_node: string, target_workspace: string): Object
    return {source_node = origin.source_node, source_workspace = origin.source_workspace, subject = origin.subject,
        binding_id = origin.binding_id, target_node = target_node, target_workspace = target_workspace}
end

local function matches_binding(data: Proposal, origin: Origin, target_node: string, target_workspace: string): boolean
    return data.source_node == origin.source_node
        and data.source_workspace == origin.source_workspace
        and data.subject == origin.subject
        and data.binding_id == origin.binding_id
        and data.target_node == target_node
        and data.target_workspace == target_workspace
end

local function find_request(workspace: string, match: Object, extra: Object): (Object?, string?)
    local query: Object = {workspace_id = workspace, policy = M.POLICY, ref = M.REF, payload_match = match, limit = 1}
    for key, value in pairs(extra) do query[key] = value end
    local listed, err = approval("list", query)
    if not listed then return nil, err end
    local rows = bounds.dense_list(listed.requests, 1, "approval requests")
    if not rows then return nil, "approval lookup reply is malformed" end
    if #rows == 0 then return nil, nil end
    return bounds.object(rows[1]), nil
end

local function ask(origin: Origin, target_node: string, target_workspace: string, scope: string, prior_id: string?): (Object?, string?)
    local names = machines.read()
    local source_label = names[origin.source_node] and (names[origin.source_node] .. " (" .. origin.source_node .. ")") or origin.source_node
    local target_label = names[target_node] and (names[target_node] .. " (" .. target_node .. ")") or target_node
    local payload: Object = {
        source_node = origin.source_node, source_workspace = origin.source_workspace, subject = origin.subject,
        binding_id = origin.binding_id, target_node = target_node, target_workspace = target_workspace, scope = scope,
    }
    local prompt = origin.requester_name .. " from " .. source_label .. " (workspace " .. origin.source_workspace
        .. ", subject " .. origin.subject .. ", binding " .. origin.binding_id .. ") asks for scope " .. scope
        .. " to " .. SCOPE_TEXT[scope] .. " on " .. target_label .. " (workspace " .. target_workspace
        .. "). Never accesses other workspaces' desktops or windows, moves or closes other actors' windows, "
        .. "closes desktops, removes workspaces, controls displays, runs terminal commands, answers or attaches. "
        .. "Choose a grant duration to allow, or deny."
    return approval("request", {
        workspace_id = target_workspace,
        idempotency_key = request_key(origin, target_node, target_workspace, prior_id),
        request_kind = "permission",
        policy = M.POLICY,
        proposal = {kind = "operation", ref = M.REF, revision = "1", payload = payload},
        prompt = {text = prompt},
    })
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
-- central approval_window grant bound to peer, origin workspace, subject,
-- binding, target node, target workspace and operation scope, raising one
-- human-reviewed Needs you permission request when absent.
function M.authorize(raw: unknown): Object
    local asked = bounds.object(raw)
    local caller = bounds.object(ctx.get("bee.hive.caller"))
    local actor = security.actor()
    if not asked or not caller or not actor or actor:id() ~= M.SUPERVISOR then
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
    local match = binding_match(origin, target_node, target_workspace)

    local granted, grant_error = find_request(target_workspace, match, {active_window = true})
    if grant_error then return failure(grant_error) end
    if granted then
        local data = decode_proposal(granted)
        local window = bounds.object(granted.window_grant)
        if not data or not window or not matches_binding(data, origin, target_node, target_workspace)
            or window.owner_node ~= target_node or window.workspace_id ~= target_workspace
            or window.requester_id ~= M.SUPERVISOR or window.policy ~= M.POLICY or window.revoked_at ~= nil then
            return failure("remote workspace grant is invalid")
        end
        if not permitted(data.scope, operation) then
            return failure("remote workspace grant (" .. data.scope .. ") does not permit " .. operation)
        end
        local refs: {string} = {}
        local actions: {string} = {}
        for _, name in ipairs(M.SCOPES[data.scope]) do
            refs[#refs + 1] = remote_ref(name)
            actions[#actions + 1] = "bee.node.workspace." .. name
        end
        return {ok = true, value = {
            subject = M.remote_actor(peer, origin.source_workspace, origin.subject, origin.binding_id, target_workspace),
            workspace_id = target_workspace,
            allowance_revision = bounds.integer(window.granted_ms),
            origin = origin,
            workspace_operations = refs,
            workspace_permissions = actions,
            policies = {"bee.node.security:peer_workspace_policy"},
        }}
    end

    local pending, pending_error = find_request(target_workspace, match, {states = {"pending"}, live_pending = true})
    if pending_error then return failure(pending_error) end
    if pending then
        return failure("remote workspace access is not yet approved on this machine; Needs you holds the request")
    end
    local declined, declined_error = find_request(target_workspace, match, {states = {"decided"}, decision = "denied"})
    if declined_error then return failure(declined_error) end
    if declined then
        return failure("the person declined remote workspace access for this agent on this machine")
    end
    local latest, latest_error = find_request(target_workspace, match, {})
    if latest_error then return failure(latest_error) end
    local prior_id = latest and bounds.id(latest.approval_id) or nil
    local _, ask_error = ask(origin, target_node, target_workspace, min_scope, prior_id)
    return failure("remote workspace access requires approval on this machine"
        .. (ask_error and (": " .. ask_error) or "; Needs you holds the request"))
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

-- MIT.
local funcs = require("funcs")
local approval_effect = require("approval_effect")
local security = require("security")
local bounds = require("bounds")
local json = require("json")
local cdc = require("cdc")
local uuid = require("uuid")
local env = require("env")
local system = require("system")
local client = require("client")
local principal = require("principal")

local M = {}
type Object = {[string]: unknown}

function M.isolated(label: string, base: string?): (string, string)
    local path = (base or assert(env.get("bee.env:machine_home"))) .. "/" .. label .. "-" .. assert(uuid.v7())
    local added, err = client.call(assert(system.node.id()), "workspace_add", {path = path, label = label})
    if not added then error("workspace_add: " .. tostring(err)) end
    return tostring(added.workspace), path
end

-- Each suite closes what it opened on the workspace desktops.
function M.running(): {[string]: boolean}
    local listed, err = client.call(assert(system.node.id()), "list", {})
    if not listed then error("list: " .. tostring(err)) end
    local ids: {[string]: boolean} = {}
    for _, raw in ipairs((listed.running or {}) :: {unknown}) do
        local instance = bounds.object(raw)
        if instance then ids[tostring(instance.id)] = true end
    end
    return ids
end

function M.close_presented(before: {[string]: boolean})
    for id in pairs(M.running()) do
        if not before[id] then
            local _, err = client.call(assert(system.node.id()), "close", {id = id, force = true})
            if err then error("close " .. id .. ": " .. tostring(err)) end
        end
    end
end

function M.author(workspace: string, name: string): funcs.Executor
    local actor = assert(security.new_actor("bee.tests." .. name .. "_author", {workspace_id = workspace, name = name}))
    local scope = security.new_scope({assert(security.policy("bee.security.gateway:gateway_tool_overlay_policy")),
        assert(security.policy("bee.security.gateway:gateway_tool_delivery_policy"))})
    return funcs.new():with_actor(actor):with_scope(scope)
end

function M.reply(raw: unknown, err: unknown): Object
    if err then error(tostring(err)) end
    return assert(bounds.object(raw))
end

function M.value(answer: Object): Object
    if answer.ok ~= true then
        local fault = bounds.object(answer.error) or {}
        error(tostring(fault.code or answer.code) .. ": " .. tostring(fault.message or answer.message))
    end
    return assert(bounds.object(answer.value))
end

function M.freeze(writer: funcs.Executor, overlay: string, entries: {Object}, version: string): unknown
    local listed = M.value(M.reply(writer:call("bee.gov:overlay_call", {operation = "list"})))
    local revision = 0
    for _, raw in ipairs((listed.overlays or {}) :: {unknown}) do
        local row = assert(bounds.object(raw))
        if row.overlay_id == overlay then revision = math.floor(tonumber(row.revision) or 0) end
    end
    if revision == 0 then
        revision = math.floor(tonumber(M.value(M.reply(writer:call("bee.gov:overlay_call", {operation = "create",
            overlay_id = overlay, expected_revision = 0, idempotency_key = overlay .. "-create"}))).revision) or 0)
    end
    local put = M.value(M.reply(writer:call("bee.gov:overlay_call", {operation = "put", overlay_id = overlay,
        expected_revision = revision, idempotency_key = overlay .. "-put-" .. version, path = "entries.json",
        content = assert(json.encode(entries))})))
    local frozen = M.value(M.reply(writer:call("bee.gov:overlay_call", {operation = "freeze", overlay_id = overlay,
        expected_revision = put.revision, idempotency_key = overlay .. "-freeze-" .. version})))
    return frozen.digest
end

function M.deliver(writer: funcs.Executor, overlay: string, workspace: string, entries: {Object}, version: string): Object
    return M.request(writer, overlay, workspace, version, M.freeze(writer, overlay, entries, version))
end

function M.request(writer: funcs.Executor, overlay: string, workspace: string, version: string, digest: unknown): Object
    return M.reply(writer:call("bee.gov:delivery_call", {operation = "request", workspace_id = workspace,
        source_overlay_id = overlay, version = version, snapshot_digest = digest}))
end

function M.person(workspace: string): funcs.Executor
    local identity = assert(principal.value(workspace, "delivery-inbox", "bee.approvals.inbox.app:app", "1", 1))
    return funcs.new():with_actor(assert(security.new_actor(identity.id, identity.metadata)))
end

function M.answer(workspace: string, approval_id: unknown, decision: string, response: unknown?): Object
    local person = M.person(workspace)
    return approval_effect.decide(person, approval_id, decision, response)
end

function M.approve(workspace: string, approval_id: unknown): Object
    return M.answer(workspace, approval_id, "approved")
end

function M.drain(): unknown
    local worker = funcs.new():with_actor(assert(security.new_actor("bee.gov.activation")))
    local drained, drain_error = worker:call("bee.tests.gov:activation_drain_probe", {})
    if drain_error then error(tostring(drain_error)) end
    return drained
end

function M.installed(writer: funcs.Executor, overlay: string, workspace: string, version: string, _intent_id: unknown): Object
    local changes = assert(cdc.stream("bee:changes", {tables = {"gov_install"}, ops = {"insert", "update"}}))
    local drained = M.drain()
    local updates = changes:channel()
    while true do
        local status = M.value(M.reply(writer:call("bee.gov:delivery_call", {operation = "status",
            workspace_id = workspace, source_overlay_id = overlay, version = version})))
        if status.phase == "installed" then
            changes:close()
            return status
        elseif status.phase == "left out" or status.phase == "removed" then
            changes:close()
            error("install of " .. version .. " settled " .. tostring(status.phase) .. ": " .. tostring(json.encode(status.problem or drained)))
        end
        assert((updates:receive()), "install change stream closed before settlement")
        M.drain()
    end
end

function M.settle(writer: funcs.Executor, overlay: string, workspace: string, delivered: Object, version: string): Object
    if delivered.approval_id ~= nil then M.approve(workspace, delivered.approval_id) end
    return M.installed(writer, overlay, workspace, version, delivered.intent_id)
end

function M.restart(owners: {string}): {unknown}
    local node = funcs.new():with_actor(assert(security.new_actor("bee.gov.activation")))
    local refused, restart_error = node:call("bee.tests.gov:boot_recovery_probe", {owners = owners})
    if restart_error then error(tostring(restart_error)) end
    return assert(bounds.array(refused, 256))
end

function M.share(workspace: string, overlay: string, version: string): Object
    local identity = assert(principal.value(workspace, "delivery-library", "bee.apps.library.app:app", "1", 1))
    local scope = security.new_scope({assert(security.policy("bee.apps.library:destination_client")),
        assert(security.policy("bee.apps.library:delivery_operations")), assert(security.policy("bee.apps.library:delivery_share"))})
    return M.reply(funcs.new():with_actor(assert(security.new_actor(identity.id, identity.metadata))):with_scope(scope)
        :call("bee.gov:delivery_call", {operation = "publish", workspace_id = workspace, source_overlay_id = overlay, version = version}))
end

function M.library(workspace: string, request: Object): Object
    local identity = assert(principal.value(workspace, "delivery-library", "bee.apps.library.app:app", "1", 1))
    local scope = security.new_scope({assert(security.policy("bee.apps.library:destination_client")),
        assert(security.policy("bee.apps.library:delivery_operations"))})
    request.workspace_id = workspace
    return M.reply(funcs.new():with_actor(assert(security.new_actor(identity.id, identity.metadata))):with_scope(scope)
        :call("bee.gov:destination_call", request))
end

return M

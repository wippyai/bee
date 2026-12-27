-- SPDX-License-Identifier: MIT
-- Bound Hub requests for governed applications use the unified bee.gov destination.
local bounds = require("bounds")
local installation = require("installation")
local canonical = require("canonical")
local hash = require("hash")

local M = {}

type Object = {[string]: unknown}
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
type Binding = {binding_id: string, subject: string, action_id: string, attempt_id: string, thread_id: string, workspace_id: string?}
type Call = (Object) -> Reply

local function fail(code: string, message: string): Reply
    return {ok = false, value = nil, error = {code = code, message = message}}
end

local function context(binding: Binding): installation.Context
    return {binding_id = binding.binding_id, thread_id = binding.thread_id, action_id = binding.action_id, attempt_id = binding.attempt_id}
end

local function prefix(binding: Binding): string
    local key = assert(installation.idempotency_key(context(binding), string.rep("0", 64)))
    return "gov:" .. key:sub(#"hub-install:" + 1) .. "."
end

local function outcome(binding: Binding, request_id: string, value: unknown): Reply
    local item = bounds.object(value)
    local slot = item and bounds.id(item.slot) or nil
    if not item or item.workspace ~= binding.workspace_id or not slot then
        return fail("DENIED", "installation does not belong to this binding and workspace")
    end
    local phase = tostring(item.phase or "")
    local status = phase == "waiting for you" and "pending"
        or (phase == "installed" and "applied" or (phase == "removed" and "applied" or "failed"))
    local prob = bounds.object(item.problem)
    if prob and prob.code == "DENIED" then status = "refused" end
    return {
        ok = true,
        value = {
            request_id = request_id, approval_id = item.approval_id, status = status,
            component = slot:match("^hub:(.+)$"), version = item.version,
            phase = phase, generation = item.generation,
            message = prob and prob.message or nil,
        },
    }
end

function M.status(call: Call, binding: Binding, request_id: string): Reply
    local pfx = prefix(binding)
    if request_id:sub(1, #pfx) ~= pfx then return fail("DENIED", "installation does not belong to this binding and attempt") end
    local slot = request_id:sub(#pfx + 1)
    local reply = call({operation = "status", workspace_id = binding.workspace_id, slot = slot})
    if not reply.ok then return reply end
    return outcome(binding, request_id, reply.value)
end

function M.request(call: Call, binding: Binding, planned: Object, parameters: {installation.Parameter}): Reply
    local component, version = bounds.id(planned.component), bounds.id(planned.version)
    if not component or not version then return fail("INCOMPLETE", "governed Hub plan is malformed") end
    local workspace = binding.workspace_id
    if not workspace then return fail("DENIED", "this binding names no workspace") end
    local slot = "hub:" .. component
    local request_id = prefix(binding) .. slot
    local reply = call({operation = "install_hub", workspace_id = workspace, component = component, version = version, parameters = parameters})
    if not reply.ok then return reply end
    return outcome(binding, request_id, reply.value)
end

function M.installed(call: Call, binding: Binding, component: string): (Object?, Reply?)
    local reply = call({operation = "list", workspace_id = binding.workspace_id})
    if not reply.ok then return nil, reply end
    local value = bounds.object(reply.value)
    local rows = value and bounds.array(value.installs, 128)
    if not rows then return nil, fail("UNAVAILABLE", "application inventory is malformed") end
    for _, raw in ipairs(rows) do
        local item = bounds.object(raw)
        if item and item.slot == "hub:" .. component and item.phase == "installed" then
            return item, nil
        end
    end
    return nil, nil
end

function M.removal(binding: Binding, component: string, current: Object): (Object?, string?, string?)
    local gen = bounds.count(current.generation)
    local version = bounds.id(current.version)
    local digest_val = bounds.digest_hex(current.applied_digest)
    if not gen or not version or not digest_val then return nil, nil, "installed application is malformed" end
    local bytes, problem = canonical.encode({component = component, generation = gen, artifact_digest = digest_val, action = "uninstall"})
    local dig = bytes and hash.sha256(bytes) or nil
    if not dig then return nil, nil, problem or "cannot measure application removal" end
    return {
        kind = "operation", ref = installation.REF, revision = dig, input_digest = dig,
        payload = {
            route = "governed", action = "uninstall", component = component, version = version,
            source = "hub", plan_digest = dig, migration_policy = "block",
            generation = gen, artifact_digest = digest_val, slot = "hub:" .. component,
            binding_id = binding.binding_id, thread_id = binding.thread_id,
            action_id = binding.action_id, attempt_id = binding.attempt_id,
            dependency_changes = {"remove " .. component .. " " .. version},
            permission_changes = {"remove the application's grants"},
            migrations = {}, auto_start = {}, consequence = "The application's saved data and its migration ledger remain.",
        },
    }, "Remove " .. component .. " " .. version .. " from this workspace? Saved data stays.", nil
end

function M.remove(call: Call, binding: Binding, proposal: Object): Object
    local payload = bounds.object(proposal.payload)
    if not payload or payload.route ~= "governed" or payload.action ~= "uninstall"
        or payload.binding_id ~= binding.binding_id or payload.thread_id ~= binding.thread_id
        or payload.action_id ~= binding.action_id or payload.attempt_id ~= binding.attempt_id
        or payload.slot ~= "hub:" .. tostring(payload.component) then
        return {ok = false, code = "DENIED", message = "removal does not belong to this binding and attempt"}
    end
    local result = call({operation = "remove", workspace_id = binding.workspace_id,
        slot = payload.slot, expected_generation = payload.generation})
    if not result.ok then
        return {ok = false, code = result.error and result.error.code, message = result.error and result.error.message}
    end
    return {ok = true, value = {state = "complete", message = "Application removed; saved data stays"}}
end

return M

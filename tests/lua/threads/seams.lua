-- SPDX-License-Identifier: MIT
local controllers = require("controllers")
local ctx = require("ctx")
local registry = require("registry")
local process = require("process")
-- The Sessions SDK suites' synthetic owners answer the session contracts
-- unless a suite hands the contract back to the node's owner by marking the
-- synthetic binding default = false.
local OWNERS: {[string]: string} = {
    ["bee.threads.sessions:contract"] = "bee.tests.threads.sessions:fake_owner",
    ["bee.threads.sessions:catalog"] = "bee.tests.threads.sessions:fake_catalog_owner",
}
local function answering(contract: string): string?
    local owner = OWNERS[contract]
    if not owner then return nil end
    local entry, problem = registry.get(owner)
    if not entry then error("synthetic sessions owner " .. owner .. ": " .. tostring(problem)) end
    local data = entry.data :: {contracts: {{contract: string, default: boolean?}}}
    for _, implemented in ipairs(data.contracts) do
        if implemented.contract == contract then return implemented.default ~= false and owner or nil end
    end
    return nil
end
local function registered(name: string): boolean
    return process.registry.lookup(name, process.registry.LOCAL) ~= nil
end
return {
    ["bee.sessions.peer_directory.discover"] = function(payload: unknown?): unknown
        if not registered("bee.test.sessions.peer_discovered") then return nil end
        controllers.notify("bee.test.sessions.peer_discovered", nil, payload)
        return {ok = true, value = {tools = {{definition_id = "bee.harness.app:app", service = "sessions", operation = "list",
            workspace_id = string.rep("c", 32)}}}}
    end,
    ["bee.threads.sessions.catalog.measured"] = function(payload: unknown?): unknown
        controllers.notify("bee.test.catalog.measured", nil, payload)
        return nil
    end,
    ["bee.harness.launch.probed"] = function(payload: unknown?): unknown
        controllers.notify("bee.test.readiness.probed", nil, payload)
        return nil
    end,
    ["bee.contract.binding"] = function(payload: unknown?): unknown
        if type(payload) ~= "table" or type(payload.contract) ~= "string" then return nil end
        return answering(payload.contract)
    end,
    ["bee.threads.service.owners"] = function()
        if ctx.get("bee.test.registry.fault") == "bee.threads.owner" then return "registry unavailable" end
        return nil
    end,
    ["bee.threads.hooks.cancelled"] = function(pending)
        local hook = pending :: {id: string, future: {is_canceled: (any) -> boolean}}
        controllers.notify("bee.test.hook.cancelled", nil, {invocation_id = hook.id, cancelled = hook.future:is_canceled()})
        return nil
    end,
    ["bee.threads.hooks.budget"] = function(payload)
        return controllers.registered("bee.test.hook.budget", "bee.test.hook.expire", nil, payload)
    end,
    ["bee.threads.service.committed"] = function()
        return controllers.registered("bee.test.threads.hold", "bee.test.threads.release", nil, {})
    end,
    ["bee.threads.service.capture_closed"] = function()
        return controllers.registered("bee.test.threads.terminal", "bee.test.threads.resume", nil, {})
    end,
    ["bee.threads.service.pump"] = function()
        return false
    end,
}

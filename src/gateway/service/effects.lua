-- SPDX-License-Identifier: MIT
local registry = require("registry")
local security = require("security")
local funcs = require("funcs")
local bounds = require("bounds")
local hub_changes = require("hub_changes")
local M = {}
local function executor(kind: string): (funcs.Executor, string)
    for _, entry in ipairs(registry.find({["meta.type"] = "bee.gateway.effect_scope"}) or {}) do
        local data = bounds.object(entry.data)
        if data and data.kind == kind and type(data.entry) == "string" then
            local policies: {security.Policy} = {}
            for _, id in ipairs(assert(bounds.array(data.policies, 64))) do
                if type(id) ~= "string" then error("invalid gateway effect scope") end
                policies[#policies + 1] = assert(security.policy(id))
            end
            local scoped = funcs.new():with_actor(security.new_actor("bee.gateway.worker"))
                :with_scope(security.new_scope(policies))
            return assert(scoped), data.entry
        end
    end
    error("gateway effect scope missing: " .. kind)
end
-- pending reports approved Hub changes, of one kind or either, still to be made.
function M.pending(kind: hub_changes.Kind?): boolean
    local changes, problem = hub_changes.pending(kind)
    if not changes then error(problem or "approved Hub changes are unreadable") end
    return #changes > 0
end
function M.drain(kind: hub_changes.Kind): boolean
    while M.pending(kind) do
        local scoped, entry = executor(kind)
        local raw, problem = scoped:call(entry)
        local reply = bounds.object(raw)
        if problem then error(problem) end
        if not reply or reply.ok ~= true then return false end
        if type(reply.count) ~= "number" or reply.count < 1 then error("approved Hub changes make no progress") end
    end
    return true
end
return M

-- SPDX-License-Identifier: MIT
local test = require("test")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")

-- declared is the policy list a shell command runs under.
local function declared(command: string): {string}
    local entry = assert(registry.get(command))
    local meta = assert(bounds.object(assert(bounds.object(entry.meta.command)).security))
    local names: {string} = {}
    for _, name in ipairs(assert(bounds.array(meta.policies, 32))) do names[#names + 1] = tostring(name) end
    return names
end

local function scope(names: {string}): security.Scope
    local policies: {security.Policy} = {}
    for index, name in ipairs(names) do policies[index] = assert(security.policy(name)) end
    return security.new_scope(policies)
end

-- read_by asks for a cause under a command's actor and scope; it answers the
-- cause, or why the call gave none.
local function read_by(command: string, id: string): (string?, string?)
    local reply, problem = funcs.new():with_actor(security.new_actor("bee.shell")):with_scope(scope(declared(command)))
        :call("bee.diagnostics:read", {kind = "attempt", id = id})
    if problem then return nil, tostring(problem) end
    local answered = assert(bounds.object(reply))
    local entry = bounds.object(answered.entry)
    if not entry then return nil, tostring(answered.code) end
    return tostring(entry.cause), nil
end

-- allowing lists the shipped policies that allow action on resource.
local function allowing(action: string, resource: string): {string}
    local found: {string} = {}
    local actor = security.new_actor("bee.test.scan", {})
    for _, kind in ipairs({"security.policy", "security.policy.expr"}) do
        for _, entry in ipairs(assert(registry.find({[".kind"] = kind}))) do
            if entry.id:sub(1, 4) == "bee." and entry.id:sub(1, 10) ~= "bee.tests." then
                local policy = assert(security.policy(entry.id))
                if security.new_scope({policy}):evaluate(actor, action, resource) == "allow" then found[#found + 1] = entry.id end
            end
        end
    end
    table.sort(found)
    return found
end

local function define_tests()
    test.describe("who reads a raw cause", function()
        test.it("is the node's own shell, after it is kept", function()
            local cause = "refused sk-bee-sentinel-authority-2c90"
            local reply = assert(funcs.call("bee.diagnostics:record", {kind = "attempt", id = "authority-one", stage = "raise", cause = cause}))
            test.eq(assert(bounds.object(reply)).ok, true)
            test.eq(read_by("bee.shell:main", "authority-one"), cause)
        end)
        test.it("is not a client display, on this machine or another", function()
            local held, problem = read_by("bee.shell:client", "authority-one")
            test.is_nil(held)
            test.not_nil(problem)
        end)
        test.it("is granted by one policy, held by bee.shell:main alone", function()
            test.eq(table.concat(allowing("bee.diagnostics.read", "bee:diagnostics_db"), ","), "bee.shell:diagnostics")
            local holders: {string} = {}
            for _, entry in ipairs(assert(registry.find({[".kind"] = "process.lua"}))) do
                local command = bounds.object(entry.meta.command)
                local declared_security = command and bounds.object(command.security)
                for _, name in ipairs(declared_security and bounds.array(declared_security.policies, 32) or {}) do
                    if name == "bee.shell:diagnostics" then holders[#holders + 1] = entry.id end
                end
            end
            test.eq(table.concat(holders, ","), "bee.shell:main")
        end)
    end)
end

return {run = test.run_cases(define_tests)}

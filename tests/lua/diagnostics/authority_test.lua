-- SPDX-License-Identifier: MIT
local test = require("test")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local application = require("application")
local capabilities = require("capabilities")

-- The wippy.security:process group's allow-all rule.
local EVERYTHING = "wippy.security:general"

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

local function read_by(command: string, id: string): (string?, string?)
    local reply, problem = funcs.new():with_actor(security.new_actor("bee.shell")):with_scope(scope(declared(command)))
        :call("bee.diagnostics:recent", {})
    if problem then return nil, tostring(problem) end
    local answered = assert(bounds.object(reply))
    for _, value in ipairs(bounds.array(answered.entries, 256) or {}) do
        local entry = assert(bounds.object(value))
        if entry.id == id then return tostring(entry.cause), nil end
    end
    return nil, tostring(answered.code)
end

local function allowing(action: string, resource: string): {string}
    local found: {string} = {}
    local actor = security.new_actor("bee.application:" .. string.rep("a", 32) .. ":scan",
        {workspace_id = string.rep("a", 32), definition_id = "bee.harness.app:app"})
    for _, kind in ipairs({"security.policy", "security.policy.expr"}) do
        for _, entry in ipairs(assert(registry.find({[".kind"] = kind}))) do
            local test_support = entry.id:sub(1, 10) == "bee.tests." or (entry.meta and entry.meta.type == "test_support")
                or entry.id:sub(1, 10) == "wippy.test"
            if not test_support then
                local policy = assert(security.policy(entry.id))
                if security.new_scope({policy}):evaluate(actor, action, resource) == "allow" then found[#found + 1] = entry.id end
            end
        end
    end
    table.sort(found)
    return found
end

local function running(id: string): (security.Scope, security.Actor)
    local definition = assert(application.definition(id))
    local held = assert(application.scope(definition, string.rep("a", 32)))
    local data = assert(bounds.object(assert(registry.get(id)).data))
    local declared_security = bounds.object(data.security)
    for _, name in ipairs(declared_security and bounds.array(declared_security.policies, 128) or {}) do
        held = held:with(assert(security.policy(tostring(name))))
    end
    return held, assert(application.actor(string.rep("a", 32), "scan", definition, 1))
end

local function applications(): {string}
    local found: {string} = {}
    for _, entry in ipairs(assert(registry.find({[".kind"] = "process.lua", ["meta.type"] = "bee.application"}))) do
        if entry.id:sub(1, 4) == "bee." and entry.id:sub(1, 10) ~= "bee.tests." then found[#found + 1] = entry.id end
    end
    table.sort(found)
    return found
end

local function define_tests()
    test.describe("who reads a raw cause", function()
        test.it("is the node's own shell, after it is kept", function()
            local cause = "refused sk-bee-sentinel-authority-2c90"
            local reply = assert(funcs.call("bee.diagnostics:record", {kind = "attempt", id = "authority-one", stage = "raise",
                label = "Authority", reason = "it raised an unexpected error", cause = cause}))
            test.eq(assert(bounds.object(reply)).ok, true)
            test.eq(read_by("bee.shell:main", "authority-one"), cause)
        end)
        test.it("is not a client display, on this machine or another", function()
            local held, problem = read_by("bee.shell:client", "authority-one")
            test.is_nil(held)
            test.not_nil(problem)
        end)
        test.it("is granted by no rule over everything that an entry of Bee selects", function()
            local selecting: {string} = {}
            for _, kind in ipairs({"process.lua", "function.lua", "process.service"}) do
                for _, entry in ipairs(assert(registry.find({[".kind"] = kind}))) do
                    if entry.id:sub(1, 3) == "bee" and entry.id:sub(1, 10) ~= "bee.tests." then
                        local data = assert(bounds.object(entry.data))
                        local lifecycle = bounds.object(data.lifecycle)
                        for _, held in ipairs({bounds.object(data.security) or false, lifecycle and bounds.object(lifecycle.security) or false}) do
                            local groups = held and bounds.array(held.groups, 32) or {}
                            for _, group in ipairs(groups) do
                                if group == "wippy.security:process" then selecting[#selecting + 1] = entry.id end
                            end
                        end
                    end
                end
            end
            test.eq(table.concat(selecting, ","), "")
        end)
        test.it("is granted for the diagnostics resource and no other", function()
            test.eq(table.concat(allowing("bee.diagnostics.read", "bee:db"), ","), EVERYTHING)
            test.eq(table.concat(allowing("bee.diagnostics.record", "bee:db"), ","), EVERYTHING)
        end)
        test.it("is a call of the read function from no application's scope, and of the record function from Agents' alone", function()
            local writers: {string} = {}
            for _, id in ipairs(applications()) do
                local held, identity = running(id)
                test.is_false(held:evaluate(identity, "funcs.call", "bee.diagnostics:recent") == "allow"
                    and held:evaluate(identity, "bee.diagnostics.read", "bee:diagnostics_files") == "allow", id .. " reads causes")
                if held:evaluate(identity, "funcs.call", "bee.diagnostics:record") == "allow"
                    and held:evaluate(identity, "bee.diagnostics.record", "bee:diagnostics_files") == "allow" then writers[#writers + 1] = id end
            end
            test.eq(table.concat(writers, ","), "bee.harness.app:app")
        end)
        test.it("is granted by one policy, held by bee.shell:main alone", function()
            test.eq(table.concat(allowing("bee.diagnostics.read", "bee:diagnostics_files"), ","), "bee.shell:diagnostics," .. EVERYTHING)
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

    test.describe("who keeps a raw cause", function()
        local function record_as(held: security.Scope, id: string): {[string]: unknown}
            local reply, problem = funcs.new():with_actor(security.new_actor("bee.test.writer")):with_scope(held)
                :call("bee.diagnostics:record", {kind = "attempt", id = id, stage = "raise", label = "Forged",
                    reason = "forged", cause = "forged"})
            assert(not problem, tostring(problem))
            return assert(bounds.object(reply))
        end
        test.it("is not a caller that may call every function", function()
            local reply = record_as(scope({"bee.tests.diagnostics:caller_policy"}), "forged-caller")
            test.eq(reply.code, "DENIED")
            test.is_nil(read_by("bee.shell:main", "forged-caller"))
        end)
        test.it("is not an installed application", function()
            local held = running("bee.apps.processes.app:app")
            held = held:with(assert(security.policy("bee.tests.diagnostics:caller_policy")))
            test.eq(record_as(held, "forged-app").code, "DENIED")
        end)
        test.it("is granted by one policy, which among applications only Agents holds for its windows", function()
            test.eq(table.concat(allowing("bee.diagnostics.record", "bee:diagnostics_files"), ","), "bee.diagnostics.security:capture," .. EVERYTHING)
            local holders: {string} = {}
            for _, id in ipairs(applications()) do
                local held, identity = running(id)
                if held:evaluate(identity, "bee.diagnostics.record", "bee:diagnostics_files") == "allow" then holders[#holders + 1] = id end
            end
            test.eq(table.concat(holders, ","), "bee.harness.app:app")
        end)
        test.it("is a count, and nothing else, to the Processes application", function()
            local reply = assert(funcs.call("bee.diagnostics:record", {kind = "attempt", id = "authority-count", stage = "raise",
                label = "Counted sk-bee-sentinel-count-91d2", reason = "it raised an unexpected error",
                cause = "refused sk-bee-sentinel-count-91d2"}))
            test.eq(assert(bounds.object(reply)).ok, true)
            local held, identity = running("bee.apps.processes.app:app")
            local answered, problem = funcs.new():with_actor(identity):with_scope(held):call("bee.diagnostics:count", {})
            assert(not problem, tostring(problem))
            local value = assert(bounds.object(answered))
            local fields: {string} = {}
            for name in pairs(value) do fields[#fields + 1] = name end
            table.sort(fields)
            test.eq(table.concat(fields, ","), "count,ok")
            test.is_true((bounds.count(value.count) or 0) >= 1)
            test.is_false(held:evaluate(identity, "bee.diagnostics.read", "bee:diagnostics_files") == "allow")
        end)
        test.it("is counted by one policy, and by no caller without it", function()
            test.eq(table.concat(allowing("bee.diagnostics.count", "bee:diagnostics_files"), ","), "bee.apps.processes:failure_count," .. EVERYTHING)
            local answered = funcs.new():with_actor(security.new_actor("bee.test.writer"))
                :with_scope(scope({"bee.tests.diagnostics:caller_policy"})):call("bee.diagnostics:count", {})
            test.eq(assert(bounds.object(answered)).code, "DENIED")
        end)
        test.it("opens the store of raw causes from no other shipped policy", function()
            test.eq(table.concat(allowing("fs.get", "bee:diagnostics_files"), ","), "bee.diagnostics.security:ring," .. EVERYTHING)
            for _, id in ipairs(applications()) do
                local held, identity = running(id)
                test.is_false(held:evaluate(identity, "fs.get", "bee:diagnostics_files") == "allow", id .. " opens the folder")
            end
        end)
    end)

    test.describe("what reaches a raw cause another way", function()
        local actor = security.new_actor("bee.test.scan", {})
        local function allows(name: string, action: string, resource: string): boolean
            return security.new_scope({assert(security.policy(name))}):evaluate(actor, action, resource) == "allow"
        end
        test.it("lets no hook or peer directory policy open every database or follow every event", function()
            for _, name in ipairs({"bee.threads.hooks:execution_policy", "bee.threads.sessions.security:peer_directory_policy"}) do
                test.is_false(allows(name, "fs.get", "bee:diagnostics_files"), name .. " opens the ring")
                test.is_false(allows(name, "events.subscribe", "logs"), name .. " follows the log")
                test.is_false(allows(name, "events.send", "supervisor"), name .. " asks the supervisor")
                test.is_false(allows(name, "system.read", "supervisor"), name .. " reads the supervisor")
            end
            test.is_false(allows("bee.threads.sessions.security:peer_directory_policy", "db.get", "bee:db"))
        end)
        test.it("reads the supervisor's service errors only where services are managed or observed", function()
            test.eq(table.concat(allowing("system.read", "supervisor"), ","), table.concat({
                "bee.apps.processes:service_states",
                "bee.diagnostics.security:listener",
                "bee.gateway.security:supervisor_policy",
                "bee.hive.security:demand",
                "bee.hub.security:lifecycle_policy",
                "bee.placement.docker.security:environment_listener_policy",
                EVERYTHING,
            }, ","))
        end)
        test.it("gives no application, nor the grant to stop applications, the supervisor's service errors", function()
            for _, id in ipairs(applications()) do
                local held, identity = running(id)
                test.is_false(held:evaluate(identity, "system.read", "supervisor") == "allow", id .. " reads the supervisor")
            end
            local generated = assert(capabilities.realize("bee.test:owner", {capability = "desktop.application_stop",
                operation = "desktop.application_stop", resource = "applications", scope = {}}, "bee.test:stop", nil, "bee.test:app"))
            local data = assert(bounds.object(assert(bounds.object(generated.policy.data)).policy))
            test.is_nil((table.concat(assert(bounds.ids(data.resources)), ","):find("supervisor", 1, true)))
        end)
        test.it("opens the ring from no application's scope", function()
            local listed = applications()
            test.is_true(#listed >= 5)
            for _, id in ipairs(listed) do
                local held, identity = running(id)
                test.is_false(held:evaluate(identity, "fs.get", "bee:diagnostics_files") == "allow", id .. " opens the ring")
                test.is_false(held:evaluate(identity, "bee.diagnostics.read", "bee:diagnostics_files") == "allow", id .. " reads causes")
            end
        end)
    end)
end

return {run = test.run_cases(define_tests)}

-- SPDX-License-Identifier: MIT
-- The private state check answers Bee's own components, and its executor
-- serves it alone.
local test = require("test")
local funcs = require("funcs")
local security = require("security")
local registry = require("registry")
local bounds = require("bounds")

local FUNCTION = "bee.node:private_state"
local EXECUTOR = "bee.node:path_executor"

local function ask(scope: security.Scope): ({[string]: unknown}?, string?)
    local client = funcs.new():with_actor(security.new_actor("bee.test.app", {workspace_id = "workspace-1"})):with_scope(scope)
    local raw, call_error = client:call(FUNCTION, {paths = {"/"}, mode = "tree"})
    if call_error then return nil, tostring(call_error) end
    return bounds.object(raw), nil
end

local function installed_app(): security.Scope
    local scope = assert(security.named_scope("bee.node.security:application"))
    return scope:with(assert(security.policy("bee.tests.node:any_call_policy")))
end

local function define_tests()
    test.describe("the private state check", function()
        test.it("answers no installed app and no caller that may call every function", function()
            for _, scope in ipairs({installed_app(), security.new_scope({assert(security.policy("bee.tests.node:any_call_policy"))})}) do
                local reply = assert(ask(scope))
                test.eq(reply.ok, false)
                test.is_nil(reply.answers)
                test.contains(tostring(reply.error), "Bee's own")
                local actor = security.new_actor("bee.test.app")
                for _, action in ipairs({"exec.get", "exec.run", "bee.node.private_state.ask"}) do
                    test.neq(scope:evaluate(actor, action, action == "bee.node.private_state.ask" and FUNCTION or EXECUTOR), "allow", action)
                end
            end
        end)
        test.it("answers a component that holds the check", function()
            local reply = assert(ask(security.new_scope({assert(security.policy("bee.node.security:private_state_ask"))})))
            test.eq(reply.ok, true, tostring(reply.error))
        end)
        test.it("has the only policy that opens its path executor", function()
            local actor = security.new_actor("bee.node")
            local holders: {string} = {}
            for _, kind in ipairs({"security.policy", "security.policy.expr"}) do
                for _, entry in ipairs(assert(registry.find({[".kind"] = kind}))) do
                    local meta = bounds.object(entry.meta) or {}
                    local id = tostring(entry.id)
                    if meta.type ~= "test_support" and id:sub(1, 10) ~= "bee.tests." and id:sub(1, 6) ~= "wippy." then
                        local policy = assert(security.policy(id))
                        if policy:evaluate(actor, "exec.get", EXECUTOR) == "allow" then holders[#holders + 1] = id end
                    end
                end
            end
            test.eq(table.concat(holders, ","), "bee.node.security:private_state_policy")
        end)
    end)
end

return test.run_cases(define_tests)

-- MIT. What the composed Sessions owner reaches and who may call it.
local test = require("test")
local registry = require("registry")
local security = require("security")
local funcs = require("funcs")
local function define_tests()
    test.describe("Sessions composition", function()
        test.it("loads the trusted source identity provider for a caller without a session", function()
            local actor = assert(security.new_actor("fixture:source-caller", {workspace_id = string.rep("a", 32)}))
            local scope = assert(security.new_scope({assert(security.policy("bee.threads.sessions.security:source_identity_call_policy"))}))
            local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.threads.sessions.binding:source_identity", {})
            test.is_nil(err, tostring(err))
            local reply = raw :: {[string]: unknown}
            test.is_true(reply.ok == true)
            test.not_nil(reply.value)
        end)
        test.it("lets a window viewer restore a window and a window bridge create only window principals", function()
            local actor = security.new_actor("fixture:viewer", {})
            local viewer = security.new_scope({assert(security.policy("bee.harness.security:presentation_viewer_policy"))})
            test.eq(viewer:evaluate(actor, "funcs.call", "bee.harness.binding:present_restore"), "allow")
            test.is_false(viewer:evaluate(actor, "funcs.call", "bee.harness.service:restore") == "allow")
            local bridge = security.new_scope({assert(security.policy("bee.harness.security:presentation_bridge_policy"))})
            local window = "bee.application:" .. string.rep("a", 32) .. ":" .. string.rep("b", 64)
            test.eq(bridge:evaluate(actor, "security.actor.create", window), "allow")
            local launched = "bee.application:" .. string.rep("a", 32) .. ":01a10deb-dab3-71ae-8c77-b3e2007b7773"
            test.eq(bridge:evaluate(actor, "security.actor.create", launched), "allow")
            test.is_false(bridge:evaluate(actor, "security.actor.create", "bee.node:owner") == "allow")
            test.is_false(bridge:evaluate(actor, "security.actor.create", "bee.application:" .. string.rep("a", 32) .. ":short") == "allow")
        end)
        test.it("admits exact session operations and rejects namespaced impostors", function()
            local actor = security.new_actor("fixture:caller", {})
            local scope = security.new_scope({assert(security.policy("bee.security.gateway:gateway_tool_session_policy"))})
            test.eq(scope:evaluate(actor, "funcs.call", "bee.threads.sessions.binding:run"), "allow")
            test.eq(scope:evaluate(actor, "contract.open", "bee.threads.sessions:contract"), "allow")
            test.is_false(scope:evaluate(actor, "funcs.call", "bee.threads.sessions.binding:unadmitted") == "allow")
            test.is_false(scope:evaluate(actor, "contract.open", "bee.threads.sessions:unadmitted") == "allow")
            local probe = security.new_scope({assert(security.policy("bee.harness.security:carrier_environment_policy"))})
            test.eq(probe:evaluate(actor, "env.get", "bee.drivers.claude.env:executable"), "allow")
            test.eq(probe:evaluate(actor, "env.get", "bee.drivers.claude.env:config_home"), "allow")
            test.is_false(probe:evaluate(actor, "env.get", "bee.drivers.claude.env:api_key") == "allow")
            test.is_false(probe:evaluate(actor, "env.get", "bee.driver.claude.env:executable.extra") == "allow")
            test.eq(probe:evaluate(actor, "env.get", "bee.driver.gemini.env:executable"), "allow")
            test.is_false(probe:evaluate(actor, "env.get", "bee.driver.gemini.env:token") == "allow")
            test.is_false(probe:evaluate(actor, "env.get", "bee.driver.gemini.secrets:executable") == "allow")
        end)
        test.it("probes an agent's executable for a caller that holds only the session tools", function()
            local actor = assert(security.new_actor("fixture:mcp-subject", {}))
            local scope = security.new_scope({assert(security.policy("bee.security.gateway:gateway_tool_session_policy"))})
            local raw, err = funcs.new():with_actor(actor):with_scope(scope):call("bee.harness.binding:locate_probe",
                {binding_ref = "bee.drivers.claude.binding:binding", profile_id = "batch"})
            test.is_nil(err, tostring(err))
            local reply = raw :: {[string]: unknown}
            test.is_true(reply.ok == true and reply.located == true, tostring(reply.error))
            local result = reply.result :: {[string]: unknown}
            local executable = result.executable :: {[string]: unknown}
            test.is_true(executable.present == true and type(executable.version) == "string",
                "the probe ran the executable: " .. tostring(result.reason))
        end)
        test.it("grants store access to the owner operations that use it and to no caller", function()
            local store_policy = "bee.threads.security:store"
            local function has_policy(ref: string, policy_ref: string): boolean
                local entry = assert(registry.get(ref), ref)
                local security_data = entry.data and entry.data.security or entry.meta and entry.meta.security
                if type(security_data) ~= "table" then return false end
                local policies = (security_data :: {[string]: unknown}).policies
                if type(policies) ~= "table" then return false end
                for _, p in ipairs(policies :: {unknown}) do
                    if p == policy_ref then return true end
                end
                return false
            end
            for _, name in ipairs({"send", "open", "run", "await", "join", "get", "list", "history", "cancel", "close", "remove", "rename",
                "attach", "restore", "detach", "launch_prompt", "idle_check", "hook_boundary", "attention_count", "source_identity"}) do
                test.is_true(has_policy("bee.threads.sessions.binding:" .. name, store_policy), name .. " needs store")
            end
            test.is_false(has_policy("bee.threads.sessions.binding:catalog", store_policy), "the catalog reads no store")
            local actor = assert(security.new_actor("fixture:caller", {}))
            local gateway_scope = assert(security.new_scope({assert(security.policy("bee.security.gateway:gateway_tool_session_policy"))}))
            test.is_false(gateway_scope:evaluate(actor, "db.get", "bee:db") == "allow")
        end)
        test.it("gives each owner operation the authority it uses and no other", function()
            local home = string.rep("a", 32)
            local actor = assert(security.new_actor("fixture:caller", {workspace_id = home}))
            local STORE = {"bee.threads.sessions_owner *", "db.get bee:db"}
            local NODE = {"system.read node"}
            local PEER = {"funcs.call bee.hive.binding:call"}
            local CHOICES = {"registry.snapshot *", "registry.get bee.any:entry", "funcs.call bee.gov:driver_bindings"}
            local STOP = {"funcs.call bee.placement.native.binding:stop", "funcs.call bee.placement.native.binding:reconcile",
                "funcs.call bee.placement.docker.binding:stop", "funcs.call bee.placement.docker.binding:reconcile"}
            local ACTIVITY = {"funcs.call bee.placement.native.binding:activity", "funcs.call bee.placement.docker.binding:activity"}
            local OWNER = {"security.actor.create bee.application:" .. home .. ":window"}
            local FORGET = {"registry.find *", "funcs.call bee.approvals.binding:forget_session"}
            local TYPE = {"funcs.call bee.harness.binding:present_type", "funcs.call bee.harness.binding:present_restore"}
            local PRESENT = {"funcs.call bee.harness.binding:present"}
            local ASK = {"bee.approvals.request " .. home}
            local WAIT = {"events.subscribe bee.threads/thread"}
            local HOOK = {"funcs.call bee.threads.hooks:dispatch", "funcs.call bee.harness.permission.external.binding:answer_hook"}
            local groups = {store = STORE, node = NODE, peer = PEER, choices = CHOICES, stop = STOP, activity = ACTIVITY, owner = OWNER, forget = FORGET, type = TYPE,
                present = PRESENT, ask = ASK, wait = WAIT, hook = HOOK}
            local uses: {[string]: {string}} = {
                open = {"store", "node", "peer", "choices", "type", "present", "ask"},
                run = {"store", "node", "peer", "choices", "type", "present", "ask"},
                send = {"store", "node", "peer", "choices", "type"},
                await = {"store", "node", "peer", "choices", "owner", "stop", "forget", "wait"},
                join = {"store", "node", "peer", "wait"},
                get = {"store", "node", "peer", "choices", "owner", "stop", "forget"},
                list = {"store", "node", "peer", "choices"},
                history = {"store", "node", "peer"},
                rename = {"store", "node", "peer"},
                cancel = {"store", "node", "peer", "owner", "stop", "forget"},
                close = {"store", "node", "peer", "owner", "stop", "forget"},
                remove = {"store", "node", "peer", "owner", "stop", "forget"},
                attach = {"store", "node", "owner", "stop", "forget", "ask"},
                detach = {"store", "node", "owner", "stop", "forget"},
                restore = {"store"},
                launch_prompt = {"store", "node"},
                idle_check = {"store", "owner", "activity"},
                hook_boundary = {"store", "node", "type", "hook"},
                attention_count = {"store", "node", "choices"},
                source_identity = {"store"},
            }
            for name, used in pairs(uses) do
                local entry = assert(registry.get("bee.threads.sessions.binding:" .. name), name)
                local declared = (entry.data.security or entry.meta.security) :: {policies: {string}}
                local policies: {security.Policy} = {}
                for index, ref in ipairs(declared.policies) do policies[index] = assert(security.policy(ref)) end
                local scope = security.new_scope(policies)
                local held: {[string]: boolean} = {}
                for _, group in ipairs(used) do held[group] = true end
                for group, needs in pairs(groups) do
                    for _, need in ipairs(needs) do
                        local action, resource = need:match("^(%S+) (.+)$")
                        local allowed = scope:evaluate(actor, tostring(action), tostring(resource)) == "allow"
                        test.eq(allowed, held[group] == true, name .. ": " .. need)
                    end
                end
            end
        end)
        test.it("registers the real owner and catalog bindings", function()
            for _, ref in ipairs({"bee.threads.sessions.binding:owner_binding", "bee.threads.sessions.binding:catalog_binding"}) do
                local entry = assert(registry.get(ref))
                test.not_nil(entry.data.contracts[1].methods)
            end
        end)
    end)
end
return test.run_cases(define_tests)

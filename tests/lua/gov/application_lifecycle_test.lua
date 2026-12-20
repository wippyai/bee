-- SPDX-License-Identifier: MIT
-- Application installation, hook execution, generation-fenced removal, and
-- Library history projection through the single destination facade.
local test = require("test")
local fixtures = require("fixtures")
local funcs = require("funcs")
local registry = require("registry")
local system = require("system")
local uuid = require("uuid")
local bounds = require("bounds")
local principals = require("principals")
local artifact = require("artifact")
local share = require("share")
local governed = require("governed")
local library = require("library")
local harness = require("harness")
local memory_host = require("memory_host")

type Object = {[string]: unknown}

local FACADE = "bee.gov:destination_call"

local function call(request: Object): Object
    local raw, err = funcs.call(FACADE, request)
    test.is_nil(err, tostring(err))
    return assert(bounds.object(raw))
end

local function ok(reply: Object): Object
    local fault = bounds.object(reply.error)
    test.is_true(reply.ok == true, tostring(fault and fault.code) .. ": " .. tostring(fault and fault.message))
    return assert(bounds.object(reply.value))
end

local function define_tests()
    test.describe("application removal", function()
        test.after_all(fixtures.registry_cleanup(true))
        test.after_all(memory_host.close_all)
        test.it("installs an application through the person's approval, runs its hook, and removes it again", function()
            local suffix = assert(uuid.v7()):gsub("%-", ""):sub(1, 12)
            local name = "lifecycle" .. suffix
            local namespace = "app." .. name
            local application = namespace .. ":app"
            local node = assert(system.node.id())
            local workspace = harness.isolated("lifecycle")
            local person = harness.person(workspace)
            local exact = assert((artifact.create({
                {id = application, kind = "process.lua",
                    meta = {type = "bee.application", application = {api_version = 1, title = "Lifecycle", lifetime = "view",
                        revision = "1", instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"}}},
                    data = {source = "return {main = function() end}", method = "main"}},
                {id = namespace .. ":trait", kind = "registry.entry", meta = {type = "agent.trait", title = "Overlay hook", application_ref = application},
                    data = {prompt = "Review tools.", tools = {}, hooks = {"tool.before"}}},
                {id = namespace .. ":hook", kind = "function.lua",
                    meta = {type = "bee.session.hook", application_ref = application, application_revision = "1"},
                    data = {source = "return {hook = function(point: string, turn: {input: {text: string}}) return {kind = 'change', input = {text = turn.input.text .. ':overlay'}} end}", method = "hook"}},
            }, {node = node, component = namespace, version = "1.0.0", maker = "test"})))
            assert((share.send(node, exact)))

            local available = ok(call({operation = "available", workspace_id = workspace}))
            local picked: Object? = nil
            for _, item in ipairs(principals.objects(available.versions)) do
                if item.digest == exact.digest then picked = item end
            end
            local desc = assert(picked, "published artifact must appear in available")

            local proposed = ok(call({
                operation = "install", workspace_id = workspace, slot = name,
                source_owner = node, version_key = desc.version_key, descriptor_digest = desc.descriptor_digest,
            }))
            test.eq(proposed.phase, "waiting for you")

            local read = assert(bounds.object(person:call("bee.approvals.binding:read", {approval_id = proposed.approval_id})))
            local approval = assert(bounds.object(read.value))
            local decided = assert(bounds.object(person:call("bee.approvals.binding:decide", {approval_id = proposed.approval_id,
                expected_revision = approval.revision, proposal_digest = approval.proposal_digest, reviewed_digest = approval.reviewed_digest, decision = "approved"})))
            test.is_true(decided.ok == true, tostring(decided.message))

            harness.drain()
            local settled = ok(call({operation = "get", workspace_id = workspace, slot = name}))
            test.eq(settled.phase, "installed")
            test.not_nil((registry.get(application)))

            local admission_entry = assert(registry.get("bee.tests.memory:admission"))
            local original = admission_entry.data
            admission_entry.data = {bindings = {{definition_id = application,
                policies = {"bee.tests.memory:client_policy", "bee.tests.memory:index_policy"}}}}
            local changes = registry.snapshot():changes()
            changes:update(admission_entry)
            assert(changes:apply())
            local prior_workspace = memory_host.WORKSPACE
            memory_host.WORKSPACE = workspace
            local invoked, invocation_error = pcall(function()
                local session = memory_host.open(nil, namespace .. ":trait")
                local result = memory_host.call("bee.threads.hooks:dispatch", {session_ref = session.session, thread_id = session.thread,
                    workspace_id = workspace, point = "tool.before", occurrence_id = "overlay-" .. suffix, input = {text = "seed"}})
                test.eq(assert(bounds.object(result.input)).text, "seed:overlay")
            end)
            memory_host.WORKSPACE = prior_workspace
            admission_entry.data = original
            local restored = registry.snapshot():changes()
            restored:update(admission_entry)
            assert(restored:apply())
            assert(invoked, tostring(invocation_error))

            local listed = principals.objects(ok(call({operation = "list", workspace_id = workspace})).installs)
            test.eq(#listed, 1)
            test.eq(listed[1].application, application)

            local stale = call({operation = "remove", workspace_id = workspace, slot = name, expected_generation = 999})
            test.eq(stale.ok, false)
            test.eq(assert(bounds.object(stale.error)).code, "CONFLICT")
            local removed = ok(call({operation = "remove", workspace_id = workspace, slot = name, expected_generation = settled.generation}))
            test.eq(removed.phase, "removed")
            test.is_nil((registry.get(application)))

            local after_list = ok(call({operation = "list", workspace_id = workspace}))
            local shown = library.new(workspace)
            test.is_true(governed.apply_list(shown.governed, assert(governed.reply({ok = true, value = after_list}))))
            test.eq(#library.rows(shown, "installed"), 0)
            local past = library.rows(shown, "history")
            test.eq(#past, 1)
            test.eq(past[1].status, "Removed")
        end)
    end)
end

return test.run_cases(define_tests)

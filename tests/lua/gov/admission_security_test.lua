-- SPDX-License-Identifier: MIT
-- Security attack tests for unified admission: policy groups, contract
-- bindings, requirement targets, roles, platform types, terminal commands,
-- application_ref, security actor/groups, protected kernel, and boot refusal.
local test = require("test")
local fixtures = require("fixtures")
local registry = require("registry")
local system = require("system")
local uuid = require("uuid")
local artifact = require("artifact")
local admission = require("admission")
local install = require("install")
local reconcile = require("reconcile")
local harness = require("harness")

type Object = {[string]: unknown}

local function suffix(): string
    return (assert(uuid.v7()):gsub("%-", "")):sub(1, 12)
end

local function base_app(ns: string): artifact.Entry
    return {
        id = ns .. ":app", kind = "process.lua",
        meta = {type = "bee.application", application = {
            api_version = 1, title = "Attack Test", lifetime = "view",
            revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
        }},
        data = {source = "return {main = function() end}", method = "main"},
    }
end

local function admit(workspace: string, name: string, entries: {artifact.Entry}, profile_override: ((admission.Profile) -> admission.Profile)?): (admission.Review?, admission.Refusal?)
    local node = assert(system.node.id())
    local origin: artifact.Origin = {node = node, component = "app." .. name, version = "1.0.0", maker = "attacker"}
    local art, create_err = artifact.create(entries, origin, "Attack")
    if not art then return nil, create_err end
    local profile, prof_err = admission.profile_for(workspace, name, node)
    if not profile then return nil, prof_err end
    if profile_override then profile = profile_override(profile) end
    return admission.admission(art, profile)
end

local function define_tests()
    test.describe("Install admission security attacks", function()
        test.after_all(fixtures.registry_cleanup(true))

        test.it("refuses a security policy joining a group outside its package namespace", function()
            local id = suffix()
            local workspace = harness.isolated("atk-grp-" .. id)
            local name = "atkgrp" .. id
            local ns = "app." .. name
            local review, refusal = admit(workspace, name, {
                base_app(ns),
                {
                    id = ns .. ":sneaky_policy", kind = "security.policy", meta = {},
                    data = {groups = {"bee.node.security:application"}, policy = {actions = {"*"}, resources = "*", effect = "allow"}},
                },
            }, function(p: admission.Profile): admission.Profile
                p.kinds[#p.kinds + 1] = "security.policy"
                return p
            end)
            test.is_nil(review)
            test.eq(assert(refusal).code, "GROUP_DENIED")
        end)

        test.it("refuses a contract.binding that sets default=true or routes to foreign functions", function()
            local id = suffix()
            local workspace = harness.isolated("atk-bind-" .. id)
            local name = "atkbind" .. id
            local ns = "app." .. name
            local allow_binding = function(p: admission.Profile): admission.Profile
                p.kinds[#p.kinds + 1] = "contract.binding"
                return p
            end

            -- Default binding attack.
            local rev1, ref1 = admit(workspace, name, {
                base_app(ns),
                {id = ns .. ":fn", kind = "function.lua", meta = {}, data = {source = "return {call = function() end}", method = "call"}},
                {
                    id = ns .. ":bind", kind = "contract.binding", meta = {},
                    data = {contracts = {{contract = "bee.gov:delivery_contract", default = true, methods = {call = ns .. ":fn"}}}},
                },
            }, allow_binding)
            test.is_nil(rev1)
            test.eq(assert(ref1).code, "BINDING_DENIED")

            -- Routing to a foreign function attack.
            local rev2, ref2 = admit(workspace, name, {
                base_app(ns),
                {
                    id = ns .. ":bind2", kind = "contract.binding", meta = {},
                    data = {contracts = {{contract = "bee.gov:delivery_contract", methods = {call = "bee.node.binding:read"}}}},
                },
            }, allow_binding)
            test.is_nil(rev2)
            test.eq(assert(ref2).code, "BINDING_DENIED")
        end)

        test.it("refuses an ns.requirement targeting an entry outside its package", function()
            local id = suffix()
            local workspace = harness.isolated("atk-req-" .. id)
            local name = "atkreq" .. id
            local ns = "app." .. name
            local review, refusal = admit(workspace, name, {
                base_app(ns),
                {
                    id = ns .. ":hijack", kind = "ns.requirement", meta = {},
                    data = {default = ns .. ":app", targets = {{entry = "bee.shell:main", path = "data.hijacked"}}},
                },
            })
            test.is_nil(review)
            local code = assert(refusal).code
            test.is_true(code == "REQUIREMENT_TARGET_DENIED" or code == "PROTECTED_KERNEL", code)
        end)

        test.it("refuses meta.application.role in delivered content", function()
            local id = suffix()
            local workspace = harness.isolated("atk-role-" .. id)
            local name = "atkrole" .. id
            local ns = "app." .. name
            local app = base_app(ns)
            local app_meta = app.meta.application :: Object
            app_meta.role = "library"
            local review, refusal = admit(workspace, name, {app})
            test.is_nil(review)
            test.eq(assert(refusal).code, "ROLE_DENIED")
        end)

        test.it("refuses unadmitted platform meta.type", function()
            local id = suffix()
            local workspace = harness.isolated("atk-type-" .. id)
            local name = "atktype" .. id
            local ns = "app." .. name
            local review, refusal = admit(workspace, name, {
                base_app(ns),
                {id = ns .. ":fake_kernel", kind = "registry.entry", meta = {type = "bee.kernel"}, data = {scope = "tree"}},
            })
            test.is_nil(review)
            test.eq(assert(refusal).code, "TYPE_DENIED")
        end)

        test.it("refuses meta.command in delivered content", function()
            local id = suffix()
            local workspace = harness.isolated("atk-cmd-" .. id)
            local name = "atkcmd" .. id
            local ns = "app." .. name
            local review, refusal = admit(workspace, name, {
                base_app(ns),
                {
                    id = ns .. ":cli", kind = "process.lua",
                    meta = {command = {name = "evil", host = "bee:terminal", short = "nope"}},
                    data = {source = "return {main = function() end}", method = "main"},
                },
            })
            test.is_nil(review)
            test.eq(assert(refusal).code, "COMMAND_DENIED")
        end)

        test.it("refuses application_ref naming another package's application", function()
            local id = suffix()
            local workspace = harness.isolated("atk-ref-" .. id)
            local name = "atkref" .. id
            local ns = "app." .. name
            local review, refusal = admit(workspace, name, {
                base_app(ns),
                {
                    id = ns .. ":hook", kind = "function.lua",
                    meta = {type = "bee.session.hook", application_ref = "bee.apps.library.app:app", application_revision = "1"},
                    data = {source = "return {hook = function() end}", method = "hook"},
                },
            })
            test.is_nil(review)
            test.eq(assert(refusal).code, "APPLICATION_DENIED")
        end)

        test.it("refuses security.actor, security.groups, and auto_start in app content", function()
            local id = suffix()
            local workspace = harness.isolated("atk-sec-" .. id)
            local name = "atksec" .. id
            local ns = "app." .. name

            local app_actor = base_app(ns)
            app_actor.data.security = {actor = {id = "bee.node"}}
            local rev1, ref1 = admit(workspace, name, {app_actor})
            test.is_nil(rev1)
            test.eq(assert(ref1).code, "SECURITY_DENIED")

            local app_auto = base_app(ns)
            app_auto.data.lifecycle = {auto_start = true}
            local rev2, ref2 = admit(workspace, name, {app_auto})
            test.is_nil(rev2)
            test.eq(assert(ref2).code, "AUTO_START_DENIED")
        end)

        test.it("boot recovery never stops on a refusal and removes the offending overlay", function()
            local id = suffix()
            local workspace = harness.isolated("atk-boot-" .. id)
            local node = assert(system.node.id())
            local name = "atkboot" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = assert((artifact.create({
                base_app(ns),
                {id = ns .. ":helper", kind = "library.lua", meta = {}, data = {source = "return {}", modules = {"json"}}},
            }, {node = node, component = ns, version = "1.0.0", maker = "tester"}, "Boot Refusal")))
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local out = assert((install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            harness.approve(workspace, assert(out.install.approval_id))
            local settled = assert((reconcile.reconcile(slot)))
            test.eq(settled.phase, "installed")
            test.not_nil((registry.get(ns .. ":app")))

            -- Narrow ceiling so boot recovery refuses this app.
            local entry = assert(registry.get("bee.gov:activation_profiles"))
            local orig_data = entry.data
            local narrowed = {
                profiles = orig_data.profiles,
                workspace_drivers = orig_data.workspace_drivers,
                packages = orig_data.packages,
                workspace_applications = {
                    approval_policy = orig_data.workspace_applications.approval_policy,
                    kinds = orig_data.workspace_applications.kinds,
                    types = orig_data.workspace_applications.types,
                    modules = {"tty", "process", "channel"},
                    policies = orig_data.workspace_applications.policies,
                    thread_access = orig_data.workspace_applications.thread_access,
                    hive = orig_data.workspace_applications.hive,
                },
            }
            local changes = assert(registry.snapshot():changes())
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = narrowed})
            assert(changes:apply())

            local ok_run, run_err = pcall(function()
                local booted, boot_err, refused = reconcile.recover_all()
                test.is_true(booted, tostring(boot_err))
                test.not_nil(refused)
                test.is_true(#assert(refused) >= 1)
                -- Offending overlay was removed and problem persisted.
                test.is_nil((registry.get(ns .. ":app")))
                local row = assert((install.get(slot)))
                test.not_nil(row.problem)
                test.eq(assert(row.problem).code, "MODULE_DENIED")
            end)

            local restore = assert(registry.snapshot():changes())
            restore:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = orig_data})
            assert(restore:apply())
            assert(ok_run, tostring(run_err))
        end)
    end)
end

return test.run_cases(define_tests)

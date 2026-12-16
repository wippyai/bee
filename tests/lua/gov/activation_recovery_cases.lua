-- MIT. Focused activation owner test cases.
local test = require("test")
local artifact = require("artifact")
local preflight = require("preflight")
local plan_store = require("plan_store")
local activation_store = require("activation_store")
local owner = require("activation_owner")
local support = require("support")
local SHA = support.SHA
local SHA_B = support.SHA_B
local expect_code = support.expect_code
local ok = support.ok
local migration_effect = support.migration_effect
local selected_plan = support.selected_plan
local shifting_resolver = support.shifting_resolver
local resolver = support.resolver
local approvals = support.approvals
local sql = require("sql")
local uninstall = require("activation_uninstall")
local lossy_approvals = support.lossy_approvals
local entry_measure = require("entry_measure")
local function recovery_tests()
    test.describe("Destination activation recovery", function()
        test.it("reconciles lost consume and apply replies without following a newer plan", function()
            local plans, plan_error = plan_store.open("bee:db", "node-owner", "workspace-crash")
            if not plans then error(tostring(plan_error)) end
            local activations, activation_error = activation_store.open("bee:db", "node-owner", "workspace-crash")
            if not activations then error(tostring(activation_error)) end
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local applied = false
            local first_apply = true
            local fail_restore = false
            local config: owner.Config = {plans = plans, activations = activations, resolver = resolver(entry),
                approvals = lossy_approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?) return applied, nil end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    if fail_restore then return nil, "overlay restore failed" end
                    applied = true
                    if first_apply then first_apply = false; return nil, "overlay reply was lost" end
                    return {changed = false}, nil
                end}
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a",
                version = "v1", intent_id = "intent-crash", receipt_key = "activation-crash"}))
            test.eq(ok(owner.step(config, "intent-crash", "activation-crash")).phase, "consuming")
            expect_code(owner.step(config, "intent-crash", "activation-crash"), "UNAVAILABLE")
            local v2 = assert(artifact.create({{id = "demo:run", kind = "function.lua", data = {source = "return 'v2'"}}}))
            selected_plan(plans, "v2", {bytes = v2.bytes, digest = v2.digest})
            test.eq(ok(owner.step(config, "intent-crash", "activation-crash")).phase, "authorized")
            test.eq(ok(owner.recover(config, "activation-crash")).phase, "applying")
            local uncertain = owner.recover(config, "activation-crash")
            expect_code(uncertain, "UNCERTAIN")
            local settled = ok(owner.recover(config, "activation-crash"))
            test.eq(settled.outcome, "applied")
            test.eq(settled.version, "v1")
            applied = false
            local restored = ok(owner.recover(config, "activation-crash"))
            test.is_true(restored.recovered == true)
            test.is_true(applied)
            applied, fail_restore = false, true
            expect_code(owner.recover(config, "activation-crash"), "UNCERTAIN")
            fail_restore = false
            local recovered_again = ok(owner.recover(config, "activation-crash"))
            test.eq(recovered_again.outcome, "applied")
            test.is_true(applied)
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

        test.it("settles an in-flight effect before authorizing v2 and fences historical v1 recovery", function()
            local plans, plan_error = plan_store.open("bee:db", "node-owner", "workspace-version-fence")
            if not plans then error(tostring(plan_error)) end
            local activations, activation_error = activation_store.open("bee:db", "node-owner", "workspace-version-fence")
            if not activations then error(tostring(activation_error)) end
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'stable'"}}
            local exact = assert(artifact.create({entry}))
            local applied = false
            local apply_count = 0
            local config: owner.Config = {plans = plans, activations = activations, resolver = resolver(entry),
                approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?) return applied, nil end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    applied, apply_count = true, apply_count + 1
                    return {changed = true}, nil
                end}

            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a",
                version = "v1", intent_id = "intent-fenced-v1", receipt_key = "fenced-v1"}))
            test.eq(ok(owner.step(config, "intent-fenced-v1", "fenced-v1")).phase, "consuming")
            test.eq(ok(owner.step(config, "intent-fenced-v1", "fenced-v1")).phase, "authorized")
            test.eq(ok(owner.step(config, "intent-fenced-v1", "fenced-v1")).phase, "applying")

            selected_plan(plans, "v2", {bytes = exact.bytes, digest = exact.digest})
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a",
                version = "v2", intent_id = "intent-fenced-v2", receipt_key = "fenced-v2"}))
            test.eq(ok(owner.step(config, "intent-fenced-v2", "fenced-v2")).phase, "consuming")
            local overlap = owner.step(config, "intent-fenced-v2", "fenced-v2")
            expect_code(overlap, "CONFLICT")
            test.eq(ok(owner.desired(config)).intent_id, "intent-fenced-v1")

            test.eq(ok(owner.step(config, "intent-fenced-v1", "fenced-v1")).outcome, "applied")
            test.eq(apply_count, 1)
            applied = false
            test.eq(ok(owner.step(config, "intent-fenced-v2", "fenced-v2")).phase, "authorized")
            test.eq(ok(owner.step(config, "intent-fenced-v2", "fenced-v2")).phase, "applying")
            test.eq(ok(owner.step(config, "intent-fenced-v2", "fenced-v2")).outcome, "applied")
            test.eq(apply_count, 2)

            applied = false
            local historical = owner.step(config, "intent-fenced-v1", "fenced-v1")
            expect_code(historical, "CONFLICT")
            test.is_false(applied)
            test.eq(apply_count, 2)
            test.eq(ok(owner.desired(config)).intent_id, "intent-fenced-v2")
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

        test.it("refuses an authorized apply when the composed base changed under review", function()
            local plans, plan_error = plan_store.open("bee:db", "node-owner", "workspace-composed-refusal")
            if not plans then error(tostring(plan_error)) end
            local activations, activation_error = activation_store.open("bee:db", "node-owner", "workspace-composed-refusal")
            if not activations then error(tostring(activation_error)) end
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local world: {revision: integer, digest: string} = {revision = 4, digest = SHA}
            local applied = false
            local apply_count = 0
            local config: owner.Config = {plans = plans, activations = activations,
                resolver = shifting_resolver(entry, world),
                approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?) return applied, nil end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    applied, apply_count = true, apply_count + 1
                    return {changed = true}, nil
                end}
            local prepared = owner.prepare(config, {source_node = "source-a", source_workspace = "app-a",
                version = "v1", intent_id = "intent-composed", receipt_key = "composed-v1"})
            test.eq(ok(prepared).phase, "approval_bound")
            test.eq(ok(owner.step(config, "intent-composed", "composed-v1")).phase, "consuming")
            test.eq(ok(owner.step(config, "intent-composed", "composed-v1")).phase, "authorized")
            world.revision, world.digest = 5, SHA_B
            local refused = owner.step(config, "intent-composed", "composed-v1")
            expect_code(refused, "CONFLICT")
            test.is_true(tostring(refused.message):find("composed registry base", 1, true) ~= nil)
            test.is_false(applied)
            test.eq(apply_count, 0)
            world.revision, world.digest = 4, SHA
            test.eq(ok(owner.step(config, "intent-composed", "composed-v1")).phase, "applying")
            test.eq(ok(owner.step(config, "intent-composed", "composed-v1")).outcome, "applied")
            test.eq(apply_count, 1)
            local again = ok(owner.step(config, "intent-composed", "composed-v1"))
            test.eq(again.outcome, "applied")
            test.eq(apply_count, 1)
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

        test.it("refuses success when the approved overlay effect cannot be observed", function()
            local plans = assert(plan_store.open("bee:db", "node-owner", "workspace-unobserved-effect"))
            local activations = assert(activation_store.open("bee:db", "node-owner", "workspace-unobserved-effect"))
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local applications = 0
            local observations = 0
            local config: owner.Config = {plans = plans, activations = activations, resolver = resolver(entry),
                approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?)
                    observations = observations + 1
                    return false, nil
                end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    applications = applications + 1
                    return {changed = true}, nil
                end}
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a", version = "v1",
                intent_id = "intent-unobserved", receipt_key = "unobserved"}))
            local result = owner.advance(config, "intent-unobserved", "unobserved")
            expect_code(result, "UNCERTAIN")
            test.eq(applications, 1)
            test.eq(observations, 2)
            test.eq(ok(activation_store.get(activations, "intent-unobserved")).outcome, "uncertain")
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

        test.it("leaves an apply uncertain when the base digest changes without advancing its revision", function()
            local plans, plan_error = plan_store.open("bee:db", "node-owner", "workspace-composed-apply")
            if not plans then error(tostring(plan_error)) end
            local activations, activation_error = activation_store.open("bee:db", "node-owner", "workspace-composed-apply")
            if not activations then error(tostring(activation_error)) end
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local world: {revision: integer, digest: string} = {revision = 4, digest = SHA}
            local applied = false
            local apply_count = 0
            local config: owner.Config = {plans = plans, activations = activations,
                resolver = shifting_resolver(entry, world),
                approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?) return applied, nil end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    applied, apply_count = true, apply_count + 1
                    world.digest = SHA_B
                    return {changed = true}, nil
                end}
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a",
                version = "v1", intent_id = "intent-composed-apply", receipt_key = "composed-apply-v1"}))
            test.eq(ok(owner.step(config, "intent-composed-apply", "composed-apply-v1")).phase, "consuming")
            test.eq(ok(owner.step(config, "intent-composed-apply", "composed-apply-v1")).phase, "authorized")
            test.eq(ok(owner.step(config, "intent-composed-apply", "composed-apply-v1")).phase, "applying")
            local outcome = owner.step(config, "intent-composed-apply", "composed-apply-v1")
            expect_code(outcome, "UNCERTAIN")
            test.is_true(tostring(outcome.message):find("composed registry base", 1, true) ~= nil)
            test.is_true(applied)
            test.eq(apply_count, 1)
            local later = owner.recover(config, "composed-apply-v1")
            expect_code(later, "CONFLICT")
            test.is_true(tostring(later.message):find("composed registry base", 1, true) ~= nil)
            test.eq(apply_count, 1)
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

        test.it("reconciles an interrupted apply after a restart without duplicating it", function()
            local plans, plan_error = plan_store.open("bee:db", "node-owner", "workspace-composed-restart")
            if not plans then error(tostring(plan_error)) end
            local activations, activation_error = activation_store.open("bee:db", "node-owner", "workspace-composed-restart")
            if not activations then error(tostring(activation_error)) end
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local world: {revision: integer, digest: string} = {revision = 4, digest = SHA}
            local applied = false
            local apply_count = 0
            local function config_with(plan_handle: plan_store.Store, activation_handle: activation_store.Store): owner.Config
                return {plans = plan_handle, activations = activation_handle,
                    resolver = shifting_resolver(entry, world),
                    approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                    overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                    matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?) return applied, nil end,
                    apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                        applied, apply_count = true, apply_count + 1
                        return {changed = true}, nil
                    end}
            end
            ok(owner.prepare(config_with(plans, activations), {source_node = "source-a",
                source_workspace = "app-a", version = "v1", intent_id = "intent-composed-restart",
                receipt_key = "composed-restart-v1"}))
            test.eq(ok(owner.step(config_with(plans, activations), "intent-composed-restart", "composed-restart-v1")).phase, "consuming")
            test.eq(ok(owner.step(config_with(plans, activations), "intent-composed-restart", "composed-restart-v1")).phase, "authorized")
            test.eq(ok(owner.step(config_with(plans, activations), "intent-composed-restart", "composed-restart-v1")).phase, "applying")
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
            local reopened_plans, reopen_error = plan_store.open("bee:db", "node-owner", "workspace-composed-restart")
            if not reopened_plans then error(tostring(reopen_error)) end
            local reopened_activations, reopen_activation_error = activation_store.open("bee:db", "node-owner", "workspace-composed-restart")
            if not reopened_activations then error(tostring(reopen_activation_error)) end
            local settled = ok(owner.recover(config_with(reopened_plans, reopened_activations), "composed-restart-v1"))
            test.eq(settled.outcome, "applied")
            test.eq(apply_count, 1)
            assert(activation_store.close(reopened_activations))
            assert(plan_store.close(reopened_plans))
            local again_plans = assert(plan_store.open("bee:db", "node-owner", "workspace-composed-restart"))
            local again_activations = assert(activation_store.open("bee:db", "node-owner", "workspace-composed-restart"))
            local replayed = ok(owner.recover(config_with(again_plans, again_activations), "composed-restart-v1"))
            test.eq(replayed.outcome, "applied")
            test.eq(apply_count, 1)
            world.revision, world.digest = 5, SHA_B
            local preserved = ok(owner.recover(config_with(again_plans, again_activations), "composed-restart-v1"))
            test.eq(preserved.outcome, "applied")
            test.eq(apply_count, 1)
            applied = false
            local restored = ok(owner.recover(config_with(again_plans, again_activations), "composed-restart-v1"))
            test.eq(restored.outcome, "applied")
            test.is_true(restored.recovered == true)
            test.eq(apply_count, 2)
            applied = false
            world.blocked = true
            local blocked = ok(owner.recover(config_with(again_plans, again_activations), "composed-restart-v1"))
            test.eq(blocked.outcome, "blocked")
            test.contains(tostring(blocked.diagnostics), "destination preflight is not ready")
            test.eq(apply_count, 2)
            assert(activation_store.close(again_activations))
            assert(plan_store.close(again_plans))
        end)

        test.it("blocks an applied overlay the host rules reject and keeps an unobservable overlay unavailable", function()
            local plans = assert(plan_store.open("bee:db", "node-owner", "workspace-stale-rules"))
            local activations = assert(activation_store.open("bee:db", "node-owner", "workspace-stale-rules"))
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local applied = false
            local observation: string? = nil
            local applications = 0
            local config: owner.Config = {plans = plans, activations = activations, resolver = resolver(entry),
                approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?)
                    if observation == "refused" then return nil, "artifact breaks a host rule", true end
                    if observation == "unavailable" then return nil, "registry is unavailable" end
                    return applied, nil
                end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    applied, applications = true, applications + 1
                    return {changed = true}, nil
                end}
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a", version = "v1",
                intent_id = "intent-stale-rules", receipt_key = "stale-rules"}))
            test.eq(ok(owner.step(config, "intent-stale-rules", "stale-rules")).phase, "consuming")
            test.eq(ok(owner.step(config, "intent-stale-rules", "stale-rules")).phase, "authorized")
            test.eq(ok(owner.step(config, "intent-stale-rules", "stale-rules")).phase, "applying")
            observation = "refused"
            local applying = owner.step(config, "intent-stale-rules", "stale-rules")
            expect_code(applying, "CONFLICT")
            test.eq(applying.message, "artifact breaks a host rule")
            observation = "unavailable"
            expect_code(owner.step(config, "intent-stale-rules", "stale-rules"), "UNAVAILABLE")
            observation = nil
            test.eq(ok(owner.step(config, "intent-stale-rules", "stale-rules")).outcome, "applied")
            test.eq(applications, 1)
            applied, observation = false, "unavailable"
            expect_code(owner.recover(config, "stale-rules"), "UNAVAILABLE")
            test.eq(ok(activation_store.get(activations, "intent-stale-rules")).outcome, "applied")
            observation = "refused"
            local blocked = owner.recover(config, "stale-rules")
            test.is_true(blocked.ok == true and blocked.replayed ~= true, tostring(blocked.message))
            local recorded = ok(activation_store.get(activations, "intent-stale-rules"))
            test.eq(recorded.phase, "settled")
            test.eq(recorded.outcome, "blocked")
            test.eq(recorded.diagnostics, "artifact breaks a host rule")
            test.eq(recorded.observed_outcome, "blocked")
            local again = owner.recover(config, "stale-rules")
            test.is_true(again.ok == true and again.replayed == true)
            test.eq(applications, 1)
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

        test.it("leaves out, at the next start, an installed app whose stored artifact declares a host-only type, naming it, while another app restores", function()
            local function installed(workspace: string, entries: {{[string]: unknown}}): (owner.Config, {[string]: boolean})
                local plans = assert(plan_store.open("bee:db", "node-owner", workspace))
                local activations = assert(activation_store.open("bee:db", "node-owner", workspace))
                local exact = assert(artifact.create({entries[1]}))
                selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
                local state = {applied = false, restored = false}
                local config: owner.Config = {plans = plans, activations = activations, resolver = resolver(entries[1]),
                    approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                    overlay_owner = "bee.gov:" .. workspace, approval_policy = "local-install", migrations = migration_effect(),
                    matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?)
                        return state.applied, nil
                    end,
                    apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                        state.applied, state.restored = true, true
                        return {changed = true}, nil
                    end}
                ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a", version = "v1",
                    intent_id = "intent-" .. workspace, receipt_key = workspace}))
                for _ = 1, 4 do owner.step(config, "intent-" .. workspace, workspace) end
                test.eq(ok(activation_store.get(activations, "intent-" .. workspace)).outcome, "applied")
                -- The previous release stored this generation's artifact, host-only types included.
                local stored = assert(artifact.encode(entries))
                local db = assert(sql.get("bee:db"))
                assert(db:execute("UPDATE bee_governance_activation_intents SET artifact_bytes = ?, artifact_digest = ? WHERE workspace_id = ? AND intent_id = ?",
                    {stored, assert(artifact.digest(stored)), workspace, "intent-" .. workspace}))
                db:release()
                -- The next start measures every stored entry under the host's rules.
                local base = config.resolver
                config.resolver = {resolve = function(_self: owner.Resolver, plan: unknown): (preflight.Candidate?, preflight.Context?, string?, boolean?)
                    local candidate, measured_context, problem, rejected = base:resolve(plan)
                    if not candidate or not measured_context then return candidate, measured_context, problem, rejected end
                    local context: preflight.Context = measured_context
                    local measured: {preflight.Entry} = {}
                    for _, entry in ipairs(entries) do
                        measured[#measured + 1] = assert(entry_measure.entry(entry, "demo/app"))
                        context.kinds[tostring(entry.kind)] = true
                    end
                    candidate.entries = measured
                    context.types = {["bee.application"] = true}
                    return candidate, context, problem, rejected
                end}
                state.applied, state.restored = false, false
                return config, state
            end
            local run = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local application = {id = "demo:app", kind = "process.lua", meta = {type = "bee.application",
                application = {title = "Route App", revision = "1", menus = {"bee.shell:apps_menu"}}},
                data = {source = "return {main = function() end}", method = "main"}}
            local route = {id = "demo:route", kind = "registry.entry", meta = {type = "bee.hive.route"}, data = {prefix = "node", name = "demo"}}
            local routed, routed_state = installed("workspace-host-route", {run, application, route})
            local clean, clean_state = installed("workspace-host-clean", {run})
            local left_out = ok(owner.recover(routed, "boot-route"))
            test.eq(left_out.outcome, "blocked")
            test.contains(tostring(left_out.diagnostics), "TYPE_DENIED")
            test.contains(tostring(left_out.diagnostics), "demo:route: declares bee.hive.route")
            test.is_false(routed_state.restored)
            test.is_true(ok(owner.recover(clean, "boot-clean")).recovered == true)
            test.is_true(clean_state.restored)
            local emptied = false
            local removed = ok(uninstall.uninstall({activations = routed.activations, overlay_owner = routed.overlay_owner, actor_id = "person-1",
                clear = function(): ({[string]: unknown}?, string?) emptied = true; return {changed = true}, nil end,
                cleared = function(): (boolean?, string?) return emptied, nil end}, "remove-route"))
            test.eq(removed.intent_id, "intent-workspace-host-route")
            test.eq(activation_store.desired(routed.activations, routed.overlay_owner).code, "NOT_FOUND")
            -- A start that cannot read the package leaves the app out, still installed, for a later start.
            local offline, offline_state = installed("workspace-host-offline", {run})
            offline.resolver = {resolve = function(_self: owner.Resolver, _plan: unknown): (preflight.Candidate?, preflight.Context?, string?, boolean?)
                return nil, nil, "the package is not cached and Hub is unreachable", nil
            end}
            expect_code(owner.recover(offline, "boot-offline"), "BLOCKED")
            test.is_false(offline_state.restored)
            test.eq(ok(activation_store.get(offline.activations, "intent-workspace-host-offline")).outcome, "applied")
        end)

        test.it("measures an installed app again at the next start, restoring what host policy admits and leaving out, with the reason, what it denies", function()
            local function installed(workspace: string, module: string, admitted: {[string]: boolean}): (owner.Config, {[string]: boolean})
                local plans = assert(plan_store.open("bee:db", "node-owner", workspace))
                local activations = assert(activation_store.open("bee:db", "node-owner", workspace))
                local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'", modules = {module}}}
                local exact = assert(artifact.create({entry}))
                selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
                local state = {applied = false, restored = false, honest = false}
                local measured = resolver(entry)
                local config: owner.Config = {plans = plans, activations = activations,
                    resolver = {resolve = function(_self: owner.Resolver, plan: unknown): (preflight.Candidate?, preflight.Context?, string?, boolean?)
                        local candidate, context, problem, rejected = measured:resolve(plan)
                        -- The earlier release measured no modules; this one reads them from the entry's data.
                        if not candidate or not context or not state.honest then return candidate, context, problem, rejected end
                        candidate.entries[1].modules = {module}
                        local honest: preflight.Context = context
                        honest.modules = admitted
                        return candidate, honest, problem, rejected
                    end},
                    approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                    overlay_owner = "bee.gov:" .. workspace, approval_policy = "local-install", migrations = migration_effect(),
                    matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?)
                        return state.applied, nil
                    end,
                    apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                        state.applied, state.restored = true, true
                        return {changed = true}, nil
                    end}
                ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a", version = "v1",
                    intent_id = "intent-" .. workspace, receipt_key = workspace}))
                for _ = 1, 4 do owner.step(config, "intent-" .. workspace, workspace) end
                test.eq(ok(activation_store.get(activations, "intent-" .. workspace)).outcome, "applied")
                state.applied, state.restored, state.honest = false, false, true
                return config, state
            end
            local allowed, allowed_state = installed("workspace-remeasure-sql", "sql", {sql = true})
            test.is_true(ok(owner.recover(allowed, "boot-sql")).recovered == true)
            test.is_true(allowed_state.restored)
            local hidden, hidden_state = installed("workspace-remeasure-exec", "exec", {sql = true})
            local left_out = ok(owner.recover(hidden, "boot-exec"))
            test.eq(left_out.outcome, "blocked")
            test.contains(tostring(left_out.diagnostics), "unadmitted runtime module exec")
            test.is_false(hidden_state.restored)
            test.is_true(ok(owner.recover(hidden, "boot-exec")).outcome == "blocked")
            test.is_false(hidden_state.restored)
            -- Stored bytes that differ from their digest stay out.
            local db = assert(sql.get("bee:db"))
            assert(db:execute("UPDATE bee_governance_activation_intents SET artifact_bytes = ? WHERE workspace_id = ? AND intent_id = ?",
                {assert(artifact.encode({{id = "demo:run", kind = "function.lua", data = {source = "return 'v2'", modules = {"sql"}}}})),
                    "workspace-remeasure-sql", "intent-workspace-remeasure-sql"}))
            db:release()
            allowed_state.applied, allowed_state.restored = false, false
            test.is_true(owner.recover(allowed, "boot-changed").ok ~= true)
            test.is_false(allowed_state.restored)
        end)

        test.it("blocks an authorized overlay its resolution rejects and keeps a failed resolution pending", function()
            local plans = assert(plan_store.open("bee:db", "node-owner", "workspace-stale-resolution"))
            local activations = assert(activation_store.open("bee:db", "node-owner", "workspace-stale-resolution"))
            local entry = {id = "demo:run", kind = "function.lua", data = {source = "return 'v1'"}}
            local exact = assert(artifact.create({entry}))
            selected_plan(plans, "v1", {bytes = exact.bytes, digest = exact.digest})
            local resolution: string? = nil
            local measured = resolver(entry)
            local applications = 0
            local config: owner.Config = {plans = plans, activations = activations,
                resolver = {resolve = function(_self: owner.Resolver, plan: unknown): (preflight.Candidate?, preflight.Context?, string?, boolean?)
                    if resolution == "refused" then return nil, nil, "artifact breaks a host rule", true end
                    if resolution == "failed" then return nil, nil, "registry snapshot is unavailable" end
                    return measured:resolve(plan)
                end},
                approvals = approvals(), actor_id = "host-a", consumer_id = "destination-host",
                overlay_owner = "bee.gov:test-overlay", approval_policy = "local-install", migrations = migration_effect(),
                matches = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): (boolean?, string?, boolean?) return false, nil end,
                apply = function(_overlay: string, _entries: unknown, _admission: unknown?, _intent: unknown): ({[string]: unknown}?, string?, boolean?, boolean?)
                    applications = applications + 1
                    return {changed = true}, nil
                end}
            ok(owner.prepare(config, {source_node = "source-a", source_workspace = "app-a", version = "v1",
                intent_id = "intent-stale-resolution", receipt_key = "stale-resolution"}))
            test.eq(ok(owner.step(config, "intent-stale-resolution", "stale-resolution")).phase, "consuming")
            test.eq(ok(owner.step(config, "intent-stale-resolution", "stale-resolution")).phase, "authorized")
            resolution = "failed"
            expect_code(owner.recover(config, "stale-resolution"), "BLOCKED")
            test.eq(ok(activation_store.get(activations, "intent-stale-resolution")).phase, "authorized")
            resolution = "refused"
            local blocked = ok(owner.recover(config, "stale-resolution"))
            test.eq(blocked.phase, "settled")
            test.eq(blocked.outcome, "blocked")
            test.eq(blocked.diagnostics, "artifact breaks a host rule")
            test.eq(applications, 0)
            assert(activation_store.close(activations))
            assert(plan_store.close(plans))
        end)

    end)
end

return {define = recovery_tests}

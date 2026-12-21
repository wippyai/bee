-- SPDX-License-Identifier: MIT
-- Behavior coverage for authorization, cross-app database migration isolation,
-- rollback, failed application upgrades, and following origin updates.
local test = require("test")
local fixtures = require("fixtures")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local sql = require("sql")
local system = require("system")
local uuid = require("uuid")
local bounds = require("bounds")
local artifact = require("artifact")
local admission = require("admission")
local install = require("install")
local reconcile = require("reconcile")
local approval = require("approval")
local migrate = require("migrate")
local share = require("share")
local harness = require("harness")
local replica_fixture = require("replica_fixture")

type Object = {[string]: unknown}

local MENU = "bee.tests.gov:unplaced_menu"
local sources: {string} = {}

local function suffix(): string
    return (assert(uuid.v7()):gsub("%-", "")):sub(1, 12)
end

local function app_entries(ns: string, title: string, opts: {
    caps: {Object}?, extra: {artifact.Entry}?, code: string?, modules: {string}?,
}?): {artifact.Entry}
    local cfg = opts or {}
    local app_meta: Object = {
        api_version = 1, title = title, lifetime = "view",
        revision = "1", instance_policy = "singleton", menus = {MENU},
    }
    if cfg.caps then app_meta.capabilities = cfg.caps end
    local app_data: Object = {
        source = cfg.code or "return {main = function() end}",
        method = "main",
    }
    if cfg.modules then app_data.modules = cfg.modules end
    local entries: {artifact.Entry} = {
        {id = ns .. ":app", kind = "process.lua", meta = {type = "bee.application", application = app_meta}, data = app_data},
    }
    for _, item in ipairs(cfg.extra or {}) do entries[#entries + 1] = item end
    return entries
end

local function make_artifact(ns: string, version: string, title: string, node: string, opts: {
    caps: {Object}?, extra: {artifact.Entry}?, code: string?, modules: {string}?, maker: string?,
}?): artifact.Artifact
    local cfg = opts or {}
    local origin: artifact.Origin = {node = node, component = ns, version = version, maker = cfg.maker or "tester"}
    local art, err = artifact.create(app_entries(ns, title, opts), origin, title)
    test.is_nil(err, err and err.message or "")
    return assert(art)
end

local function migration_entry(id: string, target_db: string, up_body: string, opts: {
    ordinal: integer?, timestamp: string?, modules: {string}?,
}?): artifact.Entry
    local cfg = opts or {}
    local meta: Object = {
        type = "migration", target_db = target_db,
        timestamp = cfg.timestamp or "2026-12-01T00:00:00Z",
    }
    if cfg.ordinal then meta.ordinal = cfg.ordinal end
    local data: Object = {
        source = 'local mig = require("migration")\n'
            .. 'return mig.define(function()\n'
            .. '    migration("step", function()\n'
            .. '        database("sqlite", function()\n'
            .. '            up(function(db)\n' .. up_body .. '\n            end)\n'
            .. '            down(function(_db) end)\n'
            .. '        end)\n'
            .. '    end)\n'
            .. 'end)\n',
        method = "run",
        imports = {migration = "wippy.migration:migration"},
    }
    if cfg.modules then data.modules = cfg.modules end
    return {id = id, kind = "function.lua", meta = meta, data = data}
end

local function install_approved(workspace: string, slot: admission.Slot, art: artifact.Artifact, expected_gen: integer): (install.Outcome, admission.Review)
    local node = assert(system.node.id())
    local profile = assert((admission.profile_for(workspace, slot.name, art.origin.node, {local_node = node})))
    assert((artifact.save(art)))
    local review = assert((admission.admission(art, profile)))
    local proposed, perr = install.propose({slot = slot, expected_generation = expected_gen, artifact = art.digest, review = review})
    test.is_nil(perr, perr and perr.message or "")
    local waiting = assert(proposed)
    test.eq(waiting.phase, "waiting for you")
    harness.approve(workspace, assert(waiting.install.approval_id))
    local settled, serr = reconcile.reconcile(slot)
    test.is_nil(serr, serr and serr.message or "")
    return assert(settled), review
end

local function register_policy(id: string, actions: {string}, resources: {string} | string)
    local changes = assert(registry.snapshot():changes())
    changes:create({
        id = id, kind = "security.policy", meta = {type = "test_support"},
        data = {policy = {actions = actions, resources = resources, effect = "allow"}},
    })
    assert(changes:apply())
end

local function call_as(actor: security.Actor, policy_ids: {string}, target: string, request: Object): Object
    local policies: {security.Policy} = {}
    for _, pid in ipairs(policy_ids) do policies[#policies + 1] = assert(security.policy(pid)) end
    local raw, err = funcs.new():with_actor(actor):with_scope(security.new_scope(policies)):call(target, request)
    test.is_nil(err, tostring(err))
    return assert(bounds.object(raw))
end

local function fault_code(reply: Object): string
    test.eq(reply.ok, false)
    local fault = bounds.object(reply.error)
    return tostring((fault and fault.code) or reply.code or "")
end

local function define_tests()
    test.describe("Governance authorization, migration isolation, rollback, failure, and follow", function()
        local cleanup = fixtures.registry_cleanup(true)
        test.after_each(cleanup)
        test.after_all(cleanup)

        test.it("enforces per-operation actions and workspace boundaries on destination, delivery, and publish facades", function()
            local id = suffix()
            local ws_a = harness.isolated("auth-a-" .. id)
            local ws_b = harness.isolated("auth-b-" .. id)

            local pol_read_a = "bee.tests.gov:auth_read_" .. id
            local pol_activate_a = "bee.tests.gov:auth_act_" .. id
            local pol_publish_a = "bee.tests.gov:auth_pub_" .. id
            register_policy(pol_read_a, {"funcs.call", "bee.gov.delivery.read"}, {
                "bee.gov:destination_call", "bee.gov:delivery_call", "bee.gov:publish_call", ws_a,
            })
            register_policy(pol_activate_a, {"funcs.call", "bee.gov.delivery.read", "bee.gov.delivery.manage", "bee.gov.delivery.activate"}, {
                "bee.gov:destination_call", "bee.gov:delivery_call", "bee.gov:publish_call", ws_a,
            })
            register_policy(pol_publish_a, {"funcs.call", "bee.gov.delivery.publish"}, {
                "bee.gov:delivery_call", "bee.gov:publish_call", ws_a,
            })

            local actor_a = assert(security.new_actor("bee.tests.auth_a_" .. id, {workspace_id = ws_a}))

            -- Calling destination_call with only funcs.call (no delivery action) denies every operation.
            for _, req in ipairs({
                {operation = "list", workspace_id = ws_a},
                {operation = "available", workspace_id = ws_a},
                {operation = "get", workspace_id = ws_a, slot = "missing"},
                {operation = "install", workspace_id = ws_a, slot = "missing"},
                {operation = "remove", workspace_id = ws_a, slot = "missing"},
                {operation = "back", workspace_id = ws_a, slot = "missing"},
                {operation = "recover", workspace_id = ws_a, slot = "missing"},
                {operation = "follow", workspace_id = ws_a, slot = "missing", enabled = true},
            } :: {Object}) do
                test.eq(fault_code(call_as(actor_a, {"bee.apps.library:destination_client"}, "bee.gov:destination_call", req)), "DENIED")
            end

            -- Read-only actor for ws_a can read ws_a, cannot read ws_b, and cannot mutate ws_a.
            local list_ok = call_as(actor_a, {pol_read_a}, "bee.gov:destination_call", {operation = "list", workspace_id = ws_a})
            test.is_true(list_ok.ok == true)
            test.eq(fault_code(call_as(actor_a, {pol_read_a}, "bee.gov:destination_call", {operation = "list", workspace_id = ws_b})), "DENIED")
            for _, req in ipairs({
                {operation = "install", workspace_id = ws_a, slot = "x"},
                {operation = "remove", workspace_id = ws_a, slot = "x"},
                {operation = "back", workspace_id = ws_a, slot = "x"},
                {operation = "recover", workspace_id = ws_a, slot = "x"},
                {operation = "follow", workspace_id = ws_a, slot = "x", enabled = true},
            } :: {Object}) do
                test.eq(fault_code(call_as(actor_a, {pol_read_a}, "bee.gov:destination_call", req)), "DENIED")
            end

            -- Activate actor without follow/publish is refused follow and publish, and refused cross-workspace calls.
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:destination_call",
                {operation = "follow", workspace_id = ws_a, slot = "x", enabled = true})), "DENIED")
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:destination_call",
                {operation = "bogus", workspace_id = ws_a})), "INVALID")
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:destination_call",
                {operation = "remove", workspace_id = ws_a, slot = "x", unexpected = true})), "INVALID")
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:delivery_call",
                {operation = "publish", workspace_id = ws_a, source_overlay_id = "x", version = "1.0.0"})), "DENIED")
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:publish_call",
                {workspace_id = ws_a, source_overlay_id = "x", version = "1.0.0"})), "DENIED")
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:delivery_call",
                {operation = "status", workspace_id = ws_b, source_overlay_id = "x", version = "1.0.0"})), "DENIED")
            test.eq(fault_code(call_as(actor_a, {pol_activate_a}, "bee.gov:delivery_call",
                {operation = "unknown", workspace_id = ws_a, source_overlay_id = "x", version = "1.0.0"})), "INVALID")

            -- Read-only actor cannot preflight, request, or publish through delivery_call.
            for _, op in ipairs({"preflight", "request", "publish"}) do
                test.eq(fault_code(call_as(actor_a, {pol_read_a}, "bee.gov:delivery_call",
                    {operation = op, workspace_id = ws_a, source_overlay_id = "x", version = "1.0.0"})), "DENIED")
            end

            -- Gateway delivery/publish policies bind an agent to its actor metadata workspace_id; targeting another workspace is refused.
            test.eq(fault_code(call_as(actor_a, {"bee.security.gateway:gateway_tool_delivery_policy"}, "bee.gov:delivery_call",
                {operation = "status", workspace_id = ws_b, source_overlay_id = "x", version = "1.0.0"})), "DENIED")
            test.eq(fault_code(call_as(actor_a, {"bee.security.gateway:gateway_tool_publish_policy"}, "bee.gov:delivery_call",
                {operation = "publish", workspace_id = ws_b, source_overlay_id = "x", version = "1.0.0"})), "DENIED")

            -- Publish refuses uninstalled slots and version mismatches even with publish authority.
            local node = assert(system.node.id())
            local slot_name = "pubgate" .. id:sub(1, 6)
            local ns = "app." .. slot_name
            local slot: admission.Slot = {workspace = ws_a, name = slot_name}
            test.eq(fault_code(call_as(actor_a, {pol_publish_a}, "bee.gov:publish_call",
                {workspace_id = ws_a, source_overlay_id = slot_name, version = "1.0.0"})), "BLOCKED")
            local art = make_artifact(ns, "1.0.0", "Pub Gate", node)
            local installed = install_approved(ws_a, slot, art, 0)
            test.eq(installed.phase, "installed")
            test.eq(fault_code(call_as(actor_a, {pol_publish_a}, "bee.gov:publish_call",
                {workspace_id = ws_a, source_overlay_id = slot_name, version = "2.0.0"})), "BLOCKED")
            test.eq(fault_code(call_as(actor_a, {pol_publish_a}, "bee.gov:publish_call",
                {workspace_id = ws_b, source_overlay_id = slot_name, version = "1.0.0"})), "DENIED")
        end)

        test.it("isolates dedicated app SQLite databases across apps during migration and cleans up failed migration staging", function()
            local id = suffix()
            local workspace = harness.isolated("migiso-" .. id)
            local node = assert(system.node.id())

            -- Install App A with dedicated database "notes" and a helper function.
            local name_a = "isoa" .. id:sub(1, 6)
            local ns_a = "app." .. name_a
            local slot_a: admission.Slot = {workspace = workspace, name = name_a}
            local db_cap = {{capability = "app.database", parameters = {name = "notes"}, reason = "Store notes"}}
            local mig_a = migration_entry(ns_a .. ":m1", "notes", [[
                assert(db:execute("CREATE TABLE IF NOT EXISTS secrets (id INTEGER PRIMARY KEY, val TEXT)"))
                assert(db:execute("INSERT OR IGNORE INTO secrets(id, val) VALUES (1, 'app-a-only')"))
            ]])
            local helper_a: artifact.Entry = {
                id = ns_a .. ":secret_fn", kind = "function.lua", meta = {},
                data = {source = "return {read = function() return 'leaked' end}", method = "read"},
            }
            local art_a = make_artifact(ns_a, "1.0.0", "App A", node, {caps = db_cap, extra = {mig_a, helper_a}})
            local installed_a, rev_a = install_approved(workspace, slot_a, art_a, 0)
            test.eq(installed_a.phase, "installed", installed_a.install.problem and (installed_a.install.problem.code .. ": " .. installed_a.install.problem.message) or "")
            local db_a_id = rev_a.databases[1].id
            test.eq(rev_a.migrations[1].database, "notes")
            test.eq(rev_a.migrations[1].database_id, db_a_id)

            -- Admission refuses App B targeting App A's database ID directly.
            local name_b = "isob" .. id:sub(1, 6)
            local ns_b = "app." .. name_b
            local slot_b: admission.Slot = {workspace = workspace, name = name_b}
            local prof_b = assert((admission.profile_for(workspace, name_b, node, {local_node = node})))
            local cross_mig = migration_entry(ns_b .. ":bad_target", db_a_id, "assert(db:execute('SELECT 1'))")
            local art_cross = make_artifact(ns_b, "1.0.0", "Cross Target", node, {caps = db_cap, extra = {cross_mig}})
            local rev_cross, err_cross = admission.admission(art_cross, prof_b)
            test.is_nil(rev_cross)
            test.eq(assert(err_cross).code, "MIGRATION_TARGET_DENIED")

            -- App B declares its own database named "notes": gets a distinct ID and its migration cannot reach App A's DB, App A's function, bee:db, or fs.
            local probe_body = string.format([[
                local sql = require("sql")
                local funcs = require("funcs")
                local fs = require("fs")
                assert(db:execute("CREATE TABLE IF NOT EXISTS probe (name TEXT PRIMARY KEY, allowed INTEGER NOT NULL)"))
                local function record(name, allowed)
                    assert(db:execute("INSERT INTO probe(name, allowed) VALUES (?, ?)", {name, allowed and 1 or 0}))
                end
                local other_db = sql.get(%q)
                record("other_app_db", other_db ~= nil)
                if other_db then other_db:release() end
                local host_db = sql.get("bee:db")
                record("host_db", host_db ~= nil)
                if host_db then host_db:release() end
                local _, fn_err = funcs.call(%q, {})
                record("other_app_fn", fn_err == nil)
                local vol = fs.get("bee.tests.gov:bundle_files")
                record("host_fs", vol ~= nil)
            ]], db_a_id, ns_a .. ":secret_fn")
            local mig_b = migration_entry(ns_b .. ":m1", "notes", probe_body, {modules = {"sql", "funcs", "fs"}})
            local art_b = make_artifact(ns_b, "1.0.0", "App B", node, {caps = db_cap, extra = {mig_b}})
            local installed_b, rev_b = install_approved(workspace, slot_b, art_b, 0)
            test.eq(installed_b.phase, "installed")
            local db_b_id = rev_b.databases[1].id
            test.neq(db_b_id, db_a_id)
            test.neq(rev_b.databases[1].path, rev_a.databases[1].path)
            test.eq(rev_b.migrations[1].database, "notes")
            test.eq(rev_b.migrations[1].database_id, db_b_id)

            -- Tampered migration database_id is rejected by decode_review and migrate.run.
            local tampered_rev = assert((admission.decode_review(rev_b)))
            tampered_rev.migrations[1].database_id = db_a_id
            local bad_dec, bad_dec_err = admission.decode_review(tampered_rev)
            test.is_nil(bad_dec)
            test.eq(assert(bad_dec_err).code, "INVALID")
            local ok_tampered, tampered_err = migrate.run(art_b, tampered_rev)
            test.is_false(ok_tampered)
            test.eq(assert(tampered_err).code, "DATABASE_DENIED")
            tampered_rev.migrations[1].database_id = nil
            local ok_missing_id, missing_id_err = migrate.run(art_b, tampered_rev)
            test.is_false(ok_missing_id)
            test.eq(assert(missing_id_err).code, "DATABASE_DENIED")
            tampered_rev.migrations[1].database_id = db_b_id

            -- Verify every cross-boundary probe inside App B's migration was blocked.
            local db_b = assert(sql.get(db_b_id))
            local rows = assert(db_b:query("SELECT name, allowed FROM probe ORDER BY name ASC"))
            db_b:release()
            test.eq(#rows, 4)
            for _, row in ipairs(rows) do
                test.eq(row.allowed, 0, "migration probe must be denied: " .. tostring(row.name))
            end

            -- App A's database data remains intact.
            local db_a = assert(sql.get(db_a_id))
            local a_rows = assert(db_a:query("SELECT val FROM secrets WHERE id = 1"))
            db_a:release()
            test.eq(#a_rows, 1)
            test.eq(a_rows[1].val, "app-a-only")

            -- Failing migration cleans up its staging overlay and leaves the app unapplied.
            local name_c = "isoc" .. id:sub(1, 6)
            local ns_c = "app." .. name_c
            local slot_c: admission.Slot = {workspace = workspace, name = name_c}
            local prof_c = assert((admission.profile_for(workspace, name_c, node, {local_node = node})))
            local broken_mig = migration_entry(ns_c .. ":m_fail", "notes", 'error("boom-migration-failure")')
            local art_c = make_artifact(ns_c, "1.0.0", "Broken Mig", node, {caps = db_cap, extra = {broken_mig}})
            assert((artifact.save(art_c)))
            local rev_c = assert((admission.admission(art_c, prof_c)))
            local out_c = assert((install.propose({slot = slot_c, expected_generation = 0, artifact = art_c.digest, review = rev_c})))
            harness.approve(workspace, assert(out_c.install.approval_id))
            local settled_c = assert((reconcile.reconcile(slot_c)))
            test.eq(settled_c.phase, "left out")
            test.not_nil(settled_c.install.problem)
            test.eq(assert(settled_c.install.problem).code, "MIGRATION_FAILED")
            test.is_nil((registry.get(ns_c .. ":app")))
            test.is_nil((registry.get(ns_c .. ":m_fail")))
            local stage_ov = assert(registry.overlay(prof_c.owner .. ".migrations"))
            test.eq(#(stage_ov:entries() or {}), 0, "staging migration overlay must be empty after failure")

            -- Explicit numeric migration ordinals run in numeric order (2 before 10, independent of entry id lexical order).
            local name_d = "isod" .. id:sub(1, 6)
            local ns_d = "app." .. name_d
            local slot_d: admission.Slot = {workspace = workspace, name = name_d}
            local mig_create = migration_entry(ns_d .. ":m_2_create", "notes",
                'assert(db:execute("CREATE TABLE ordered_items (id INTEGER PRIMARY KEY)"))',
                {ordinal = 2, timestamp = "2026-12-01T00:00:02Z"})
            local mig_alter = migration_entry(ns_d .. ":m_10_alter", "notes",
                'assert(db:execute("ALTER TABLE ordered_items ADD COLUMN note TEXT NOT NULL DEFAULT \'ok\'"))',
                {ordinal = 10, timestamp = "2026-12-01T00:00:10Z"})
            local art_d = make_artifact(ns_d, "1.0.0", "Ordered Migs", node, {caps = db_cap, extra = {mig_alter, mig_create}})
            local installed_d, rev_d = install_approved(workspace, slot_d, art_d, 0)
            test.eq(installed_d.phase, "installed")
            test.eq(#rev_d.migrations, 2)
            test.eq(rev_d.migrations[1].id, ns_d .. ":m_2_create")
            test.eq(rev_d.migrations[2].id, ns_d .. ":m_10_alter")
        end)

        test.it("fences rollback generation, cancels pending approval, enforces host ceilings on back, and guards headless CLI revert", function()
            local id = suffix()
            local workspace = harness.isolated("rb-" .. id)
            local node = assert(system.node.id())
            local name = "rbapp" .. id:sub(1, 6)
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local db_cap = {{capability = "app.database", parameters = {name = "data"}, reason = "Keep data"}}

            local m1 = migration_entry(ns .. ":m1", "data", 'assert(db:execute("CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY)"))')
            local m2 = migration_entry(ns .. ":m2", "data", 'assert(db:execute("ALTER TABLE items ADD COLUMN note TEXT"))',
                {ordinal = 2, timestamp = "2026-12-02T00:00:00Z"})

            -- Install v1, then upgrade to v2 (uses json helper, same migration m1).
            local v1 = make_artifact(ns, "1.0.0", "RB v1", node, {caps = db_cap, extra = {m1}})
            local out1 = install_approved(workspace, slot, v1, 0)
            test.eq(out1.phase, "installed", out1.install.problem and (out1.install.problem.code .. ": " .. out1.install.problem.message) or "")

            local json_helper: artifact.Entry = {
                id = ns .. ":helper", kind = "library.lua", meta = {},
                data = {source = "local j = require('json') return {ok = function() return j.encode({}) end}", modules = {"json"}},
            }
            local v2 = make_artifact(ns, "2.0.0", "RB v2", node, {caps = db_cap, extra = {m1, json_helper}})
            local out2 = install_approved(workspace, slot, v2, out1.install.generation)
            test.eq(out2.phase, "installed")
            test.eq(out2.install.previous_digest, v1.digest)

            -- Stale generation on back is refused with CONFLICT and leaves v2 running.
            local stale_back, stale_err = install.choose({slot = slot, expected_generation = out1.install.generation, operation = "back"})
            test.is_nil(stale_back)
            test.eq(assert(stale_err).code, "CONFLICT")
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "RB v2")

            -- Propose v3 (pending approval), then choose back: restores v1 and fences the pending v3 approval.
            local v3 = make_artifact(ns, "3.0.0", "RB v3", node, {caps = db_cap, extra = {m1, m2}})
            assert((artifact.save(v3)))
            local prof = assert((admission.profile_for(workspace, name, node, {local_node = node})))
            local rev3 = assert((admission.admission(v3, prof)))
            local waiting3 = assert((install.propose({slot = slot, expected_generation = out2.install.generation, artifact = v3.digest, review = rev3})))
            local appr3 = assert(waiting3.install.approval_id)
            local gen3 = waiting3.install.generation

            local back_v1 = assert((install.choose({slot = slot, expected_generation = gen3, operation = "back"})))
            test.eq(back_v1.phase, "installed")
            test.eq(back_v1.install.applied_digest, v1.digest)
            test.is_nil(back_v1.install.approval_id)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "RB v1")

            -- Approving the superseded v3 approval is refused and cannot overwrite v1.
            local ok_appr3, appr3_err = pcall(harness.approve, workspace, appr3)
            test.is_false(ok_appr3, "superseded approval must not be approvable")
            test.is_true(tostring(appr3_err):find("superseded", 1, true) ~= nil, tostring(appr3_err))
            local ex3, ex3_err = approval.exchange({slot = slot, expected_generation = gen3, artifact = v3.digest, review = rev3}, appr3)
            test.is_nil(ex3)
            test.eq(assert(ex3_err).code, "CONFLICT")

            -- Narrow host ceiling to drop json, then choose back toward v2: live admission refuses rollback to disallowed version.
            local entry = assert(registry.get("bee.gov:activation_profiles"))
            local orig_data = entry.data
            local narrowed: Object = {}
            for k, v in pairs(orig_data) do narrowed[k] = v end
            local wa_orig = assert(bounds.object(orig_data.workspace_applications))
            local wa: Object = {}
            for k, v in pairs(wa_orig) do wa[k] = v end
            local kept: {string} = {}
            for _, mod in ipairs(assert(bounds.array(wa_orig.modules, 64))) do
                if mod ~= "json" then kept[#kept + 1] = tostring(mod) end
            end
            wa.modules = kept
            narrowed.workspace_applications = wa
            local changes = assert(registry.snapshot():changes())
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = narrowed})
            assert(changes:apply())

            local ok_narrow, narrow_err = pcall(function()
                local refused_back = assert((install.choose({slot = slot, expected_generation = back_v1.install.generation, operation = "back"})))
                test.eq(refused_back.phase, "left out")
                test.not_nil(refused_back.install.problem)
                test.eq(assert(refused_back.install.problem).code, "MODULE_DENIED")
                test.is_nil((registry.get(ns .. ":app")))
            end)
            local restore = assert(registry.snapshot():changes())
            restore:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = orig_data})
            assert(restore:apply())
            assert(ok_narrow, tostring(narrow_err))

            -- Recover v2 under restored ceiling, then verify headless CLI revert restores v1 and refuses going back past v3's m2.
            local rec_v2 = assert((reconcile.reconcile(slot)))
            test.eq(rec_v2.phase, "installed")
            test.eq(rec_v2.install.applied_digest, v2.digest)

            reconcile.cli_main({"revert", workspace .. "/" .. name})
            local after_cli_v1 = assert((install.get(slot)))
            test.eq(after_cli_v1.applied_digest, v1.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "RB v1")

            local out3 = install_approved(workspace, slot, v3, after_cli_v1.generation)
            test.eq(out3.phase, "installed")
            test.eq(out3.install.previous_digest, v1.digest)

            -- Headless CLI revert must refuse going back past m2 and keep v3 installed.
            reconcile.cli_main({"revert", workspace .. "/" .. name})
            local after_cli_blocked = assert((install.get(slot)))
            test.eq(after_cli_blocked.applied_digest, v3.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "RB v3")
        end)

        test.it("preserves installed v1 across boot recovery after a denied v2 upgrade", function()
            local id = suffix()
            local workspace = harness.isolated("deny-up-" .. id)
            local node = assert(system.node.id())
            local name = "denyup" .. id:sub(1, 6)
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local prof = assert((admission.profile_for(workspace, name, node, {local_node = node})))

            local v1 = make_artifact(ns, "1.0.0", "Keep v1", node)
            local out1 = install_approved(workspace, slot, v1, 0)
            test.eq(out1.phase, "installed", out1.install.problem and (out1.install.problem.code .. ": " .. out1.install.problem.message) or "")

            local v2 = make_artifact(ns, "2.0.0", "Denied v2", node, {code = "return {main = function() return 2 end}"})
            assert((artifact.save(v2)))
            local rev2 = assert((admission.admission(v2, prof)))
            local out2 = assert((install.propose({slot = slot, expected_generation = out1.install.generation, artifact = v2.digest, review = rev2})))
            harness.answer(workspace, assert(out2.install.approval_id), "denied")
            reconcile.drain()

            local after_deny = assert((install.get(slot)))
            test.eq(after_deny.applied_digest, v1.digest)
            test.is_nil(after_deny.approval_id)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Keep v1")

            -- Boot recovery must restore v1 cleanly instead of refusing on stale v2 review metadata.
            local ok_boot, boot_err, refused = reconcile.recover_all()
            test.is_true(ok_boot, tostring(boot_err))
            local found_refusal = false
            for _, note in ipairs(refused or {}) do
                if tostring(note):find(name, 1, true) then found_refusal = true end
            end
            test.is_false(found_refusal, "boot recovery must keep v1 after denied v2: " .. table.concat(refused or {}, "; "))
            test.not_nil((registry.get(ns .. ":app")), "v1 must stay materialized after boot recovery")
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Keep v1")
        end)

        test.it("clears approval_id and preserves previous_digest when an approved upgrade fails migration", function()
            local id = suffix()
            local workspace = harness.isolated("fail-up-" .. id)
            local node = assert(system.node.id())
            local name = "failup" .. id:sub(1, 6)
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local prof = assert((admission.profile_for(workspace, name, node, {local_node = node})))
            local db_cap = {{capability = "app.database", parameters = {name = "store"}, reason = "Keep state"}}

            local v1 = make_artifact(ns, "1.0.0", "FailUp v1", node, {caps = db_cap})
            local out1 = install_approved(workspace, slot, v1, 0)
            local v2 = make_artifact(ns, "2.0.0", "FailUp v2", node, {caps = db_cap, code = "return {main = function() return 2 end}"})
            local out2 = install_approved(workspace, slot, v2, out1.install.generation)
            test.eq(out2.install.previous_digest, v1.digest)

            local bad_mig = migration_entry(ns .. ":m_bad", "store", 'error("upgrade-migration-exploded")')
            local v3 = make_artifact(ns, "3.0.0", "FailUp v3", node, {caps = db_cap, extra = {bad_mig}})
            assert((artifact.save(v3)))
            local rev3 = assert((admission.admission(v3, prof)))
            local out3 = assert((install.propose({slot = slot, expected_generation = out2.install.generation, artifact = v3.digest, review = rev3})))
            harness.approve(workspace, assert(out3.install.approval_id))

            local settled = assert((reconcile.reconcile(slot)))
            test.eq(settled.phase, "left out")
            test.not_nil(settled.install.problem)
            test.eq(assert(settled.install.problem).code, "MIGRATION_FAILED")
            -- G4: failed v3 must not become previous_digest, and approval_id must be cleared so phase is "left out" (not "waiting for you").
            test.neq(settled.install.previous_digest, v3.digest)
            test.is_nil(settled.install.approval_id, "failed apply must clear approval_id")
            local view = harness.value(harness.library(workspace, {operation = "get", slot = name}))
            test.eq(view.phase, "left out")
        end)

        test.it("follows new versions from the same shared origin via drain without auto-applying, ignoring other origins and older versions", function()
            local id = suffix()
            local workspace = harness.isolated("follow-" .. id)
            local node = assert(system.node.id())
            local source_node = "node-follow-src-" .. id
            local other_node = "node-follow-other-" .. id
            sources[#sources + 1] = source_node
            sources[#sources + 1] = other_node

            local name = "flwapp" .. id:sub(1, 6)
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}

            local v1 = make_artifact(ns, "1.0.0", "Follow v1", source_node)
            assert((share.send(source_node, v1)))

            -- Install v1.0.0 from source_node via Library destination_call and settle it.
            local avail1 = share.available(workspace)
            local desc1: share.Available? = nil
            for _, item in ipairs(avail1) do
                if item.origin.node == source_node and item.digest == v1.digest then desc1 = item end
            end
            local d1 = assert(desc1, "v1.0.0 must be visible in share.available")
            local prop1 = harness.value(harness.library(workspace, {
                operation = "install", slot = name,
                source_owner = source_node, version_key = d1.version_key, descriptor_digest = d1.descriptor_digest,
            }))
            test.eq(prop1.phase, "waiting for you")
            harness.approve(workspace, prop1.approval_id)
            reconcile.drain()
            local inst1 = assert((install.get(slot)))
            test.eq(inst1.applied_digest, v1.digest)
            test.is_false(inst1.follow)

            -- Publish v1.0.1 from same origin while follow=false: drain must not request approval.
            local v2 = make_artifact(ns, "1.0.1", "Follow v2", source_node, {code = "return {main = function() return 2 end}"})
            assert((share.send(source_node, v2)))
            reconcile.drain()
            local still_off = assert((install.get(slot)))
            test.is_nil(still_off.approval_id)
            test.eq(still_off.applied_digest, v1.digest)

            -- Enable follow=true via destination_call, also publish unrelated origins.
            local other_node_art = make_artifact(ns, "9.0.0", "Foreign Node", other_node, {code = "return {main = function() return 9 end}"})
            local other_comp_art = make_artifact("app.other" .. id:sub(1, 6), "9.0.0", "Other Comp", source_node)
            assert((share.send(other_node, other_node_art)))
            assert((share.send(source_node, other_comp_art)))

            local enabled = harness.value(harness.library(workspace, {
                operation = "follow", slot = name, enabled = true, expected_generation = still_off.generation,
            }))
            test.is_true(enabled.follow == true)

            -- Drain detects v1.0.1 from same origin, files a normal approval without auto-applying, and keeps v1.0.0 live.
            reconcile.drain()
            local pending = assert((install.get(slot)))
            test.eq(pending.wanted_digest, v2.digest)
            test.not_nil(pending.approval_id, "follow must raise a normal approval request")
            test.eq(pending.applied_digest, v1.digest, "follow must never auto-apply without person consent")
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Follow v1")

            -- A second drain while approval is pending does not duplicate or overwrite the request.
            local first_approval = pending.approval_id
            local pending_gen = pending.generation
            reconcile.drain()
            local still_pending = assert((install.get(slot)))
            test.eq(still_pending.approval_id, first_approval)
            test.eq(still_pending.generation, pending_gen)

            -- Approving the request installs v1.0.1 and records v1.0.0 as previous_digest.
            harness.approve(workspace, assert(first_approval))
            reconcile.drain()
            local inst2 = assert((install.get(slot)))
            test.eq(inst2.applied_digest, v2.digest)
            test.eq(inst2.previous_digest, v1.digest)
            test.is_nil(inst2.approval_id)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Follow v2")

            -- A subsequent drain with v1.0.0 still on the Sync feed must not file a downgrade approval back to v1.0.0.
            reconcile.drain()
            local after_follow = assert((install.get(slot)))
            test.is_nil(after_follow.approval_id, "follow must not request a downgrade to an older shared version")
            test.eq(after_follow.wanted_digest, v2.digest)
            test.eq(after_follow.applied_digest, v2.digest)
        end)

        test.it("preserves caller principal and validates workspace_folder binding ref, workspace equality, root, and subpath", function()
            local id = suffix()
            local ws_a, path_a = harness.isolated("wsf-a-" .. id, "/tmp")
            local ws_b = harness.isolated("wsf-b-" .. id, "/tmp")
            local expected_subpath = path_a:sub(2)

            local actor_a = assert(security.new_actor("bee.tests.wsf_a_" .. id, {workspace_id = ws_a}))
            local actor_unbound = assert(security.new_actor("bee.tests.wsf_none_" .. id, {}))
            local actor_activation = assert(security.new_actor("bee.gov.activation", {}))
            local actor_recovery = assert(security.new_actor("bee.gov.recovery", {}))
            local pol_wsf_a_id = "bee.tests.gov:wsf_a_pol_" .. id
            local pol_wsf_none_id = "bee.tests.gov:wsf_none_pol_" .. id
            register_policy(pol_wsf_a_id, {"funcs.call", "bee.gov.delivery.read"}, {"bee.tests.gov:workspace_folder_probe", ws_a})
            register_policy(pol_wsf_none_id, {"funcs.call"}, {"bee.tests.gov:workspace_folder_probe"})
            local pol_wsf_a = assert(security.policy(pol_wsf_a_id))
            local pol_wsf_none = assert(security.policy(pol_wsf_none_id))
            local service_pol = assert(security.policy("bee.gov:service_policy"))
            local recovery_pol = assert(security.policy("bee.gov:recovery_command_policy"))

            local function probe(actor: security.Actor, policies: {security.Policy}, ws: string): Object?
                local raw, err = funcs.new():with_actor(actor):with_scope(security.new_scope(policies)):call(
                    "bee.tests.gov:workspace_folder_probe", {workspace_id = ws})
                test.is_nil(err, tostring(err))
                return bounds.object(raw)
            end

            local probe_ok, probe_err = pcall(function()
                -- Bound caller can resolve its own workspace's exact folder, never another workspace.
                local own = assert(probe(actor_a, {pol_wsf_a}, ws_a))
                test.eq(own.root_ref, "bee.node:machine")
                test.eq(own.directory, "/")
                test.is_nil(own.base)
                test.eq(own.subpath, expected_subpath)
                test.is_nil(probe(actor_a, {pol_wsf_a}, ws_b))
                test.is_nil(probe(actor_a, {pol_wsf_a}, "not-a-hex-workspace-id"))
                test.is_nil(probe(actor_a, {pol_wsf_none}, ws_a))

                -- Unbound caller without grant is denied; host service principals resolve the exact folder.
                test.is_nil(probe(actor_unbound, {pol_wsf_none}, ws_a))
                local by_activation = assert(probe(actor_activation, {service_pol}, ws_a))
                test.eq(by_activation.subpath, expected_subpath)
                local by_recovery = assert(probe(actor_recovery, {recovery_pol}, ws_a))
                test.eq(by_recovery.subpath, expected_subpath)
            end)
            local pol_cleanup = assert(registry.snapshot():changes())
            pol_cleanup:delete(pol_wsf_a_id)
            pol_cleanup:delete(pol_wsf_none_id)
            assert(pol_cleanup:apply())
            assert(probe_ok, tostring(probe_err))

            -- Validate actual binding ref, workspace_id equality, root kind, and subpath safety.
            local ref_id = "bee.gov:workspace_folder_read_ref"
            local orig_ref = assert(registry.get(ref_id))
            local stub_id = "bee.tests.gov:wsf_stub_" .. id
            local bad_root_id = "bee.tests.gov:wsf_badroot_" .. id
            local stub_source = table.concat({
                "local mode = ...; ",
                "return {read = function(req) ",
                "  local r = require('registry').get('" .. stub_id .. "_mode'); ",
                "  local m = r and r.data and r.data.mode or 'ok'; ",
                "  if m == 'mismatch' then return {ok = true, value = {workspace = {workspace_id = '" .. ws_b .. "', root_ref = 'bee.node:machine', subpath = '" .. expected_subpath .. "'}}} end ",
                "  if m == 'traversal' then return {ok = true, value = {workspace = {workspace_id = req.workspace_id, root_ref = 'bee.node:machine', subpath = '../escape'}}} end ",
                "  if m == 'private' then return {ok = true, value = {workspace = {workspace_id = req.workspace_id, root_ref = 'bee.node:machine', subpath = '.wippy/state'}}} end ",
                "  if m == 'badroot' then return {ok = true, value = {workspace = {workspace_id = req.workspace_id, root_ref = '" .. bad_root_id .. "', subpath = 'ok'}}} end ",
                "  return {ok = true, value = {workspace = {workspace_id = req.workspace_id, root_ref = 'bee.node:machine', subpath = '" .. expected_subpath .. "'}}} ",
                "end}",
            })
            local mode_id = stub_id .. "_mode"
            local setup = assert(registry.snapshot():changes())
            setup:create({id = stub_id, kind = "function.lua", meta = {type = "test_support"},
                data = {source = stub_source, method = "read", modules = {"registry"}}})
            setup:create({id = bad_root_id, kind = "registry.entry", meta = {type = "test_support"},
                data = {directory = "/tmp"}})
            setup:create({id = mode_id, kind = "registry.entry", meta = {type = "test_support"},
                data = {mode = "mismatch"}})
            local ref_data = orig_ref.data and bounds.object(orig_ref.data) or nil
            local updated_ref: Object = {id = orig_ref.id, kind = orig_ref.kind, meta = orig_ref.meta}
            if ref_data then
                local copy: Object = {}
                for k, v in pairs(ref_data) do copy[k] = v end
                copy.resource_ref = stub_id
                updated_ref.data = copy
            end
            updated_ref.resource_ref = stub_id
            setup:update(updated_ref)
            assert(setup:apply())

            local ok, check_err = pcall(function()
                for _, bad_mode in ipairs({"mismatch", "traversal", "private", "badroot"}) do
                    local mc = assert(registry.snapshot():changes())
                    mc:update({id = mode_id, kind = "registry.entry", meta = {type = "test_support"}, data = {mode = bad_mode}})
                    assert(mc:apply())
                    test.is_nil(probe(actor_activation, {service_pol}, ws_a), "expected nil for stub mode " .. bad_mode)
                end
                local mc = assert(registry.snapshot():changes())
                mc:update({id = mode_id, kind = "registry.entry", meta = {type = "test_support"}, data = {mode = "ok"}})
                assert(mc:apply())
                local via_ref = assert(probe(actor_activation, {service_pol}, ws_a))
                test.eq(via_ref.root_ref, "bee.node:machine")
                test.eq(via_ref.subpath, expected_subpath)
            end)

            local cleanup = assert(registry.snapshot():changes())
            cleanup:update(orig_ref)
            cleanup:delete(stub_id)
            cleanup:delete(bad_root_id)
            cleanup:delete(mode_id)
            assert(cleanup:apply())
            assert(ok, tostring(check_err))
        end)

        test.it("rejects malformed expected_generation on destination_call mutating ops before effects and preserves nil, zero, stale, and valid behavior", function()
            local id = suffix()
            local workspace = harness.isolated("genguard-" .. id)
            local source_node = "node-genguard-" .. id
            sources[#sources + 1] = source_node

            local name = "geng" .. id:sub(1, 6)
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}

            local v1 = make_artifact(ns, "1.0.0", "GenGuard v1", source_node)
            local v2 = make_artifact(ns, "1.0.1", "GenGuard v2", source_node, {code = "return {main = function() return 2 end}"})
            local v3 = make_artifact(ns, "1.0.2", "GenGuard v3", source_node, {code = "return {main = function() return 3 end}"})
            assert((share.send(source_node, v3)))

            local installed1 = install_approved(workspace, slot, v1, 0)
            local installed2 = install_approved(workspace, slot, v2, installed1.install.generation)
            local base_gen = installed2.install.generation
            test.is_true(base_gen > 1)
            test.eq(installed2.install.applied_digest, v2.digest)
            test.eq(installed2.install.previous_digest, v1.digest)
            test.is_false(installed2.install.follow)

            local desc3: share.Available? = nil
            for _, item in ipairs(share.available(workspace)) do
                if item.origin.node == source_node and item.digest == v3.digest then desc3 = item end
            end
            local d3 = assert(desc3, "v3 must be visible in share.available")

            local function assert_slot_intact()
                local cur = assert((install.get(slot)))
                test.eq(cur.generation, base_gen)
                test.eq(cur.applied_digest, v2.digest)
                test.eq(cur.wanted_digest, v2.digest)
                test.eq(cur.previous_digest, v1.digest)
                test.is_false(cur.follow)
                test.is_nil(cur.approval_id)
                test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "GenGuard v2")
            end

            local bad_values: {unknown} = {"1", "bad", -1, 1.5, true, false, bounds.MAX_SAFE_INTEGER + 1}
            for _, bad in ipairs(bad_values) do
                for _, req in ipairs({
                    {operation = "install", slot = name, source_owner = source_node, version_key = d3.version_key, descriptor_digest = d3.descriptor_digest, expected_generation = bad},
                    {operation = "install_hub", expected_generation = bad},
                    {operation = "remove", slot = name, expected_generation = bad},
                    {operation = "back", slot = name, expected_generation = bad},
                    {operation = "follow", slot = name, enabled = true, expected_generation = bad},
                } :: {Object}) do
                    test.eq(fault_code(harness.library(workspace, req)), "INVALID")
                end
            end
            -- None of the malformed writes touched the slot or persisted v3 from the share.
            assert_slot_intact()
            local saved_v3 = artifact.load(v3.digest)
            test.is_nil(saved_v3, "invalid install expected_generation must reject before saving artifact")

            -- Explicit zero and stale generations remain rejected with CONFLICT and leave the slot intact.
            for _, stale in ipairs({0, base_gen - 1}) do
                for _, req in ipairs({
                    {operation = "install", slot = name, source_owner = source_node, version_key = d3.version_key, descriptor_digest = d3.descriptor_digest, expected_generation = stale},
                    {operation = "remove", slot = name, expected_generation = stale},
                    {operation = "back", slot = name, expected_generation = stale},
                    {operation = "follow", slot = name, enabled = true, expected_generation = stale},
                } :: {Object}) do
                    test.eq(fault_code(harness.library(workspace, req)), "CONFLICT")
                end
            end
            assert_slot_intact()

            -- Omitted (nil) and explicit valid generations continue to succeed.
            local followed = harness.value(harness.library(workspace, {operation = "follow", slot = name, enabled = true}))
            test.is_true(followed.follow == true)
            test.eq(followed.generation, base_gen + 1)

            local unfollowed = harness.value(harness.library(workspace, {
                operation = "follow", slot = name, enabled = false, expected_generation = base_gen + 1,
            }))
            test.is_false(unfollowed.follow)
            test.eq(unfollowed.generation, base_gen + 2)

            local reverted = harness.value(harness.library(workspace, {
                operation = "back", slot = name, expected_generation = base_gen + 2,
            }))
            test.eq(reverted.phase, "installed")
            test.eq(reverted.applied_digest, v1.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "GenGuard v1")

            local removed = harness.value(harness.library(workspace, {operation = "remove", slot = name}))
            test.eq(removed.phase, "removed")
            test.is_nil((registry.get(ns .. ":app")))

            -- Explicit expected_generation = 0 succeeds on a fresh slot.
            local fresh_name = "genf" .. id:sub(1, 6)
            local fresh_ns = "app." .. fresh_name
            local fresh_art = make_artifact(fresh_ns, "1.0.0", "GenGuard Fresh", source_node)
            assert((share.send(source_node, fresh_art)))
            local fresh_desc: share.Available? = nil
            for _, item in ipairs(share.available(workspace)) do
                if item.origin.node == source_node and item.digest == fresh_art.digest then fresh_desc = item end
            end
            local df = assert(fresh_desc, "fresh artifact must be visible in share.available")
            local proposed = harness.value(harness.library(workspace, {
                operation = "install", slot = fresh_name,
                source_owner = source_node, version_key = df.version_key, descriptor_digest = df.descriptor_digest,
                expected_generation = 0,
            }))
            test.eq(proposed.phase, "waiting for you")
            local cleaned = harness.value(harness.library(workspace, {operation = "remove", slot = fresh_name}))
            test.eq(cleaned.phase, "removed")
        end)
    end)
end

return function(options)
    return replica_fixture.run(test.run_cases(define_tests), sources, options)
end

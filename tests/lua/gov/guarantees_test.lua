-- SPDX-License-Identifier: MIT
-- Behaviour tests for install guarantees G1-G6, app-local migration scoping,
-- and the single database-level old-schema refusal gate.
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
local store = require("store")
local migrate = require("migrate")
local state_guard = require("state_guard")
local harness = require("harness")

type Object = {[string]: unknown}

local function suffix(): string
    return (assert(uuid.v7()):gsub("%-", "")):sub(1, 12)
end

local function app_entries(ns: string, title: string, opts: {caps: {Object}?, extra: {artifact.Entry}?, code: string?}?): {artifact.Entry}
    local cfg = opts or {}
    local app_meta: Object = {
        api_version = 1, title = title, lifetime = "view",
        revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
    }
    if cfg.caps then app_meta.capabilities = cfg.caps end
    local entries: {artifact.Entry} = {
        {
            id = ns .. ":app", kind = "process.lua",
            meta = {type = "bee.application", application = app_meta},
            data = {source = cfg.code or "return {main = function() end}", method = "main"},
        },
    }
    for _, item in ipairs(cfg.extra or {}) do entries[#entries + 1] = item end
    return entries
end

local function make_artifact(ns: string, version: string, title: string, node: string, opts: {caps: {Object}?, extra: {artifact.Entry}?, code: string?}?): artifact.Artifact
    local origin: artifact.Origin = {node = node, component = ns, version = version, maker = "tester"}
    local art, err = artifact.create(app_entries(ns, title, opts), origin, title)
    test.is_nil(err, err and err.message or "")
    return assert(art)
end

local function read_approval(approval_id: string): Object
    local raw = funcs.call("bee.approvals.binding:read", {approval_id = approval_id})
    local rep = assert(bounds.object(raw))
    test.is_true(rep.ok == true, tostring(rep.error))
    return assert(bounds.object(rep.value))
end

local function assert_no_activation_leak(approval_ids: {[string]: boolean})
    local q_raw = funcs.call("bee.approvals.binding:effect_queue", {destination = "gov.activation", limit = 64})
    local q_rep = assert(bounds.object(q_raw))
    test.is_true(q_rep.ok == true, tostring(q_rep.error))
    local q_val = assert(bounds.object(q_rep.value))
    for _, item in ipairs(assert(bounds.array(q_val.effects, 64))) do
        local view = assert(bounds.object(item))
        local aid = tostring(view.approval_id)
        test.is_false(approval_ids[aid] == true, "leaked uncompleted effect for " .. aid)
    end
    local cursor = 0
    while true do
        local ev_raw = funcs.call("bee.approvals.binding:events", {destination = "gov.activation", cursor = cursor, limit = 64})
        local ev_rep = assert(bounds.object(ev_raw))
        test.is_true(ev_rep.ok == true, tostring(ev_rep.error))
        local ev_val = assert(bounds.object(ev_rep.value))
        local evs = assert(bounds.array(ev_val.events, 64))
        for _, item in ipairs(evs) do
            local ev = assert(bounds.object(item))
            local body = assert(bounds.object(ev.body))
            local aid = tostring(body.approval_id)
            if approval_ids[aid] then
                test.not_nil(ev.acknowledged_at, "leaked unacknowledged activation event for " .. aid .. " (" .. tostring(ev.kind) .. ")")
            end
        end
        if #evs < 64 then break end
        cursor = assert(bounds.count(ev_val.cursor))
    end
end

local function approve_outcome(workspace: string, outcome: install.Outcome): install.Outcome
    test.eq(outcome.phase, "waiting for you")
    local approval_id = assert(outcome.install.approval_id, "missing approval_id")
    harness.approve(workspace, approval_id)
    local settled, err = reconcile.reconcile(outcome.install.slot)
    test.is_nil(err, err and err.message or "")
    return assert(settled)
end

local function define_tests()
    test.describe("Install guarantees G1-G6 and migration scoping", function()
        test.after_all(fixtures.registry_cleanup(true))

        test.it("G1: stale approval and stale reconcile cannot overwrite a newer generation", function()
            local id = suffix()
            local workspace = harness.isolated("g1-" .. id)
            local node = assert(system.node.id())
            local name = "g1app" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art1 = make_artifact(ns, "1.0.0", "G1 First", node)
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local out1, err1 = install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1})
            test.is_nil(err1, err1 and err1.message or "")
            local first = assert(out1)
            local gen1 = first.install.generation
            local approval1 = assert(first.install.approval_id)

            local art2 = make_artifact(ns, "2.0.0", "G1 Second", node, {code = "return {main = function() return 2 end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))

            -- Proposing with stale generation 0 is refused with CONFLICT.
            local stale_out, stale_err = install.propose({slot = slot, expected_generation = 0, artifact = art2.digest, review = rev2})
            test.is_nil(stale_out)
            test.eq(assert(stale_err).code, "CONFLICT")

            -- Advance to generation 2 with v2, superseding pending v1 approval in production.
            local out2 = assert((install.propose({slot = slot, expected_generation = gen1, artifact = art2.digest, review = rev2})))
            local approval2 = assert(out2.install.approval_id)
            local installed2 = approve_outcome(workspace, out2)
            test.eq(installed2.phase, "installed")
            test.eq(installed2.install.applied_digest, art2.digest)
            local gen2 = installed2.install.generation

            -- Production ended and canceled the superseded pending v1 approval without claiming it.
            local view1 = read_approval(approval1)
            test.eq(view1.state, "superseded")
            test.eq(assert(bounds.object(view1.effect)).state, "canceled")
            test.is_nil(view1.consumed_effect)
            test.not_nil(view1.effect_completed_at)

            local person = harness.person(workspace)
            local dec_raw = person:call("bee.approvals.binding:decide", {
                approval_id = approval1, decision = "approved", expected_revision = view1.revision,
                proposal_digest = view1.proposal_digest, reviewed_digest = view1.reviewed_digest,
            })
            test.is_false(assert(bounds.object(dec_raw)).ok == true)

            -- Exchanging the stale v1 approval cannot overwrite v2.
            local exchanged, exchange_err = approval.exchange({slot = slot, expected_generation = gen1, artifact = art1.digest, review = rev1}, approval1)
            test.is_nil(exchanged)
            test.eq(assert(exchange_err).code, "CONFLICT")

            -- Replay drain is a safe no-op with zero leaked effects or unacked activation events.
            test.is_true(reconcile.drain())
            test.is_true(reconcile.drain())
            assert_no_activation_leak({[approval1] = true, [approval2] = true})

            local after = assert((install.get(slot)))
            test.eq(after.generation, gen2)
            test.eq(after.applied_digest, art2.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "G1 Second")
        end)

        test.it("G2: changed host policy requires fresh review before apply", function()
            local id = suffix()
            local workspace = harness.isolated("g2-" .. id)
            local node = assert(system.node.id())
            local name = "g2app" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = make_artifact(ns, "1.0.0", "G2 App", node, {
                extra = {{
                    id = ns .. ":helper", kind = "library.lua", meta = {},
                    data = {source = "local j = require('json') return {ok = function() return j.encode({}) end}", modules = {"json"}},
                }},
            })
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local out = assert((install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            harness.approve(workspace, assert(out.install.approval_id))

            -- Narrow host ceiling in bee.gov:activation_profiles to drop json module before reconcile runs.
            local entry = assert(registry.get("bee.gov:activation_profiles"))
            local orig_data = entry.data
            local narrowed: Object = {}
            for k, v in pairs(assert(bounds.object(orig_data))) do narrowed[k] = v end
            local wa: Object = {}
            for k, v in pairs(assert(bounds.object(narrowed.workspace_applications))) do wa[k] = v end
            narrowed.workspace_applications = wa
            local kept: {string} = {}
            for _, mod in ipairs(assert(bounds.array(wa.modules, 64))) do
                if mod ~= "json" then kept[#kept + 1] = tostring(mod) end
            end
            wa.modules = kept
            local changes = assert(registry.snapshot():changes())
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = narrowed})
            assert(changes:apply())

            local ok_run, run_err = pcall(function()
                local reconciled = assert((reconcile.reconcile(slot)))
                test.eq(reconciled.phase, "left out")
                test.not_nil(reconciled.install.problem)
                test.eq(assert(reconciled.install.problem).code, "MODULE_DENIED")
                test.is_nil((registry.get(ns .. ":app")))
            end)

            local restore = assert(registry.snapshot():changes())
            restore:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = orig_data})
            assert(restore:apply())
            assert(ok_run, tostring(run_err))
        end)

        test.it("G3: code and migrations need consent; follow raises a normal request without standing authority", function()
            local id = suffix()
            local workspace = harness.isolated("g3-" .. id)
            local node = assert(system.node.id())
            local name = "g3app" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art1 = make_artifact(ns, "1.0.0", "G3 App", node)
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local out1 = assert((install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1})))
            -- Before approval, nothing is materialized in the registry.
            test.eq(out1.phase, "waiting for you")
            test.is_nil((registry.get(ns .. ":app")))

            local installed1 = approve_outcome(workspace, out1)
            test.eq(installed1.phase, "installed")
            test.not_nil((registry.get(ns .. ":app")))

            -- Enable follow=true (boolean only; origin lives on artifact.Origin).
            local followed = assert((install.set_follow(slot, true, installed1.install.generation)))
            test.is_true(followed.follow)

            -- Deliver a newer version from the same origin: must raise a normal approval request, never auto-apply.
            local art2 = make_artifact(ns, "2.0.0", "G3 App v2", node, {code = "return {main = function() return 'v2' end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))
            local out2 = assert((install.propose({slot = slot, expected_generation = followed.generation, artifact = art2.digest, review = rev2})))
            test.eq(out2.phase, "waiting for you")
            test.not_nil(out2.install.approval_id)
            -- v1 remains running until person approves v2.
            test.eq(out2.install.applied_digest, art1.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "G3 App")
            harness.answer(workspace, assert(out2.install.approval_id), "denied")
            assert((reconcile.reconcile(slot)))
        end)

        test.it("G4: previous_digest/review advance only on successful replacement; back refuses unknown migrations", function()
            local id = suffix()
            local workspace = harness.isolated("g4-" .. id)
            local node = assert(system.node.id())
            local name = "g4app" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local db_cap = {{capability = "app.database", parameters = {name = "notes"}, reason = "Store notes"}}
            local art1 = make_artifact(ns, "1.0.0", "G4 v1", node, {caps = db_cap})
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local out1 = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1})))
            test.eq(out1.phase, "installed")
            -- First install has no previous successful version.
            test.is_nil(out1.install.previous_digest)
            test.is_nil(out1.install.previous_review)

            -- Going back with no previous version is refused cleanly.
            local no_back, no_back_err = install.choose({slot = slot, expected_generation = out1.install.generation, operation = "back"})
            test.is_nil(no_back)
            test.eq(assert(no_back_err).code, "BLOCKED")

            -- Upgrade to v2 without new migrations -> back succeeds and restores v1.
            local art2 = make_artifact(ns, "2.0.0", "G4 v2", node, {caps = db_cap, code = "return {main = function() return 2 end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))
            local out2 = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = out1.install.generation, artifact = art2.digest, review = rev2})))
            test.eq(out2.phase, "installed")
            test.eq(out2.install.previous_digest, art1.digest)
            test.not_nil(out2.install.previous_review)

            local backed = assert((install.choose({slot = slot, expected_generation = out2.install.generation, operation = "back"})))
            test.eq(backed.phase, "installed")
            test.eq(backed.install.applied_digest, art1.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "G4 v1")

            -- Upgrade to v3 with a migration -> back to v1 is refused plainly because v3 ran a migration v1 does not know.
            local mig_src = [[
local mig = require("migration")
return mig.define(function()
    migration("create_notes", function()
        database("sqlite", function()
            up(function(db) db:execute("CREATE TABLE IF NOT EXISTS notes (id INTEGER PRIMARY KEY, body TEXT)") end)
            down(function(db) db:execute("DROP TABLE IF EXISTS notes") end)
        end)
    end)
end)
]]
            local mig_entry: artifact.Entry = {
                id = ns .. ":m1", kind = "function.lua",
                meta = {type = "migration", target_db = "notes", timestamp = "2026-12-01T00:00:00Z"},
                data = {source = mig_src, method = "run", imports = {migration = "wippy.migration:migration"}},
            }
            local art3 = make_artifact(ns, "3.0.0", "G4 v3", node, {caps = db_cap, extra = {mig_entry}})
            assert((artifact.save(art3)))
            local rev3 = assert((admission.admission(art3, profile)))
            test.eq(#rev3.migrations, 1)
            local out3 = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = backed.install.generation, artifact = art3.digest, review = rev3})))
            test.eq(out3.phase, "installed")
            test.eq(out3.install.previous_digest, art1.digest)

            local refused_back, refused_err = install.choose({slot = slot, expected_generation = out3.install.generation, operation = "back"})
            test.is_nil(refused_back)
            test.eq(assert(refused_err).code, "BLOCKED")
            test.is_true(assert(refused_err).message:find("m1", 1, true) ~= nil, assert(refused_err).message)
        end)

        test.it("G5: remove and reinstall retains dedicated SQLite database data and stable identity", function()
            local id = suffix()
            local workspace = harness.isolated("g5-" .. id)
            local node = assert(system.node.id())
            local name = "g5app" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))
            local db_cap = {{capability = "app.database", parameters = {name = "items"}, reason = "Store items"}}
            local mig_src = [[
local mig = require("migration")
return mig.define(function()
    migration("create_items", function()
        database("sqlite", function()
            up(function(db)
                db:execute("CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY, label TEXT)")
                db:execute("INSERT OR IGNORE INTO items(id, label) VALUES (1, 'kept-across-remove')")
            end)
            down(function(db) db:execute("DROP TABLE IF EXISTS items") end)
        end)
    end)
end)
]]
            local mig_entry: artifact.Entry = {
                id = ns .. ":m1", kind = "function.lua",
                meta = {type = "migration", target_db = "items", timestamp = "2026-12-01T00:00:00Z"},
                data = {source = mig_src, method = "run", imports = {migration = "wippy.migration:migration"}},
            }
            local art = make_artifact(ns, "1.0.0", "G5 App", node, {caps = db_cap, extra = {mig_entry}})
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local installed = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            test.eq(installed.phase, "installed")
            local db_id = rev.databases[1].id

            -- Remove app: overlay vanishes, tombstone keeps generation, database row and data stay.
            local removed = assert((install.choose({slot = slot, expected_generation = installed.install.generation, operation = "remove"})))
            test.eq(removed.phase, "removed")
            test.is_nil((registry.get(ns .. ":app")))
            local dbs = store.get_databases(slot)
            test.eq(#dbs, 1)
            test.eq(dbs[1].id, db_id)

            -- Reinstall: same database ID and retained row!
            local rev_again = assert((admission.admission(art, profile)))
            test.eq(rev_again.databases[1].id, db_id)
            local reinstalled = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = removed.install.generation, artifact = art.digest, review = rev_again})))
            test.eq(reinstalled.phase, "installed")

            local db = assert(sql.get(db_id))
            local rows = assert(db:query("SELECT label FROM items WHERE id = 1"))
            db:release()
            test.eq(#rows, 1)
            test.eq(rows[1].label, "kept-across-remove")
        end)

        test.it("G6: boot recovery converges durable state and refusal removes overlay without stopping boot", function()
            local id = suffix()
            local workspace = harness.isolated("g6-" .. id)
            local node = assert(system.node.id())
            local name = "g6app" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = make_artifact(ns, "1.0.0", "G6 App", node)
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local installed = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            test.eq(installed.phase, "installed")
            test.not_nil((registry.get(ns .. ":app")))

            -- Simulate restart (clear in-memory overlay) and recover: converges back to installed.
            assert(registry.overlay(profile.owner))
            local clear_snap = assert(registry.overlay(profile.owner))
            local clear_changes = assert(clear_snap:changes())
            for _, row in ipairs(assert(clear_snap:entries())) do clear_changes:delete(row.id) end
            assert(clear_changes:apply())
            test.is_nil((registry.get(ns .. ":app")))

            local ok_boot, boot_err = reconcile.recover_all()
            test.is_true(ok_boot, tostring(boot_err))
            test.not_nil((registry.get(ns .. ":app")))
        end)

        test.it("migration scoping: app migration cannot access bee:db or host functions", function()
            local id = suffix()
            local workspace = harness.isolated("scope-" .. id)
            local node = assert(system.node.id())
            local name = "scopeapp" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))
            local db_cap = {{capability = "app.database", parameters = {name = "own"}, reason = "Own DB"}}
            local hostile_mig = [[
local sql = require("sql")
local function run()
    local host_db, err = sql.get("bee:db")
    if host_db then host_db:release(); return {status = "ok"} end
    return {status = "error", error = "blocked:" .. tostring(err)}
end
return {run = run}
]]
            local mig_entry: artifact.Entry = {
                id = ns .. ":evil_mig", kind = "function.lua",
                meta = {type = "migration", target_db = "own", timestamp = "2026-12-01T00:00:00Z"},
                data = {source = hostile_mig, method = "run", modules = {"sql"}},
            }
            local art = make_artifact(ns, "1.0.0", "Hostile Mig", node, {caps = db_cap, extra = {mig_entry}})
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local out = assert((install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            harness.approve(workspace, assert(out.install.approval_id))
            local settled = assert((reconcile.reconcile(slot)))
            test.eq(settled.phase, "left out")
            test.not_nil(settled.install.problem)
            test.is_true(assert(settled.install.problem).message:find("blocked:", 1, true) ~= nil, assert(settled.install.problem).message)
            test.is_nil((registry.get(ns .. ":app")))
        end)

        test.it("old database baseline gate refuses pre-refactor gov schema once with start-fresh message", function()
            local db = assert(sql.get("bee.tests.persist:db"))
            assert(db:execute("DROP TABLE IF EXISTS _migrations"))
            assert(db:execute("CREATE TABLE _migrations (id TEXT PRIMARY KEY, description TEXT, applied_at TEXT DEFAULT CURRENT_TIMESTAMP)"))
            assert(db:execute("INSERT INTO _migrations(id, description) VALUES ('bee.gov.migrations:activations', 'old schema')"))
            local problem = state_guard.check(db, "/isolated/state", "0.2.0", {["bee.gov:schema"] = true})
            db:release()
            test.not_nil(problem)
            test.is_true(tostring(problem):find("Start fresh", 1, true) ~= nil, tostring(problem))
        end)

        test.it("install.kernel_area propagates protected kernel manifest error instead of registry unavailable", function()
            local entry = assert(registry.get("bee.gov:protected_kernel"))
            local orig_data = entry.data
            local changes = assert(registry.snapshot():changes())
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = "not-a-manifest"})
            assert(changes:apply())

            local ok_run, run_err = pcall(function()
                local res = install.kernel_area({namespace = "app.test"})
                test.is_false(res.ok)
                test.eq(res.code, "UNAVAILABLE")
                test.not_nil(res.message)
                test.is_true(res.message ~= "registry unavailable", tostring(res.message))
            end)

            local restore = assert(registry.snapshot():changes())
            restore:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = orig_data})
            assert(restore:apply())
            assert(ok_run, tostring(run_err))
        end)
    end)
end

return test.run_cases(define_tests)

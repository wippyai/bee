-- SPDX-License-Identifier: MIT
-- Concurrency, fencing, crash recovery, authority, and rejection tests for gov
-- slot mutations and reconciliation.
local test = require("test")
local fixtures = require("fixtures")
local funcs = require("funcs")
local registry = require("registry")
local system = require("system")
local uuid = require("uuid")
local bounds = require("bounds")
local artifact = require("artifact")
local admission = require("admission")
local install = require("install")
local reconcile = require("reconcile")
local approval = require("approval")
local store = require("store")
local materialize = require("materialize")
local migrate = require("migrate")
local harness = require("harness")

type Object = {[string]: unknown}

local function shallow_copy(src: unknown): Object
    local out: Object = {}
    for k, v in pairs(assert(bounds.object(src))) do out[k] = v end
    return out
end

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

local function approve_outcome(workspace: string, outcome: install.Outcome, opts: Object?): install.Outcome
    test.eq(outcome.phase, "waiting for you")
    local approval_id = assert(outcome.install.approval_id, "missing approval_id")
    harness.approve(workspace, approval_id)
    local settled, err = reconcile.reconcile(outcome.install.slot, opts :: any)
    test.is_nil(err, err and err.message or "")
    return assert(settled)
end

local function make_clock(start_ms: integer): (() -> integer, (integer) -> ())
    local current = start_ms
    return function(): integer return current end, function(delta: integer) current = current + delta end
end

local function mock_executor(read_reply: unknown): funcs.Executor
    return ({
        call = function(_self: unknown, target: string, _req: unknown): (unknown, unknown)
            if target == "bee.approvals.binding:read" then return read_reply, nil end
            return {ok = false, error = {code = "UNEXPECTED", message = "unexpected call " .. target}}, nil
        end,
    } :: any) :: funcs.Executor
end

local function define_tests()
    test.describe("Gov slot fencing, crash recovery, authority, and approval exchange", function()
        local cleanup = fixtures.registry_cleanup(true)
        test.after_each(cleanup)
        test.after_all(cleanup)

        test.it("serializes all slot mutations through durable SQLite leases with crash recovery", function()
            local id = suffix()
            local workspace = harness.isolated("lock-" .. id)
            local node = assert(system.node.id())
            local name = "lockapp" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))
            local clock, advance = make_clock(100000)

            local art = make_artifact(ns, "1.0.0", "Lock App", node)
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))

            -- Hold durable lease as an independent writer.
            local lease1, lerr1 = store.acquire_slot(slot, "other_worker", {now_ms = clock, ttl_ms = 5000})
            test.is_nil(lerr1, lerr1 and lerr1.message or "")
            local held = assert(lease1)
            test.eq(held.fence, 1)
            test.is_false(held.recovered)

            -- Every slot writer blocks with BUSY while another process holds the durable lease.
            local p_out, p_err = install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev}, {now_ms = clock})
            test.is_nil(p_out); test.eq(assert(p_err).code, "BUSY")

            local r_out, r_err = reconcile.reconcile(slot, {now_ms = clock})
            test.is_nil(r_out); test.eq(assert(r_err).code, "BUSY")

            local rm_out, rm_err = install.choose({slot = slot, expected_generation = 0, operation = "remove"}, {now_ms = clock})
            test.is_nil(rm_out); test.eq(assert(rm_err).code, "BUSY")

            local bk_out, bk_err = install.choose({slot = slot, expected_generation = 0, operation = "back"}, {now_ms = clock})
            test.is_nil(bk_out); test.eq(assert(bk_err).code, "BUSY")

            local fl_out, fl_err = install.set_follow(slot, true, 0, {now_ms = clock})
            test.is_nil(fl_out); test.eq(assert(fl_err).code, "BUSY")

            local ex_out, ex_err = approval.exchange({slot = slot, expected_generation = 0, artifact = art.digest, review = rev}, nil, {now_ms = clock})
            test.is_nil(ex_out); test.eq(assert(ex_err).code, "BUSY")

            -- Advance past TTL to simulate crash recovery; fence increments strictly.
            advance(6000)
            local lease2, lerr2 = store.acquire_slot(slot, "recovery_writer", {now_ms = clock, ttl_ms = 5000})
            test.is_nil(lerr2, lerr2 and lerr2.message or "")
            local next_held = assert(lease2)
            test.eq(next_held.fence, 2)
            test.is_true(next_held.recovered)

            -- Stale holder releasing its expired lease cannot drop the newer holder's lease.
            assert((store.release_slot(held, {now_ms = clock})))
            local ok_f, ferr = store.prove_slot_fence(next_held, nil, {now_ms = clock})
            test.is_true(ok_f, ferr and ferr.message or "")
            assert((store.release_slot(next_held, {now_ms = clock})))

            -- Boot recovery clears abandoned unexpired leases and bumps their fence token.
            local abandoned = assert((store.acquire_slot(slot, "crashed_boot", {ttl_ms = 60000})))
            local ok_boot, boot_err = reconcile.recover_all()
            test.is_true(ok_boot, tostring(boot_err))
            local ok_stale, stale_err = store.prove_slot_fence(abandoned)
            test.is_false(ok_stale)
            test.eq(assert(stale_err).code, "CONFLICT")
        end)

        test.it("fences stale reconcile before migrate and apply when wanted generation is replaced", function()
            local id = suffix()
            local workspace = harness.isolated("stale-mig-" .. id)
            local node = assert(system.node.id())
            local name = "stalemig" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))
            local clock, advance = make_clock(200000)

            local db_cap = {{capability = "app.database", parameters = {name = "data"}, reason = "Store data"}}
            local mig_src = [[
local mig = require("migration")
return mig.define(function()
    migration("stale_v1_table", function()
        database("sqlite", function()
            up(function(db) db:execute("CREATE TABLE IF NOT EXISTS stale_v1 (id INTEGER PRIMARY KEY)") end)
            down(function(db) db:execute("DROP TABLE IF EXISTS stale_v1") end)
        end)
    end)
end)
]]
            local mig_entry: artifact.Entry = {
                id = ns .. ":m_stale", kind = "function.lua",
                meta = {type = "migration", target_db = "data", timestamp = "2026-12-01T00:00:00Z"},
                data = {source = mig_src, method = "run", imports = {migration = "wippy.migration:migration"}},
            }
            local art1 = make_artifact(ns, "1.0.0", "Stale v1", node, {caps = db_cap, extra = {mig_entry}})
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local out1 = assert((install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1}, {now_ms = clock})))
            harness.approve(workspace, assert(out1.install.approval_id))

            local art2 = make_artifact(ns, "2.0.0", "Winner v2", node, {caps = db_cap, code = "return {main = function() return 2 end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))

            -- Pause v1 reconcile right before migrate; let v2 supersede after lease expiry.
            local superseded = false
            local stale_out, stale_err = reconcile.reconcile(slot, {
                now_ms = clock, ttl_ms = 1000,
                before_effect = function(stage: string, _lease: store.SlotLease)
                    if stage == "migrate" and not superseded then
                        superseded = true
                        advance(2000)
                        local out2 = assert((install.propose({slot = slot, expected_generation = out1.install.generation, artifact = art2.digest, review = rev2}, {now_ms = clock})))
                        local installed2 = approve_outcome(workspace, out2, {now_ms = clock})
                        test.eq(installed2.phase, "installed")
                    end
                end,
            })
            test.is_nil(stale_out)
            test.eq(assert(stale_err).code, "CONFLICT")

            -- Verify v1 migration did not run and v2 overlay stayed intact.
            local db_id = rev2.databases[1].id
            local applied = assert((migrate.applied_ids(db_id)))
            test.eq(#applied, 0)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Winner v2")
            local cur = assert((install.get(slot)))
            test.eq(cur.applied_digest, art2.digest)
            local aid1 = assert(out1.install.approval_id)
            local v1_view = read_approval(aid1)
            test.eq(assert(bounds.object(v1_view.effect)).state, "canceled")
            test.not_nil(v1_view.effect_completed_at)
            test.is_true(reconcile.drain())
            assert_no_activation_leak({[aid1] = true})
        end)

        test.it("never clears a newer overlay on CAS conflict or stale fail_slot", function()
            local id = suffix()
            local workspace = harness.isolated("cas-keep-" .. id)
            local node = assert(system.node.id())
            local name = "caskeep" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))
            local clock, advance = make_clock(300000)

            local art1 = make_artifact(ns, "1.0.0", "Old v1", node)
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local out1 = assert((install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1}, {now_ms = clock})))
            harness.approve(workspace, assert(out1.install.approval_id))

            local art2 = make_artifact(ns, "2.0.0", "Newer v2", node, {code = "return {main = function() return 2 end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))

            -- Case 1: pause right before final commit so CAS hits CONFLICT; v2 overlay must stay live.
            local replaced = false
            local stale_out, stale_err = reconcile.reconcile(slot, {
                now_ms = clock, ttl_ms = 1000,
                before_effect = function(stage: string, _lease: store.SlotLease)
                    if stage == "commit" and not replaced then
                        replaced = true
                        advance(2000)
                        local out2 = assert((install.propose({slot = slot, expected_generation = out1.install.generation, artifact = art2.digest, review = rev2}, {now_ms = clock})))
                        approve_outcome(workspace, out2, {now_ms = clock})
                    end
                end,
            })
            test.is_nil(stale_out)
            test.eq(assert(stale_err).code, "CONFLICT")
            test.not_nil((registry.get(ns .. ":app")))
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Newer v2")
            local aid1 = assert(out1.install.approval_id)
            test.eq(assert(bounds.object(read_approval(aid1).effect)).state, "canceled")
            test.not_nil(read_approval(aid1).effect_completed_at)

            -- Case 2: pause right before fail_slot clear when v3 fails apply after v4 replaces it.
            local art3 = make_artifact(ns, "3.0.0", "Failing v3", node, {code = "return {main = function() return 3 end}"})
            assert((artifact.save(art3)))
            local rev3 = assert((admission.admission(art3, profile)))
            local cur = assert((install.get(slot)))
            local out3 = assert((install.propose({slot = slot, expected_generation = cur.generation, artifact = art3.digest, review = rev3}, {now_ms = clock})))
            harness.approve(workspace, assert(out3.install.approval_id))

            local art4 = make_artifact(ns, "4.0.0", "Winner v4", node, {code = "return {main = function() return 4 end}"})
            assert((artifact.save(art4)))
            local rev4 = assert((admission.admission(art4, profile)))

            local replaced2 = false
            local fail_out, fail_err = reconcile.reconcile(slot, {
                now_ms = clock, ttl_ms = 1000,
                apply_overlay = function(): (boolean, admission.Refusal?)
                    return false, admission.refusal("APPLY_FAILED", slot.name, "injected apply error")
                end,
                before_effect = function(stage: string, _lease: store.SlotLease)
                    if stage == "fail_clear" and not replaced2 then
                        replaced2 = true
                        advance(2000)
                        local out4 = assert((install.propose({slot = slot, expected_generation = out3.install.generation, artifact = art4.digest, review = rev4}, {now_ms = clock})))
                        approve_outcome(workspace, out4, {now_ms = clock})
                    end
                end,
            })
            test.is_nil(fail_out)
            test.eq(assert(fail_err).code, "CONFLICT")
            test.not_nil((registry.get(ns .. ":app")))
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Winner v4")
            local aid3 = assert(out3.install.approval_id)
            test.eq(assert(bounds.object(read_approval(aid3).effect)).state, "canceled")
            test.not_nil(read_approval(aid3).effect_completed_at)
            test.is_true(reconcile.drain())
            assert_no_activation_leak({[aid1] = true, [aid3] = true})
        end)

        test.it("fails closed on clear errors in remove, fail_slot, and migration staging", function()
            local id = suffix()
            local workspace = harness.isolated("clr-" .. id)
            local node = assert(system.node.id())
            local name = "clrapp" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = make_artifact(ns, "1.0.0", "Clear App", node)
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local installed = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            test.eq(installed.phase, "installed")

            local failing_clear = function(owner: string): (boolean, admission.Refusal?)
                return false, admission.refusal("APPLY_FAILED", owner, "injected clear failure")
            end

            -- Remove must fail closed when clear fails, keep applied_digest, and leave backlog true.
            local rm_out, rm_err = install.choose(
                {slot = slot, expected_generation = installed.install.generation, operation = "remove"},
                {clear_overlay = failing_clear})
            test.is_nil(rm_out)
            test.eq(assert(rm_err).code, "APPLY_FAILED")
            local stuck = assert((install.get(slot)))
            test.is_nil(stuck.wanted_digest)
            test.eq(stuck.applied_digest, art.digest)
            test.not_nil(stuck.problem)
            test.is_true(reconcile.backlog())

            -- Drain retries and converges cleanly once overlay clear succeeds.
            test.is_true(reconcile.drain())
            local cleaned = assert((install.get(slot)))
            test.is_nil(cleaned.wanted_digest)
            test.is_nil(cleaned.applied_digest)
            test.is_nil(cleaned.problem)
            test.is_nil((registry.get(ns .. ":app")))

            -- Migration staging cleanup failure must fail closed.
            local db_cap = {{capability = "app.database", parameters = {name = "mclear"}, reason = "Store"}}
            local mig_src = [[
local mig = require("migration")
return mig.define(function()
    migration("noop_tbl", function()
        database("sqlite", function()
            up(function(db) db:execute("CREATE TABLE IF NOT EXISTS noop_tbl (id INTEGER PRIMARY KEY)") end)
            down(function(db) db:execute("DROP TABLE IF EXISTS noop_tbl") end)
        end)
    end)
end)
]]
            local mig_art = make_artifact(ns, "2.0.0", "Mig Clear", node, {
                caps = db_cap,
                extra = {{
                    id = ns .. ":m_clr", kind = "function.lua",
                    meta = {type = "migration", target_db = "mclear", timestamp = "2026-12-01T00:00:00Z"},
                    data = {source = mig_src, method = "run", imports = {migration = "wippy.migration:migration"}},
                }},
            })
            local mig_rev = assert((admission.admission(mig_art, profile)))
            local ok_m, merr = migrate.run(mig_art, mig_rev, {clear_stage = failing_clear})
            materialize.clear(profile.owner .. ".migrations")
            test.is_false(ok_m)
            test.eq(assert(merr).code, "APPLY_FAILED")
        end)

        test.it("fails closed when persisted review is missing, malformed, or mismatched", function()
            local id = suffix()
            local workspace = harness.isolated("rev-" .. id)
            local node = assert(system.node.id())
            local name = "revapp" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = make_artifact(ns, "1.0.0", "Review App", node)
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local installed = approve_outcome(workspace, assert(install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            test.eq(installed.phase, "installed")

            -- Corrupt persisted review to NULL: reconcile must refuse and clear overlay rather than bypassing review.
            local db = assert((store.open()))
            assert(db:execute("UPDATE gov_install SET review = NULL WHERE workspace = ? AND slot = ?", {workspace, name}))
            db:release()
            local missing_out = assert((reconcile.reconcile(slot)))
            test.eq(missing_out.phase, "left out")
            test.eq(assert(missing_out.install.problem).code, "REVIEW_MISSING")
            test.is_nil((registry.get(ns .. ":app")))

            -- Corrupt persisted review to invalid JSON: fail closed with INVALID.
            db = assert((store.open()))
            assert(db:execute("UPDATE gov_install SET review = '{not-json' WHERE workspace = ? AND slot = ?", {workspace, name}))
            db:release()
            local bad_json_out = assert((reconcile.reconcile(slot)))
            test.eq(bad_json_out.phase, "left out")
            test.eq(assert(bad_json_out.install.problem).code, "INVALID")
            test.is_nil((registry.get(ns .. ":app")))

            -- Mismatched artifact digest in review: fail closed with INVALID.
            local other = make_artifact(ns, "2.0.0", "Other App", node, {code = "return {main = function() return 9 end}"})
            assert((artifact.save(other)))
            local other_rev = assert((admission.admission(other, profile)))
            local cur = assert((install.get(slot)))
            assert((store.cas_install(slot, cur.generation, {
                wanted_digest = art.digest, set_wanted = true,
                review = other_rev, set_review = true,
                approval_id = nil, set_approval = true,
                problem = nil, set_problem = true,
            })))
            local mismatch_out = assert((reconcile.reconcile(slot)))
            test.eq(mismatch_out.phase, "left out")
            test.eq(assert(mismatch_out.install.problem).code, "INVALID")
            test.is_nil((registry.get(ns .. ":app")))
        end)

        test.it("fails closed on malformed host activation authority and malformed approval authority", function()
            local id = suffix()
            local workspace = harness.isolated("auth-" .. id)
            local node = assert(system.node.id())
            local name = "authapp" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = make_artifact(ns, "1.0.0", "Auth App", node)
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local proposed = assert((install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            local aid = assert(proposed.install.approval_id)
            local gen = proposed.install.generation

            -- Malformed approval authority replies must fail closed.
            local _, rev_digest = admission.encode_review(rev)
            local valid_prop: Object = {
                ref = "bee.gov:establish-overlay", revision = assert(rev_digest), input_digest = assert(rev_digest),
                payload = {workspace_id = workspace, overlay_owner = profile.owner, source_workspace = name, artifact_digest = art.digest, install_generation = gen},
            }
            local bad_replies: {unknown} = {
                {ok = true, value = {approval_id = aid, workspace_id = workspace, proposal_digest = string.rep("a", 64), state = "bogus"}},
                {ok = true, value = {approval_id = aid, workspace_id = "other-ws", proposal_digest = string.rep("a", 64), state = "decided", decision = "approved", owner_incarnation = 1}},
                {ok = true, value = {
                    approval_id = aid, workspace_id = workspace, proposal_digest = string.rep("a", 64),
                    state = "decided", decision = "approved", owner_incarnation = 1,
                    proposal = {ref = "bee.gov:establish-overlay", revision = string.rep("b", 64), input_digest = string.rep("b", 64), payload = {workspace_id = workspace, overlay_owner = profile.owner, source_workspace = name, artifact_digest = art.digest}},
                }},
                {ok = true, value = {
                    approval_id = aid, workspace_id = workspace, proposal_digest = string.rep("a", 64),
                    state = "decided", decision = "approved", owner_incarnation = 0, proposal = valid_prop,
                }},
                {ok = true, value = {
                    approval_id = aid, workspace_id = workspace, proposal_digest = string.rep("a", 64),
                    state = "decided", decision = "approved", owner_incarnation = 1,
                    consumed_effect = "gov:other-effect", proposal = valid_prop,
                }},
            }
            for _, reply in ipairs(bad_replies) do
                local out, err = reconcile.reconcile(slot, {executor = mock_executor(reply)})
                test.is_nil(out)
                test.not_nil(err)
                test.is_true(assert(err).code == "INVALID" or assert(err).code == "CONFLICT", assert(err).code)
                test.is_nil((registry.get(ns .. ":app")))
            end

            -- Malformed host activation_profiles authority must fail closed.
            local entry = assert(registry.get("bee.gov:activation_profiles"))
            local orig_data = entry.data
            local broken = shallow_copy(orig_data)
            broken.profiles = "not-a-list"
            local changes = assert(registry.snapshot():changes())
            changes:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = broken})
            assert(changes:apply())

            local ok_check, check_err = pcall(function()
                local prof, perr = admission.profile_for(workspace, name, node)
                test.is_nil(prof)
                test.eq(assert(perr).code, "INVALID")
            end)

            local restore = assert(registry.snapshot():changes())
            restore:update({id = entry.id, kind = entry.kind, meta = entry.meta, data = orig_data})
            assert(restore:apply())
            assert(ok_check, tostring(check_err))

            local still = assert((install.get(slot)))
            test.eq(still.generation, gen)
            test.eq(still.approval_id, aid)
            harness.answer(workspace, aid, "denied")
            assert((reconcile.reconcile(slot)))
        end)

        test.it("matches approval effect_key generation and handles pending rejection without breaking applied version", function()
            local id = suffix()
            local workspace = harness.isolated("rej-" .. id)
            local node = assert(system.node.id())
            local name = "rejapp" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            -- Install v1 and verify approval effect_key matches target generation (1) and completed cleanly.
            local art1 = make_artifact(ns, "1.0.0", "Live v1", node)
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local _, rev1_digest = admission.encode_review(rev1)
            local out1 = assert((install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1})))
            local aid1 = assert(out1.install.approval_id)
            local installed1 = approve_outcome(workspace, out1)
            test.eq(installed1.phase, "installed")
            test.eq(installed1.install.generation, 1)

            local view_raw = funcs.call("bee.approvals.binding:read", {approval_id = aid1})
            local view_rep = assert(bounds.object(view_raw))
            test.is_true(view_rep.ok == true)
            local view = assert(bounds.object(view_rep.value))
            test.eq(view.consumed_effect, approval.effect_key(slot, 1, assert(rev1_digest)))
            test.not_nil(view.effect_completed_at)

            -- Propose v2 on top of live v1, then deny v2.
            local art2 = make_artifact(ns, "2.0.0", "Denied v2", node, {code = "return {main = function() return 2 end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))
            local out2 = assert((install.propose({slot = slot, expected_generation = installed1.install.generation, artifact = art2.digest, review = rev2})))
            local aid2 = assert(out2.install.approval_id)
            local gen2 = out2.install.generation
            harness.answer(workspace, aid2, "denied")

            -- Reconcile settles denial: restores wanted_digest and review to v1, bumps generation, keeps v1 live.
            local rejected = assert((reconcile.reconcile(slot)))
            test.eq(rejected.phase, "left out")
            test.eq(rejected.install.generation, gen2 + 1)
            test.eq(rejected.install.wanted_digest, art1.digest)
            test.eq(rejected.install.applied_digest, art1.digest)
            test.is_nil(rejected.install.approval_id)
            test.eq(assert(rejected.install.problem).code, "DENIED")
            local restored_rev = assert((admission.decode_review(rejected.install.review)))
            test.is_true(admission.review_equal(restored_rev, rev1))
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Live v1")

            -- Boot recovery after simulated restart converges cleanly back to v1 using the restored review.
            local snap = assert(registry.overlay(profile.owner))
            local ch = assert(snap:changes())
            for _, row in ipairs(assert(snap:entries())) do ch:delete(row.id) end
            assert(ch:apply())
            test.is_nil((registry.get(ns .. ":app")))
            local ok_boot, boot_err = reconcile.recover_all()
            test.is_true(ok_boot, tostring(boot_err))
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Live v1")

            -- Fresh slot denial leaves no wanted_digest, no review, and no churn on drain.
            local name_fresh = "freshrej" .. id
            local ns_fresh = "app." .. name_fresh
            local fresh_slot: admission.Slot = {workspace = workspace, name = name_fresh}
            local fresh_prof = assert((admission.profile_for(workspace, name_fresh, node)))
            local art_f = make_artifact(ns_fresh, "1.0.0", "Fresh Denied", node)
            assert((artifact.save(art_f)))
            local rev_f = assert((admission.admission(art_f, fresh_prof)))
            local out_f = assert((install.propose({slot = fresh_slot, expected_generation = 0, artifact = art_f.digest, review = rev_f})))
            harness.answer(workspace, assert(out_f.install.approval_id), "denied")
            local fresh_rej = assert((reconcile.reconcile(fresh_slot)))
            test.eq(fresh_rej.phase, "left out")
            test.is_nil(fresh_rej.install.wanted_digest)
            test.is_nil(fresh_rej.install.review)
            test.is_nil(fresh_rej.install.approval_id)
            test.eq(assert(fresh_rej.install.problem).code, "DENIED")
            local fresh_gen = fresh_rej.install.generation
            test.is_true(reconcile.drain())
            local after_drain = assert((install.get(fresh_slot)))
            test.eq(after_drain.generation, fresh_gen)
            test.is_nil(after_drain.wanted_digest)
        end)

        test.it("blocks time-based takeover while an external effect is active without holding a DB write transaction", function()
            local id = suffix()
            local workspace = harness.isolated("active-eff-" .. id)
            local node = assert(system.node.id())
            local name = "activeeff" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local other_slot: admission.Slot = {workspace = workspace, name = "other" .. id}
            local profile = assert((admission.profile_for(workspace, name, node)))
            local clock, advance = make_clock(400000)

            local art1 = make_artifact(ns, "1.0.0", "Slow v1", node)
            assert((artifact.save(art1)))
            local rev1 = assert((admission.admission(art1, profile)))
            local out1 = assert((install.propose({slot = slot, expected_generation = 0, artifact = art1.digest, review = rev1}, {now_ms = clock, ttl_ms = 1000})))
            local aid1 = assert(out1.install.approval_id)
            harness.approve(workspace, aid1)

            local art2 = make_artifact(ns, "2.0.0", "Competing v2", node, {code = "return {main = function() return 2 end}"})
            assert((artifact.save(art2)))
            local rev2 = assert((admission.admission(art2, profile)))

            local checked_during_effect = false
            local installed1, rerr = reconcile.reconcile(slot, {
                now_ms = clock, ttl_ms = 1000,
                apply_overlay = function(a: artifact.Artifact, r: admission.Review, g: integer, appr: string, wf: Object?): (boolean, admission.Refusal?)
                    checked_during_effect = true
                    -- Advance well past TTL while slow external apply is actively running.
                    advance(10000)
                    local steal_l, steal_err = store.acquire_slot(slot, "stealer", {now_ms = clock, ttl_ms = 1000})
                    test.is_nil(steal_l)
                    test.eq(assert(steal_err).code, "BUSY")
                    local p_out, p_err = install.propose({slot = slot, expected_generation = out1.install.generation, artifact = art2.digest, review = rev2}, {now_ms = clock, ttl_ms = 1000})
                    test.is_nil(p_out); test.eq(assert(p_err).code, "BUSY")
                    local rm_out, rm_err = install.choose({slot = slot, expected_generation = out1.install.generation, operation = "remove"}, {now_ms = clock, ttl_ms = 1000})
                    test.is_nil(rm_out); test.eq(assert(rm_err).code, "BUSY")
                    local bk_out, bk_err = install.choose({slot = slot, expected_generation = out1.install.generation, operation = "back"}, {now_ms = clock, ttl_ms = 1000})
                    test.is_nil(bk_out); test.eq(assert(bk_err).code, "BUSY")
                    local fl_out, fl_err = install.set_follow(slot, true, out1.install.generation, {now_ms = clock, ttl_ms = 1000})
                    test.is_nil(fl_out); test.eq(assert(fl_err).code, "BUSY")
                    local rc_out, rc_err = reconcile.reconcile(slot, {now_ms = clock, ttl_ms = 1000})
                    test.is_nil(rc_out); test.eq(assert(rc_err).code, "BUSY")
                    -- Main DB write transaction is NOT held during external work: another slot can write freely.
                    local other_row, other_err = store.cas_install(other_slot, 0, {follow = true, set_follow = true})
                    test.not_nil(other_row, other_err and other_err.message or "")
                    return materialize.apply(a, r, g, appr, wf)
                end,
            })
            test.is_true(checked_during_effect)
            test.is_nil(rerr, rerr and rerr.message or "")
            test.eq(assert(installed1).phase, "installed")
            test.eq(assert(installed1).install.applied_digest, art1.digest)
            test.eq(assert(registry.get(ns .. ":app")).meta.application.title, "Slow v1")
            assert_no_activation_leak({[aid1] = true})

            -- Crash mid-effect: expired lease with effect_active=1 resists time-based takeover
            -- until exclusive startup recovery (recover_all) clears it and bumps the fence.
            local crashed = assert((store.acquire_slot(slot, "crashed_effect", {now_ms = clock, ttl_ms = 1000})))
            local ok_pin, pin_err = store.prove_slot_fence(crashed, nil, {now_ms = clock, ttl_ms = 1000, effect_active = true})
            test.is_true(ok_pin, pin_err and pin_err.message or "")
            advance(60000)
            local blocked, b_err = store.acquire_slot(slot, "would_steal", {now_ms = clock, ttl_ms = 1000})
            test.is_nil(blocked)
            test.eq(assert(b_err).code, "BUSY")
            local ok_boot, boot_err = reconcile.recover_all()
            test.is_true(ok_boot, tostring(boot_err))
            local ok_stale, stale_err = store.prove_slot_fence(crashed, nil, {now_ms = clock, ttl_ms = 1000})
            test.is_false(ok_stale)
            test.eq(assert(stale_err).code, "CONFLICT")
            local recovered = assert((store.acquire_slot(slot, "after_boot", {now_ms = clock, ttl_ms = 1000})))
            test.is_true(recovered.fence > crashed.fence)
            assert((store.release_slot(recovered, {now_ms = clock})))
        end)

        test.it("settles approved-then-canceled effect and replays drain safely with zero leaks", function()
            local id = suffix()
            local workspace = harness.isolated("canc-eff-" .. id)
            local node = assert(system.node.id())
            local name = "canceff" .. id
            local ns = "app." .. name
            local slot: admission.Slot = {workspace = workspace, name = name}
            local profile = assert((admission.profile_for(workspace, name, node)))

            local art = make_artifact(ns, "1.0.0", "Canceled Effect", node)
            assert((artifact.save(art)))
            local rev = assert((admission.admission(art, profile)))
            local out = assert((install.propose({slot = slot, expected_generation = 0, artifact = art.digest, review = rev})))
            local aid = assert(out.install.approval_id)
            harness.approve(workspace, aid)

            -- Revoke the decision grant so effect transitions to canceled while approval stays decided/approved.
            local g_raw = funcs.call("bee.approvals.binding:grant", {operation = "read", grant_id = aid .. ":grant"})
            local g_val = assert(bounds.object(assert(bounds.object(g_raw)).value))
            local g_row = assert(bounds.object(g_val.grant))
            local r_raw = funcs.call("bee.approvals.binding:grant", {
                operation = "revoke", grant_id = aid .. ":grant",
                expected_revision = g_row.revision, workspace_id = workspace,
            })
            test.is_true(assert(bounds.object(r_raw)).ok == true)

            local settled = assert((reconcile.reconcile(slot)))
            test.eq(settled.phase, "left out")
            test.is_nil(settled.install.approval_id)
            test.eq(assert(settled.install.problem).code, "DENIED")
            test.is_nil((registry.get(ns .. ":app")))

            local view = read_approval(aid)
            test.eq(assert(bounds.object(view.effect)).state, "canceled")
            test.not_nil(view.effect_completed_at)

            test.is_true(reconcile.drain())
            test.is_true(reconcile.drain())
            assert_no_activation_leak({[aid] = true})
        end)
    end)
end

return test.run_cases(define_tests)

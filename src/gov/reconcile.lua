-- SPDX-License-Identifier: MIT
-- Per-slot reconciliation, boot recovery, event-driven wake worker, and
-- headless CLI revert. Serializes across processes via durable slot leases,
-- proves exact reviewed generation and digest before every effect, fails closed
-- on missing review or clear errors, and never clears a newer generation.
local logger = require("logger")
local system = require("system")
local events = require("events")
local fs = require("fs")
local funcs = require("funcs")
local security = require("security")
local registry = require("registry")
local io_mod = require("io")
local bounds = require("bounds")
local worker = require("worker")
local artifact = require("artifact")
local admission = require("admission")
local materialize = require("materialize")
local migrate = require("migrate")
local store = require("store")
local approval = require("approval")
local share = require("share")
local semver = require("semver")
local state_guard = require("state_guard")
local seam = require("seam")

local M = {}
local log = logger:named("bee.gov.reconcile")

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type Outcome = {install: store.InstallRow, phase: "waiting for you" | "installed" | "left out" | "removed"}
type ReconcileOptions = {
    workspace_folder: Object?,
    check_folder: ((string, string) -> boolean)?,
    lease: store.SlotLease?,
    expected_generation: integer?,
    now_ms: store.ClockSource?,
    ttl_ms: integer?,
    executor: funcs.Executor?,
    before_effect: ((string, store.SlotLease) -> ())?,
    clear_overlay: ((string) -> (boolean, Refusal?))?,
    apply_overlay: ((artifact.Artifact, admission.Review, integer, string, Object?) -> (boolean, Refusal?))?,
    run_migrations: ((artifact.Artifact, admission.Review) -> (boolean, Refusal?))?,
}

local function folder_exists(root_ref: string, path: string): boolean
    local vol = fs.get(root_ref)
    if not vol then return false end
    local ok = vol:exists(path)
    return ok == true
end

function M.workspace_folder(workspace_id: string): Object?
    local ref = bounds.object(registry.get("bee.gov:workspace_folder_read_ref"))
    local data = ref and bounds.object(ref.data) or nil
    local raw_target = ref and (ref.resource_ref ~= nil and ref.resource_ref or (data and data.resource_ref)) or nil
    local target = raw_target ~= nil and bounds.id(raw_target) or (not ref and "bee.node.binding:read" or nil)
    local policy = security.policy("bee.node.security:workspace_folder_read_policy")
    local actor = security.new_actor("bee.gov.authoring")
    if not target or not policy or not actor then return nil end
    local raw = funcs.new():with_actor(actor):with_scope(security.new_scope({policy})):call(target, {workspace_id = workspace_id})
    local rep = bounds.object(raw)
    local val = rep and rep.ok == true and bounds.object(rep.value) or nil
    local row = val and bounds.object(val.workspace) or nil
    local root_ref = row and bounds.id(row.root_ref) or nil
    local subpath = row and row.subpath or nil
    if not root_ref or type(subpath) ~= "string" then return nil end
    local root = registry.get(root_ref)
    local root_data = root and bounds.object(root.data) or nil
    if not root or root.kind ~= "fs.directory" or not root_data or type(root_data.directory) ~= "string" then
        return nil
    end
    return {root_ref = root_ref, directory = root_data.directory, base = root_data.base, subpath = subpath}
end

local function resolve_owner(slot: admission.Slot, row: store.InstallRow?): string?
    local owner = admission.overlay_owner(slot.workspace, slot.name)
    if owner then return owner end
    local rev = row and row.review or nil
    if rev and bounds.id((rev :: Object).owner) then return bounds.id((rev :: Object).owner) end
    local app_rev = row and row.applied_review or nil
    if app_rev and bounds.id((app_rev :: Object).owner) then return bounds.id((app_rev :: Object).owner) end
    return nil
end

local function preserve_previous(patch: store.Patch, row: store.InstallRow, wanted: string)
    if row.applied_digest and row.applied_digest ~= wanted and row.applied_review and not row.applied_review_malformed then
        patch.previous_digest = row.applied_digest
        patch.set_previous = true
        patch.previous_review = row.applied_review
        patch.set_previous_review = true
    end
end

local function needs_clear(row: store.InstallRow): boolean
    if row.wanted_digest ~= nil then return false end
    if row.applied_digest ~= nil then return true end
    return row.problem ~= nil and row.problem.code ~= "DENIED"
end

function M.reconcile(slot: admission.Slot, opts: ReconcileOptions?): (Outcome?, Refusal?)
    local cfg = opts or {}
    local lock_opts: store.SlotOptions = {lease = cfg.lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
    local clear_fn = cfg.clear_overlay or materialize.clear
    local apply_fn = cfg.apply_overlay or materialize.apply
    local mig_fn = cfg.run_migrations or migrate.run

    local out, err = store.with_slot_lock(slot, "reconcile", lock_opts, function(lease: store.SlotLease): (Outcome?, Refusal?)
        local fence_opts: store.SlotOptions = {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
        local row, gerr = store.get_install(slot)
        if gerr then return nil, gerr end
        local cur_gen = row and row.generation or 0
        if cfg.expected_generation ~= nil and cur_gen ~= cfg.expected_generation then
            return nil, admission.refusal("CONFLICT", slot.name, "install generation changed before reconcile")
        end

        -- Absent or removed slot: prove fence before clearing, fail closed on clear error.
        if not row or not row.wanted_digest then
            local owner = resolve_owner(slot, row)
            if not owner then
                return nil, admission.refusal("INVALID", slot.name, "slot overlay owner is invalid")
            end
            local empty_expect: store.FenceExpectation = {generation = cur_gen, check_wanted = true, wanted_digest = nil}
            if cfg.before_effect then cfg.before_effect("clear", lease) end
            local ok_clear, clear_err = store.run_slot_effect(lease, empty_expect, fence_opts, function(): (boolean, Refusal?)
                return clear_fn(owner)
            end)
            if not ok_clear then
                local refusal = clear_err or admission.refusal("APPLY_FAILED", owner, "failed to clear overlay")
                if row then
                    store.cas_install(slot, cur_gen, {
                        problem = refusal, set_problem = true, bump_generation = false,
                    }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, check_wanted = true, expected_wanted = nil})
                end
                return nil, refusal
            end
            if row and (row.applied_digest ~= nil or row.applied_review ~= nil or (row.problem ~= nil and row.problem.code ~= "DENIED")) then
                local updated, cas_err = store.cas_install(slot, cur_gen, {
                    applied_digest = nil, set_applied = true,
                    applied_review = nil, set_applied_review = true,
                    problem = nil, set_problem = true,
                    bump_generation = false,
                }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, check_wanted = true, expected_wanted = nil})
                if not updated then return nil, cas_err end
                return {install = updated, phase = "removed"}, nil
            end
            local empty: store.InstallRow = row or {slot = slot, generation = 0, follow = false}
            return {install = empty, phase = "removed"}, nil
        end

        local gen = row.generation
        local wanted = assert(row.wanted_digest)
        local pending_approval = row.approval_id

        local function fail_slot(owner: string?, prob: Refusal, claimed_approval: string?,
            claimed_key: string?, rev_digest: string?): (Outcome?, Refusal?)
            local fail_expect: store.FenceExpectation = {
                generation = gen, check_wanted = true, wanted_digest = wanted,
                check_approval = true, approval_id = pending_approval,
                review_digest = rev_digest,
            }
            if cfg.before_effect then cfg.before_effect("fail_clear", lease) end
            if not owner then
                local ok_f, ferr = store.prove_slot_fence(lease, fail_expect, fence_opts)
                if not ok_f then return nil, ferr end
                return nil, admission.refusal("INVALID", slot.name, "slot overlay owner is invalid")
            end
            local ok_clear, clear_err = store.run_slot_effect(lease, fail_expect, fence_opts, function(): (boolean, Refusal?)
                return clear_fn(owner)
            end)
            if not ok_clear then
                local refusal = clear_err or admission.refusal("APPLY_FAILED", owner, "failed to clear overlay")
                local _, ferr = store.cas_install(slot, gen, {
                    problem = refusal, set_problem = true, bump_generation = false,
                }, {
                    lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
                    check_wanted = true, expected_wanted = wanted,
                    check_approval = true, expected_approval = pending_approval,
                    expected_review_digest = rev_digest,
                })
                if ferr and ferr.code == "CONFLICT" then return nil, ferr end
                return nil, refusal
            end
            local fail_patch: store.Patch = {
                applied_digest = nil, set_applied = true,
                applied_review = nil, set_applied_review = true,
                approval_id = nil, set_approval = true,
                problem = prob, set_problem = true,
                bump_generation = false,
            }
            preserve_previous(fail_patch, row, wanted)
            local updated, cas_err = store.cas_install(slot, gen, fail_patch, {
                lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
                check_wanted = true, expected_wanted = wanted,
                check_approval = true, expected_approval = pending_approval,
                expected_review_digest = rev_digest,
            })
            if not updated then return nil, cas_err end
            if claimed_approval and claimed_key then
                approval.complete(claimed_approval, {ok = false, applied = false, code = prob.code, message = prob.message},
                    cfg.executor, claimed_key, "failed")
            elseif pending_approval then
                approval.cancel(pending_approval, prob.code, cfg.executor)
            end
            return {install = updated, phase = "left out"}, nil
        end

        -- Fail closed if persisted review is missing, malformed, or mismatched with slot/artifact.
        local owner = resolve_owner(slot, row)
        if row.review_malformed then
            return fail_slot(owner, admission.refusal("INVALID", slot.name,
                "persisted review is malformed", "review and approve the installation again"), nil, nil, nil)
        end
        if row.review == nil then
            return fail_slot(owner, admission.refusal("REVIEW_MISSING", slot.name,
                "persisted review is missing", "review and approve the installation again"), nil, nil, nil)
        end
        local expected_rev, rerr = admission.decode_review(row.review)
        if not expected_rev then
            return fail_slot(owner, rerr or admission.refusal("INVALID", slot.name,
                "persisted review is malformed", "review and approve the installation again"), nil, nil, nil)
        end
        owner = owner or expected_rev.owner
        if not admission.review_matches_slot(expected_rev, slot, wanted) then
            return fail_slot(owner, admission.refusal("INVALID", slot.name,
                "persisted review does not match slot or artifact", "review and approve the installation again"), nil, nil, nil)
        end
        local _, expected_review_digest, enc_err = admission.encode_review(expected_rev)
        if not expected_review_digest then
            return fail_slot(owner, enc_err or admission.refusal("INVALID", slot.name, "cannot measure persisted review"), nil, nil, nil)
        end

        local node_id = bounds.id(system.node.id())
        if not node_id then
            return nil, admission.refusal("UNAVAILABLE", slot.name, "local node identity is unavailable")
        end

        local art, aerr = artifact.load(wanted)
        if not art then
            return fail_slot(owner, aerr or admission.refusal("NOT_FOUND", wanted, "wanted artifact missing"), nil, nil, expected_review_digest)
        end

        local ws_folder = cfg.workspace_folder or M.workspace_folder(slot.workspace)
        local profile, perr = admission.profile_for(slot.workspace, slot.name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
        if not profile then
            return fail_slot(owner, perr or admission.refusal("DENIED", slot.name, "profile unavailable"), nil, nil, expected_review_digest)
        end
        owner = profile.owner
        if expected_rev.owner ~= owner or expected_rev.profile ~= profile.id then
            return fail_slot(owner, admission.refusal("POLICY_CHANGED", slot.name,
                "host profile or overlay owner changed since review", "review and approve the updated version"), nil, nil, expected_review_digest)
        end

        -- Check or claim pending approval; denial restores applied state without clearing live overlay.
        local claimed_key: string? = nil
        if pending_approval then
            local ex_out, ex_err, eff_key = approval.exchange(
                {slot = slot, expected_generation = gen, artifact = wanted, review = expected_rev},
                pending_approval,
                {lease = lease, executor = cfg.executor, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, before_effect = cfg.before_effect})
            if not ex_out then return nil, ex_err end
            if ex_out.phase ~= "installed" then return ex_out, nil end
            claimed_key = eff_key
        end

        -- Re-admit against live host ceilings and folders and prove exact review digest equality (G2 & G6).
        local live_review, adm_err = admission.admission(art, profile, {
            workspace_folder = ws_folder, check_folder = cfg.check_folder or folder_exists,
        })
        if not live_review then
            return fail_slot(owner, adm_err or admission.refusal("DENIED", slot.name, "admission refused"),
                pending_approval, claimed_key, expected_review_digest)
        end
        local _, live_review_digest, lenc_err = admission.encode_review(live_review)
        if not live_review_digest or live_review_digest ~= expected_review_digest or not admission.review_equal(live_review, expected_rev) then
            return fail_slot(owner, lenc_err or admission.refusal("POLICY_CHANGED", slot.name,
                "host policy or admission changed since review", "review and approve the updated version"),
                pending_approval, claimed_key, expected_review_digest)
        end

        local effect_expect: store.FenceExpectation = {
            generation = gen, check_wanted = true, wanted_digest = wanted,
            check_approval = true, approval_id = pending_approval,
            review_digest = expected_review_digest,
        }

        -- Persist dedicated SQLite database identities while fenced.
        if #live_review.databases > 0 then
            if cfg.before_effect then cfg.before_effect("save_databases", lease) end
            local ok_dbs, dberr = store.run_slot_effect(lease, effect_expect, fence_opts, function(): (boolean, Refusal?)
                return store.save_databases(slot, live_review.databases)
            end)
            if not ok_dbs then
                if dberr and dberr.code == "CONFLICT" then return nil, dberr end
                return fail_slot(owner, dberr or admission.refusal("UNAVAILABLE", slot.name, "save database identity"),
                    pending_approval, claimed_key, expected_review_digest)
            end
        end

        -- Run app-local migrations while fenced and non-stealable.
        if #live_review.migrations > 0 then
            if cfg.before_effect then cfg.before_effect("migrate", lease) end
            local ok_mig, merr = store.run_slot_effect(lease, effect_expect, fence_opts, function(): (boolean, Refusal?)
                return mig_fn(art, live_review)
            end)
            if not ok_mig then
                if merr and merr.code == "CONFLICT" then return nil, merr end
                return fail_slot(owner, merr or admission.refusal("MIGRATION_FAILED", slot.name, "migration failed"),
                    pending_approval, claimed_key, expected_review_digest)
            end
        end

        -- Materialize overlay into registry while fenced and non-stealable.
        if cfg.before_effect then cfg.before_effect("apply", lease) end
        local ok_mat, mat_err = store.run_slot_effect(lease, effect_expect, fence_opts, function(): (boolean, Refusal?)
            return apply_fn(art, live_review, gen, pending_approval or "reconcile", ws_folder)
        end)
        if not ok_mat then
            if mat_err and mat_err.code == "CONFLICT" then return nil, mat_err end
            return fail_slot(owner, mat_err or admission.refusal("APPLY_FAILED", slot.name, "overlay apply failed"),
                pending_approval, claimed_key, expected_review_digest)
        end

        -- Generation-fenced and lease-fenced commit; never clear overlay on conflict.
        if cfg.before_effect then cfg.before_effect("commit", lease) end
        local patch: store.Patch = {
            applied_digest = wanted, set_applied = true,
            applied_review = live_review, set_applied_review = true,
            approval_id = nil, set_approval = true,
            problem = nil, set_problem = true,
            bump_generation = false,
        }
        preserve_previous(patch, row, wanted)
        local updated, cas_err = store.cas_install(slot, gen, patch, {
            lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
            check_wanted = true, expected_wanted = wanted,
            check_approval = true, expected_approval = pending_approval,
            expected_review_digest = expected_review_digest,
        })
        if not updated then return nil, cas_err end
        if pending_approval then
            approval.complete(pending_approval, {ok = true, applied = true, digest = wanted},
                cfg.executor, claimed_key, "succeeded")
            pcall(events.send, "bee.attention", "install.applied", {workspace_id = slot.workspace, slot = slot.name, artifact = wanted})
        end
        return {install = updated, phase = "installed"}, nil
    end)
    return out :: Outcome?, err
end

-- Shared serialized back/revert implementation (used by install.choose and headless CLI).
function M.back(slot: admission.Slot, expected_generation: integer, opts: ReconcileOptions?): (Outcome?, Refusal?)
    local cfg = opts or {}
    local lock_opts: store.SlotOptions = {lease = cfg.lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
    local out, err = store.with_slot_lock(slot, "back", lock_opts, function(lease: store.SlotLease): (Outcome?, Refusal?)
        local current, gerr = store.get_install(slot)
        if gerr then return nil, gerr end
        if not current then
            return nil, admission.refusal("BLOCKED", slot.name,
                "no previous successfully installed version is available to go back to", "install a version or remove the application")
        end
        if current.generation ~= expected_generation then
            return nil, admission.refusal("CONFLICT", slot.name,
                "install generation changed (expected " .. tostring(expected_generation) .. ", found " .. tostring(current.generation) .. ")")
        end
        if current.previous_review_malformed then
            return nil, admission.refusal("INVALID", slot.name, "stored previous review is malformed")
        end
        if not current.previous_digest or not current.previous_review then
            return nil, admission.refusal("BLOCKED", slot.name,
                "no previous successfully installed version is available to go back to", "install a version or remove the application")
        end
        local prev_rev, rerr = admission.decode_review(current.previous_review)
        if not prev_rev or not admission.review_matches_slot(prev_rev, slot, current.previous_digest) then
            return nil, rerr or admission.refusal("INVALID", slot.name, "stored previous review does not match slot or artifact")
        end
        local owner = resolve_owner(slot, current) or prev_rev.owner
        if prev_rev.owner ~= owner then
            return nil, admission.refusal("INVALID", slot.name, "stored previous review owner is invalid")
        end
        -- G4: refuse plainly when newer version ran migrations absent from the older artifact.
        local dbs, dberr = store.get_databases(slot)
        if dberr then return nil, dberr end
        if #dbs > 0 then
            local ok_prov, prov_err = store.run_slot_effect(lease, {generation = expected_generation},
                {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}, function(): (boolean, Refusal?)
                    return materialize.provide_databases(owner, dbs)
                end)
            if not ok_prov then return nil, prov_err end
            local missing, merr = migrate.missing_for_back(prev_rev, dbs)
            if not missing then return nil, merr end
            if #missing > 0 then
                return nil, admission.refusal("BLOCKED", slot.name,
                    "cannot go back because the newer version ran database migrations absent from the older version: " .. table.concat(missing, ", "),
                    "remove the application or install a newer version that includes those migrations")
            end
        end
        local prev_approval = current.approval_id
        local updated, cas_err = store.cas_install(slot, expected_generation, {
            wanted_digest = current.previous_digest, set_wanted = true,
            review = prev_rev, set_review = true,
            approval_id = nil, set_approval = true,
            problem = nil, set_problem = true,
        }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms})
        if not updated then return nil, cas_err end
        if prev_approval then
            approval.cancel(prev_approval, "superseded", cfg.executor)
        end
        return M.reconcile(slot, {
            workspace_folder = cfg.workspace_folder, check_folder = cfg.check_folder,
            lease = lease, expected_generation = updated.generation,
            now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, executor = cfg.executor,
            before_effect = cfg.before_effect, clear_overlay = cfg.clear_overlay,
            apply_overlay = cfg.apply_overlay, run_migrations = cfg.run_migrations,
        })
    end)
    return out :: Outcome?, err
end

-- Boot recovery: clears abandoned slot leases, restores app DBs, converges wanted and pending-clear slots.
function M.recover_all(): (boolean, string?, {string}?)
    local refused: {string} = {}
    local _, lerr_clear = store.clear_stale_leases()
    if lerr_clear then return false, lerr_clear.message, refused end
    local all_dbs, dberr = store.all_databases()
    if dberr then return false, dberr.message, refused end
    local by_owner: {[string]: {admission.Database}} = {}
    for _, row in ipairs(all_dbs) do
        local owner = admission.overlay_owner(row.workspace, row.slot)
        if owner then
            by_owner[owner] = by_owner[owner] or {}
            table.insert(by_owner[owner], {name = row.name, id = row.id, path = row.path})
        end
    end
    for owner, dbs in pairs(by_owner) do
        local ok_p, perr = materialize.provide_databases(owner, dbs)
        if not ok_p then
            refused[#refused + 1] = owner .. ": " .. (perr and perr.message or "restore databases")
        else
            for _, d in ipairs(dbs) do
                local ids = migrate.applied_ids(d.id) or {}
                pcall(state_guard.prepare, d.id, ids)
            end
        end
    end
    local installs, lerr = store.list_all_installs()
    if not installs then return false, lerr and lerr.message or "read installs", refused end
    for _, row in ipairs(installs) do
        if (row.wanted_digest and not row.approval_id) or needs_clear(row) then
            local out, rerr = M.reconcile(row.slot)
            local label = admission.overlay_owner(row.slot.workspace, row.slot.name) or row.slot.name
            if not out then
                refused[#refused + 1] = label .. ": " .. (rerr and rerr.message or "reconcile error")
            elseif out.phase == "left out" then
                refused[#refused + 1] = label .. ": " .. (out.install.problem and out.install.problem.message or "refused")
            end
        end
    end
    return true, nil, refused
end

-- Check followed slots for strictly newer versions from same origin and file normal approval requests (G3).
local function check_follows()
    local node_id = bounds.id(system.node.id())
    if not node_id then return end
    local installs = store.list_all_installs() or {}
    for _, row in ipairs(installs) do
        if row.follow and row.applied_review and not row.applied_review_malformed and not row.approval_id
            and not (row.problem and row.problem.code == "DENIED") then
            local rev = admission.decode_review(row.applied_review)
            if rev then
                local avail = share.available(row.slot.workspace)
                local best: share.Available? = nil
                for _, item in ipairs(avail) do
                    if item.origin.node == rev.origin.node and item.origin.component == rev.origin.component
                        and item.digest ~= row.applied_digest and item.digest ~= row.wanted_digest then
                        local cmp = semver.compare_application(item.origin.version, rev.origin.version)
                        if cmp ~= nil and cmp > 0 then
                            local better = best == nil
                            if best ~= nil then
                                local bcmp = semver.compare_application(item.origin.version, best.origin.version)
                                better = bcmp ~= nil and bcmp > 0
                            end
                            if better then best = item end
                        end
                    end
                end
                if best then
                    local art = share.read(best.origin.node, best.version_key, best.descriptor_digest)
                    if art and artifact.save(art) then
                        local ws_folder = M.workspace_folder(row.slot.workspace)
                        local profile = admission.profile_for(row.slot.workspace, row.slot.name, art.origin.node,
                            {local_node = node_id, workspace_folder = ws_folder})
                        local next_rev = profile and admission.admission(art, profile, {workspace_folder = ws_folder}) or nil
                        if profile and next_rev then
                            approval.exchange({slot = row.slot, expected_generation = row.generation, artifact = art.digest, review = next_rev}, nil,
                                {policy = profile.approval_policy, prev_review = rev})
                        end
                    end
                end
            end
        end
    end
end

function M.drain(): boolean
    local installs = store.list_all_installs() or {}
    local retry = false
    for _, row in ipairs(installs) do
        if (row.wanted_digest and (row.wanted_digest ~= row.applied_digest or row.approval_id ~= nil)) or needs_clear(row) then
            local out, err = M.reconcile(row.slot)
            if err and err.code ~= "CONFLICT" then retry = true end
            if out and out.phase == "installed" then log:info("Installed", {slot = row.slot.name, digest = row.wanted_digest}) end
        end
    end
    local ok_appr, appr_err = approval.drain_activation()
    if not ok_appr then
        retry = true
        log:warn("Activation approval queue drain incomplete", {cause = appr_err and appr_err.message or "unknown"})
    end
    check_follows()
    return not retry
end

function M.backlog(): boolean
    if seam.call("bee.gov.service.backlog.disabled") == true then return false end
    local installs = store.list_all_installs() or {}
    for _, row in ipairs(installs) do
        if (row.wanted_digest and (row.wanted_digest ~= row.applied_digest or row.approval_id ~= nil or row.follow)) or needs_clear(row) then
            return true
        end
    end
    return approval.has_activation_backlog()
end

function M.recovery_main()
    if seam.call("bee.gov.service.recovery") == false then return end
    local ok, err, refused = M.recover_all()
    if not ok then log:error("Boot recovery failed", {cause = err}); error(tostring(err)) end
    for _, note in ipairs(refused or {}) do log:warn("Application left out on boot", {reason = note}) end
end

function M.worker_main()
    worker.run({name = "bee.gov.activation_worker", demand = true, pass = M.drain})
end

function M.cli_main(args: {string}?)
    local argv = args or {}
    if argv[1] ~= "revert" or not argv[2] then
        io_mod.print("usage: bee gov revert <workspace>/<slot>")
        return
    end
    local ws, name = argv[2]:match("^([^/]+)/(.+)$")
    if not ws or not name then io_mod.print("invalid target; expected <workspace>/<slot>"); return end
    local slot: admission.Slot = {workspace = ws, name = name}
    local row, gerr = store.get_install(slot)
    if gerr then io_mod.print("revert failed: " .. gerr.message); return end
    if not row then io_mod.print("no previous version available for " .. argv[2]); return end
    local out, rerr = M.back(slot, row.generation)
    if not out or out.phase ~= "installed" then
        io_mod.print("revert failed: " .. (rerr and rerr.message or (out and out.install.problem and out.install.problem.message) or "unknown"))
        return
    end
    local rev = out.install.applied_review and admission.decode_review(out.install.applied_review) or nil
    io_mod.print("reverted " .. argv[2] .. " to " .. (rev and rev.origin.version or tostring(out.install.applied_digest)))
end

return M

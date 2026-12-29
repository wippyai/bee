-- SPDX-License-Identifier: MIT
-- Per-slot reconciliation, boot recovery, wake worker and headless revert.
-- Durable slot leases serialize processes; each effect proves the reviewed
-- generation and digest, fails closed on review or clear errors and keeps newer
-- generations.
local logger = require("logger")
local system = require("system")
local events = require("events")
local fs = require("fs")
local funcs = require("funcs")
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
local author = require("author")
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
    -- Reapplies the installed version after a refused later choice.
    restore: boolean?,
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

M.workspace_folder = author.workspace_folder

local function preserve_previous(patch: store.Patch, row: store.InstallRow, wanted: string?)
    if row.applied_digest and row.applied_digest ~= wanted and row.applied_review and not row.applied_review_malformed then
        patch.previous_digest, patch.set_previous = row.applied_digest, true
        patch.previous_review, patch.set_previous_review = row.applied_review, true
    end
end

-- The row asks for something live state lacks; a pending choice asks nothing.
local function needs_work(row: store.InstallRow): boolean
    if row.wanted_digest == nil then
        return row.applied_digest ~= nil or (row.problem ~= nil and row.problem.code ~= "DENIED")
    end
    if row.approval_id ~= nil then return row.approved == true end
    return row.wanted_digest ~= row.applied_digest
end

local function cas_opts_for(lease: store.SlotLease, cfg: ReconcileOptions, exp: store.FenceExpectation): store.SlotOptions
    return {
        lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
        check_wanted = exp.check_wanted, expected_wanted = exp.wanted_digest,
        check_approval = exp.check_approval, expected_approval = exp.approval_id,
        expected_review_digest = exp.review_digest,
    }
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
        local settled, settle_err = store.settle_migrations(slot)
        if not settled then return nil, settle_err end

        -- A refused change leaves the installed version or none.
        if row and row.problem and row.problem.code == "DENIED" and row.wanted_digest == row.applied_digest and not cfg.restore then
            return {install = row, phase = "left out"}, nil
        end

        -- Absent or removed slot: prove the fence before clearing; a clear error fails closed.
        if not row or not row.wanted_digest then
            local owner = admission.resolve_owner(slot, row and row.review, row and row.applied_review)
            if not owner then return nil, admission.refusal("INVALID", slot.name, "slot overlay owner is invalid") end
            local empty_exp: store.FenceExpectation = {generation = cur_gen, check_wanted = true, wanted_digest = nil}
            local empty_cas = cas_opts_for(lease, cfg, empty_exp)
            if cfg.before_effect then cfg.before_effect("clear", lease) end
            local ok_clear, clear_err = store.run_slot_effect(lease, empty_exp, fence_opts, function(): (boolean, Refusal?)
                return clear_fn(owner)
            end)
            if not ok_clear then
                local refusal = clear_err or admission.refusal("APPLY_FAILED", owner, "failed to clear overlay")
                if row then store.cas_install(slot, cur_gen, {problem = refusal, set_problem = true, bump_generation = false}, empty_cas) end
                return nil, refusal
            end
            if row and (row.applied_digest ~= nil or row.applied_review ~= nil or (row.problem ~= nil and row.problem.code ~= "DENIED")) then
                local removal: store.Patch = {
                    applied_digest = nil, set_applied = true, applied_review = nil, set_applied_review = true,
                    problem = nil, set_problem = true, bump_generation = false,
                }
                preserve_previous(removal, row, nil)
                local updated, cas_err = store.cas_install(slot, cur_gen, removal, empty_cas)
                if not updated then return nil, cas_err end
                return {install = updated, phase = "removed"}, nil
            end
            return {install = row or {slot = slot, generation = 0, follow = false}, phase = "removed"}, nil
        end

        local gen, wanted, pending_approval = row.generation, assert(row.wanted_digest), row.approval_id

        local function fail_slot(owner: string?, prob: Refusal, rev_digest: string?): (Outcome?, Refusal?)
            local fail_exp: store.FenceExpectation = {
                generation = gen, check_wanted = true, wanted_digest = wanted,
                check_approval = true, approval_id = pending_approval, review_digest = rev_digest,
            }
            local fail_cas = cas_opts_for(lease, cfg, fail_exp)
            if cfg.before_effect then cfg.before_effect("fail_clear", lease) end
            if not owner then
                local ok_f, ferr = store.prove_slot_fence(lease, fail_exp, fence_opts)
                if not ok_f then return nil, ferr end
                return nil, admission.refusal("INVALID", slot.name, "slot overlay owner is invalid")
            end
            local ok_clear, clear_err = store.run_slot_effect(lease, fail_exp, fence_opts, function(): (boolean, Refusal?)
                return clear_fn(owner)
            end)
            if not ok_clear then
                local refusal = clear_err or admission.refusal("APPLY_FAILED", owner, "failed to clear overlay")
                local _, ferr = store.cas_install(slot, gen, {problem = refusal, set_problem = true, bump_generation = false}, fail_cas)
                if ferr and ferr.code == "CONFLICT" then return nil, ferr end
                return nil, refusal
            end
            local fail_patch: store.Patch = {
                applied_digest = nil, set_applied = true, applied_review = nil, set_applied_review = true,
                approval_id = nil, set_approval = true, problem = prob, set_problem = true, bump_generation = false,
                outcome = {state = "failed", result = {ok = false, applied = false, outcome = "failed", code = prob.code, error = prob.message}},
            }
            preserve_previous(fail_patch, row, wanted)
            local updated, cas_err = store.cas_install(slot, gen, fail_patch, fail_cas)
            if not updated then return nil, cas_err end
            if pending_approval and not row.approved then approval.supersede(pending_approval, prob.code, cfg.executor) end
            return {install = updated, phase = "left out"}, nil
        end

        -- A missing, malformed or mismatched persisted review fails closed.
        local owner = admission.resolve_owner(slot, row.review, row.applied_review)
        if row.review_malformed or row.review == nil then
            return fail_slot(owner, admission.refusal(row.review_malformed and "INVALID" or "REVIEW_MISSING", slot.name,
                row.review_malformed and "persisted review is malformed" or "persisted review is missing",
                "review and approve the installation again"), nil)
        end
        local expected_rev, rerr = admission.decode_review(row.review)
        if not expected_rev then
            return fail_slot(owner, rerr or admission.refusal("INVALID", slot.name,
                "persisted review is malformed", "review and approve the installation again"), nil)
        end
        owner = owner or expected_rev.owner
        if not admission.review_matches_slot(expected_rev, slot, wanted) then
            return fail_slot(owner, admission.refusal("INVALID", slot.name,
                "persisted review does not match slot or artifact", "review and approve the installation again"), nil)
        end
        local _, expected_review_digest, enc_err = admission.encode_review(expected_rev)
        if not expected_review_digest then
            return fail_slot(owner, enc_err or admission.refusal("INVALID", slot.name, "cannot measure persisted review"), nil)
        end

        local node_id = bounds.id(system.node.id())
        if not node_id then return nil, admission.refusal("UNAVAILABLE", slot.name, "local node identity is unavailable") end
        local art, aerr = artifact.load(wanted)
        if not art then return fail_slot(owner, aerr or admission.refusal("NOT_FOUND", wanted, "wanted artifact missing"), expected_review_digest) end
        local ws_folder = cfg.workspace_folder or M.workspace_folder(slot.workspace)
        local profile, perr = admission.profile_for(slot.workspace, slot.name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
        if not profile then return fail_slot(owner, perr or admission.refusal("DENIED", slot.name, "profile unavailable"), expected_review_digest) end
        owner = profile.owner
        if expected_rev.owner ~= owner or expected_rev.profile ~= profile.id then
            return fail_slot(owner, admission.refusal("POLICY_CHANGED", slot.name,
                "host profile or overlay owner changed since review", "review and approve the updated version"), expected_review_digest)
        end

        if pending_approval and not row.approved then return {install = row, phase = "waiting for you"}, nil end

        -- Apply only when live host ceilings and folders admit the review digest the person approved.
        local live_review, adm_err = admission.admission(art, profile, {
            workspace_folder = ws_folder, check_folder = cfg.check_folder or folder_exists,
        })
        if not live_review then
            return fail_slot(owner, adm_err or admission.refusal("DENIED", slot.name, "admission refused"), expected_review_digest)
        end
        local _, live_review_digest, lenc_err = admission.encode_review(live_review)
        if not live_review_digest or live_review_digest ~= expected_review_digest or not admission.review_equal(live_review, expected_rev) then
            return fail_slot(owner, lenc_err or admission.refusal("POLICY_CHANGED", slot.name,
                "host policy or admission changed since review", "review and approve the updated version"), expected_review_digest)
        end

        local effect_expect: store.FenceExpectation = {
            generation = gen, check_wanted = true, wanted_digest = wanted,
            check_approval = true, approval_id = pending_approval, review_digest = expected_review_digest,
        }
        local function run_fenced(hook: string, fn: () -> (boolean, Refusal?), code: string, msg: string): (Outcome?, Refusal?, boolean)
            if cfg.before_effect then cfg.before_effect(hook, lease) end
            local ok_e, eerr = store.run_slot_effect(lease, effect_expect, fence_opts, fn)
            if ok_e then return nil, nil, true end
            if eerr and eerr.code == "CONFLICT" then return nil, eerr, false end
            local fout, ferr = fail_slot(owner, eerr or admission.refusal(code, slot.name, msg), expected_review_digest)
            return fout, ferr, false
        end

        if #live_review.databases > 0 then
            local fout, ferr, ok = run_fenced("save_databases", function(): (boolean, Refusal?)
                return store.save_databases(slot, live_review.databases)
            end, "UNAVAILABLE", "save database identity")
            if not ok then return fout, ferr end
        end
        if #live_review.migrations > 0 then
            local fout, ferr, ok = run_fenced("migrate", function(): (boolean, Refusal?)
                return mig_fn(art, live_review)
            end, "MIGRATION_FAILED", "migration failed")
            if not ok then return fout, ferr end
        end
        do
            local fout, ferr, ok = run_fenced("apply", function(): (boolean, Refusal?)
                return apply_fn(art, live_review, gen, pending_approval or "reconcile", ws_folder)
            end, "APPLY_FAILED", "overlay apply failed")
            if not ok then return fout, ferr end
        end

        -- Commit is generation and lease fenced; a conflict keeps the overlay.
        if cfg.before_effect then cfg.before_effect("commit", lease) end
        local patch: store.Patch = {
            applied_digest = wanted, set_applied = true, applied_review = live_review, set_applied_review = true,
            approval_id = nil, set_approval = true, problem = nil, set_problem = true, bump_generation = false,
            outcome = {state = "succeeded", result = {ok = true, applied = true, outcome = "applied", digest = wanted}},
        }
        preserve_previous(patch, row, wanted)
        local updated, cas_err = store.cas_install(slot, gen, patch, cas_opts_for(lease, cfg, effect_expect))
        if not updated then return nil, cas_err end
        -- An approved change opens its applications on the workspace's shown desktops.
        if pending_approval then
            local sent, send_error = events.send("bee.attention", "application.applied", slot.workspace,
                {applications = live_review.applications, approval_id = pending_approval})
            if not sent then log:error("Applied applications were not announced", {slot = slot.name, error = tostring(send_error)}) end
        end
        return {install = updated, phase = "installed"}, nil
    end)
    return out :: Outcome?, err
end

-- Shared back/revert for install.choose and headless CLI.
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
        local owner = admission.resolve_owner(slot, current.review, current.applied_review) or prev_rev.owner
        if prev_rev.owner ~= owner then
            return nil, admission.refusal("INVALID", slot.name, "stored previous review owner is invalid")
        end
        -- Going back is refused when a newer version ran migrations the older artifact lacks.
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
        -- The installed approval covers going back to less; additions need the person.
        local installed = current.applied_review and admission.decode_review(current.applied_review) or nil
        if not installed or admission.widens(installed, prev_rev) then
            return approval.propose({slot = slot, expected_generation = expected_generation, artifact = current.previous_digest, review = prev_rev},
                {prev_review = installed, executor = cfg.executor, lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms})
        end
        local prev_approval = current.approval_id
        local updated, cas_err = store.cas_install(slot, expected_generation, {
            wanted_digest = current.previous_digest, set_wanted = true,
            review = prev_rev, set_review = true,
            approval_id = nil, set_approval = true,
            problem = nil, set_problem = true,
        }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms})
        if not updated then return nil, cas_err end
        if prev_approval and not current.approved then
            approval.supersede(prev_approval, "superseded", cfg.executor)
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

-- Clears abandoned leases, restores app databases and converges slots.
function M.recover_all(): (boolean, string?, {string}?)
    local refused: {string} = {}
    local _, lerr_clear = store.clear_stale_leases()
    if lerr_clear then return false, lerr_clear.message, refused end
    local all_dbs, dberr = store.all_databases()
    if dberr then return false, dberr.message, refused end
    local by_owner: {[string]: {admission.Database}} = {}
    for _, row in ipairs(all_dbs) do
        -- A library database is an installed entry present since start.
        local owner = row.workspace ~= admission.LIBRARY_WORKSPACE and admission.overlay_owner(row.workspace, row.slot) or nil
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
        if (row.wanted_digest and not row.approval_id) or needs_work(row) then
            local out, rerr = M.reconcile(row.slot, {restore = true})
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

-- A followed slot offers a strictly newer version from the same origin through a normal approval request.
local function pick_newer_available(row: store.InstallRow, rev: admission.Review): share.Available?
    local best: share.Available? = nil
    for _, item in ipairs(share.available(row.slot.workspace)) do
        if item.origin.node == rev.origin.node and item.origin.component == rev.origin.component
            and item.digest ~= row.applied_digest and item.digest ~= row.wanted_digest then
            local cmp = semver.compare_application(item.origin.version, rev.origin.version)
            local bcmp = best and semver.compare_application(item.origin.version, best.origin.version) or 1
            if cmp and cmp > 0 and bcmp and bcmp > 0 then best = item end
        end
    end
    return best
end

local function check_follows()
    local node_id = bounds.id(system.node.id())
    if not node_id then return end
    for _, row in ipairs(store.list_all_installs() or {}) do
        if row.follow and row.applied_review and not row.applied_review_malformed and not row.approval_id
            and not (row.problem and row.problem.code == "DENIED") then
            local rev = admission.decode_review(row.applied_review)
            local best = rev and pick_newer_available(row, rev) or nil
            local art = best and share.read(best.origin.node, best.version_key, best.descriptor_digest) or nil
            if rev and art and artifact.save(art) then
                local ws_folder = M.workspace_folder(row.slot.workspace)
                local profile = admission.profile_for(row.slot.workspace, row.slot.name, art.origin.node,
                    {local_node = node_id, workspace_folder = ws_folder})
                local next_rev = profile and admission.admission(art, profile, {workspace_folder = ws_folder}) or nil
                if profile and next_rev then
                    approval.propose({slot = row.slot, expected_generation = row.generation, artifact = art.digest, review = next_rev},
                        {policy = profile.approval_policy, prev_review = rev})
                end
            end
        end
    end
end

function M.drain(): boolean
    local installs = store.list_all_installs() or {}
    local retry = false
    for _, row in ipairs(installs) do
        if needs_work(row) then
            local out, err = M.reconcile(row.slot)
            if err and err.code ~= "CONFLICT" then retry = true end
            if out and out.phase == "installed" then log:info("Installed", {slot = row.slot.name, digest = row.wanted_digest}) end
        end
    end
    check_follows()
    return not retry
end

function M.backlog(): boolean
    local installs = store.list_all_installs() or {}
    for _, row in ipairs(installs) do
        if needs_work(row) or (row.wanted_digest ~= nil and row.follow) then
            return true
        end
    end
    return false
end

function M.service_backlog(): boolean
    if seam.call("bee.gov.service.backlog.disabled") == true then return false end
    return M.backlog()
end

function M.recovery_main()
    if seam.call("bee.gov.service.recovery") == false then return end
    seam.call("bee.gov.service.started")
    local ok, err, refused = M.recover_all()
    if not ok then log:error("Boot recovery failed", {cause = err}); error(tostring(err)) end
    for _, note in ipairs(refused or {}) do log:warn("Application left out on boot", {reason = note}) end
end

M.main = M.recovery_main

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
    if out and out.phase == "waiting for you" then
        io_mod.print("the earlier version of " .. argv[2] .. " may do more than the installed one; approve it in Needs you")
        return
    end
    if not out or out.phase ~= "installed" then
        io_mod.print("revert failed: " .. (rerr and rerr.message or (out and out.install.problem and out.install.problem.message) or "unknown"))
        return
    end
    local rev = out.install.applied_review and admission.decode_review(out.install.applied_review) or nil
    io_mod.print("reverted " .. argv[2] .. " to " .. (rev and rev.origin.version or tostring(out.install.applied_digest)))
end

return M

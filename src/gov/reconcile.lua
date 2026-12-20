-- SPDX-License-Identifier: MIT
-- Per-slot reconciliation, boot recovery, event-driven wake worker, and
-- headless CLI revert. Serializes per slot, fences against generation and host
-- semantic changes, removes offending overlays on refusal, and never stops boot.
local logger = require("logger")
local system = require("system")
local events = require("events")
local fs = require("fs")
local funcs = require("funcs")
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
local state_guard = require("state_guard")
local seam = require("seam")

local M = {}
local log = logger:named("bee.gov.reconcile")

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type Outcome = {install: store.InstallRow, phase: "waiting for you" | "installed" | "left out" | "removed"}

local slot_busy: {[string]: boolean} = {}

local function slot_key(slot: admission.Slot): string
    return slot.workspace .. "\0" .. slot.name
end

local function folder_exists(root_ref: string, path: string): boolean
    local vol = fs.get(root_ref)
    if not vol then return false end
    local ok = vol:exists(path)
    return ok == true
end

function M.workspace_folder(workspace_id: string): Object?
    local ref = registry.get("bee.gov:workspace_folder_read_ref")
    local target = ref and type((ref :: Object).resource_ref) == "string" and ((ref :: Object).resource_ref :: string) or "bee.node.binding:read"
    local raw = funcs.call(target, {workspace_id = workspace_id})
    local rep = bounds.object(raw)
    local val = rep and rep.ok == true and bounds.object(rep.value) or nil
    return val and bounds.object(val.folder) or nil
end

local function fail_slot(row: store.InstallRow, owner: string?, prob: Refusal): Outcome
    if owner then materialize.clear(owner) end
    local updated = store.cas_install(row.slot, row.generation, {
        applied_digest = nil, set_applied = true,
        applied_review = nil, set_applied_review = true,
        problem = prob, set_problem = true,
        bump_generation = false,
    })
    return {install = updated or row, phase = "left out"}
end

function M.reconcile(slot: admission.Slot, opts: {workspace_folder: Object?, check_folder: ((string, string) -> boolean)?}?): (Outcome?, Refusal?)
    local key = slot_key(slot)
    if slot_busy[key] then return nil, admission.refusal("BUSY", slot.name, "slot reconciliation is already running") end
    slot_busy[key] = true
    local ok_run, out_or_err, ref_err = pcall(function(): (Outcome?, Refusal?)
        local row, gerr = store.get_install(slot)
        if gerr then return nil, gerr end
        local owner = admission.overlay_owner(slot.workspace, slot.name)
        if not row or not row.wanted_digest then
            if owner then materialize.clear(owner) end
            local empty: store.InstallRow = row or {slot = slot, generation = 0, follow = false}
            return {install = empty, phase = "removed"}, nil
        end

        local art, aerr = artifact.load(row.wanted_digest)
        if not art then return fail_slot(row, owner, aerr or admission.refusal("NOT_FOUND", row.wanted_digest, "wanted artifact missing")), nil end

        local node_id = system.node.id() or art.origin.node
        local cfg = opts or {}
        local ws_folder = cfg.workspace_folder or M.workspace_folder(slot.workspace)
        local profile, perr = admission.profile_for(slot.workspace, slot.name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
        if not profile then return fail_slot(row, owner, perr or admission.refusal("DENIED", slot.name, "profile unavailable")), nil end
        owner = profile.owner

        -- If pending approval, check or claim it through approval.exchange.
        local pending_approval = row.approval_id
        if pending_approval then
            local rev, rerr = admission.decode_review(row.review)
            if not rev then return fail_slot(row, owner, rerr or admission.refusal("INVALID", slot.name, "stored review malformed")), nil end
            local ex_out, ex_err = approval.exchange({slot = slot, expected_generation = row.generation, artifact = row.wanted_digest, review = rev}, pending_approval)
            if not ex_out then return nil, ex_err end
            if ex_out.phase ~= "installed" then return ex_out, nil end
        end

        -- Re-admit against live host ceilings and folders (G2 & G6).
        local live_review, adm_err = admission.admission(art, profile, {
            workspace_folder = ws_folder, check_folder = cfg.check_folder or folder_exists,
        })
        if not live_review then return fail_slot(row, owner, adm_err or admission.refusal("DENIED", slot.name, "admission refused")), nil end

        if row.review then
            local expected_rev = admission.decode_review(row.review)
            if not expected_rev or not admission.review_equal(live_review, expected_rev) then
                return fail_slot(row, owner, admission.refusal("POLICY_CHANGED", slot.name,
                    "host policy or admission changed since review", "review and approve the updated version")), nil
            end
        end

        -- Persist stable dedicated SQLite database identities and run pending migrations.
        if #live_review.databases > 0 then
            local ok_dbs, dberr = store.save_databases(slot, live_review.databases)
            if not ok_dbs then return fail_slot(row, owner, dberr or admission.refusal("UNAVAILABLE", slot.name, "save database identity")), nil end
        end
        if #live_review.migrations > 0 then
            local ok_mig, merr = migrate.run(art, live_review)
            if not ok_mig then return fail_slot(row, owner, merr or admission.refusal("MIGRATION_FAILED", slot.name, "migration failed")), nil end
        end

        -- Materialize overlay into registry.
        local ok_mat, mat_err = materialize.apply(art, live_review, row.generation, pending_approval or "reconcile", ws_folder)
        if not ok_mat then return fail_slot(row, owner, mat_err or admission.refusal("APPLY_FAILED", slot.name, "overlay apply failed")), nil end

        -- Generation-fenced commit; G4 advances previous_digest/review only on replacement.
        local patch: store.Patch = {
            applied_digest = row.wanted_digest, set_applied = true,
            applied_review = live_review, set_applied_review = true,
            approval_id = nil, set_approval = true,
            problem = nil, set_problem = true,
            bump_generation = false,
        }
        if row.applied_digest and row.applied_digest ~= row.wanted_digest and row.applied_review then
            patch.previous_digest = row.applied_digest
            patch.set_previous = true
            patch.previous_review = row.applied_review
            patch.set_previous_review = true
        end
        local updated, cas_err = store.cas_install(slot, row.generation, patch)
        if not updated then
            if cas_err and cas_err.code == "CONFLICT" then materialize.clear(owner) end
            return nil, cas_err
        end
        if pending_approval then
            approval.complete(pending_approval, {applied = true, digest = row.wanted_digest})
            pcall(events.send, "bee.attention", "install.applied", {workspace_id = slot.workspace, slot = slot.name, artifact = row.wanted_digest})
        end
        return {install = updated, phase = "installed"}, nil
    end)
    slot_busy[key] = nil
    if not ok_run then return nil, admission.refusal("INTERNAL", slot.name, tostring(out_or_err)) end
    return out_or_err, ref_err
end

-- Boot recovery: restores app DBs, reconciles wanted slots, never stops boot on refusal.
function M.recover_all(): (boolean, string?, {string}?)
    local refused: {string} = {}
    local by_owner: {[string]: {admission.Database}} = {}
    for _, row in ipairs(store.all_databases()) do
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
        if row.wanted_digest and not row.approval_id then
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

-- Check followed slots for newer versions from same origin and file normal approval requests (G3).
local function check_follows()
    local installs = store.list_all_installs() or {}
    local node_id = system.node.id() or "local"
    for _, row in ipairs(installs) do
        if row.follow and row.applied_review and not row.approval_id then
            local rev = admission.decode_review(row.applied_review)
            if rev then
                local avail = share.available(row.slot.workspace)
                for _, item in ipairs(avail) do
                    if item.origin.node == rev.origin.node and item.origin.component == rev.origin.component
                        and item.origin.version ~= rev.origin.version and item.digest ~= row.applied_digest
                        and item.digest ~= row.wanted_digest then
                        local art = share.read(item.origin.node, item.version_key, item.descriptor_digest)
                        if art then
                            artifact.save(art)
                            local profile = admission.profile_for(row.slot.workspace, row.slot.name, art.origin.node, {local_node = node_id})
                            local next_rev = profile and admission.admission(art, profile) or nil
                            if profile and next_rev then
                                approval.exchange({slot = row.slot, expected_generation = row.generation, artifact = art.digest, review = next_rev}, nil,
                                    {policy = profile.approval_policy, prev_review = rev})
                            end
                        end
                        break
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
        if row.wanted_digest and (row.wanted_digest ~= row.applied_digest or row.approval_id ~= nil) then
            local out, err = M.reconcile(row.slot)
            if err and err.code ~= "CONFLICT" and err.code ~= "BUSY" then retry = true end
            if out and out.phase == "installed" then log:info("Installed", {slot = row.slot.name, digest = row.wanted_digest}) end
        end
    end
    check_follows()
    return not retry
end

function M.backlog(): boolean
    if seam.call("bee.gov.service.backlog.disabled") == true then return false end
    local installs = store.list_all_installs() or {}
    for _, row in ipairs(installs) do
        if row.wanted_digest and (row.wanted_digest ~= row.applied_digest or row.approval_id ~= nil or row.follow) then
            return true
        end
    end
    return false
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
    local row = store.get_install({workspace = ws, name = name})
    if not row or not row.previous_digest or not row.previous_review then
        io_mod.print("no previous version available for " .. argv[2])
        return
    end
    local prev_rev = admission.decode_review(row.previous_review)
    if not prev_rev then io_mod.print("stored previous review is malformed"); return end
    local missing = migrate.missing_for_back(prev_rev, store.get_databases(row.slot))
    if missing and #missing > 0 then
        io_mod.print("refused: newer version ran migrations absent from previous version: " .. table.concat(missing, ", "))
        return
    end
    local updated, cerr = store.cas_install(row.slot, row.generation, {
        wanted_digest = row.previous_digest, set_wanted = true,
        review = prev_rev, set_review = true, approval_id = nil, set_approval = true,
    })
    if not updated then io_mod.print("conflict: " .. (cerr and cerr.message or "")); return end
    local out, rerr = M.reconcile(row.slot)
    if not out or out.phase ~= "installed" then
        io_mod.print("revert failed: " .. (rerr and rerr.message or (out and out.install.problem and out.install.problem.message) or "unknown"))
        return
    end
    io_mod.print("reverted " .. argv[2] .. " to " .. prev_rev.origin.version)
end

return M

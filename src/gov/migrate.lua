-- SPDX-License-Identifier: MIT
-- App migration runner: runs wippy/migration strictly scoped to the app's own
-- dedicated SQLite database and staged migration entries, never reaching bee:db
-- or host functions/processes. Also checks ledger compatibility for going back.
local sql = require("sql")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local artifact = require("artifact")
local admission = require("admission")
local materialize = require("materialize")
local store = require("store")
local hub_migrations = require("hub_migrations")
local migration_runner = require("migration_runner")

local M = {}

type Object = {[string]: unknown}
type Refusal = admission.Refusal

local function staging_owner(owner: string): string
    return owner .. ".migrations"
end

local function scope_policy_id(owner: string): string
    return "bee.gov.grants:mig_scope." .. owner:gsub("[^A-Za-z0-9_.-]", "_")
end

-- Read all applied migration IDs from a dedicated SQLite database's _migrations ledger.
function M.applied_ids(database_id: string): ({string}?, Refusal?)
    local db, open_err = sql.get(database_id)
    if not db then
        return nil, admission.refusal("UNAVAILABLE", database_id, "cannot open app database: " .. tostring(open_err))
    end
    local tables, terr = db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = '_migrations'")
    if terr then db:release(); return nil, admission.refusal("UNAVAILABLE", database_id, tostring(terr)) end
    if not tables or #tables == 0 then db:release(); return {}, nil end
    local rows, qerr = db:query("SELECT id FROM _migrations WHERE id != 'bee.persist:state_writer' ORDER BY id ASC")
    db:release()
    if qerr then return nil, admission.refusal("UNAVAILABLE", database_id, tostring(qerr)) end
    local out: {string} = {}
    for _, r in ipairs(rows or {}) do
        if type(r.id) == "string" then out[#out + 1] = r.id :: string end
    end
    return out, nil
end

-- G4 check: list applied migrations in the app's dedicated databases that are
-- absent from `old_review.migrations`. Non-empty refuses going back plainly.
function M.missing_for_back(old_review: admission.Review, databases: {admission.Database}): ({string}?, Refusal?)
    local known: {[string]: boolean} = {}
    for _, m in ipairs(old_review.migrations) do known[m.id] = true end
    local missing: {string} = {}
    for _, db_rec in ipairs(databases) do
        local applied, err = M.applied_ids(db_rec.id)
        if not applied then return nil, err end
        for _, id in ipairs(applied) do
            if not known[id] then missing[#missing + 1] = id end
        end
    end
    table.sort(missing)
    return missing, nil
end

-- Execute pending migrations for `review` strictly scoped to the app's own dedicated SQLite DBs.
function M.run(art: artifact.Artifact, review: admission.Review, opts: {clear_stage: ((string) -> (boolean, Refusal?))?}?): (boolean, Refusal?)
    if review.artifact ~= art.digest then
        return false, admission.refusal("CONFLICT", review.slot.name, "migration review artifact does not match artifact digest")
    end
    if #review.migrations == 0 then return true, nil end
    local entries, eerr = admission.content(art)
    if not entries then return false, eerr end

    -- Verify every migration targets only an admitted dedicated SQLite database of this review.
    local allowed_dbs: {[string]: admission.Database} = {}
    local db_ids: {string} = {}
    for _, d in ipairs(review.databases) do
        allowed_dbs[d.id] = d
        db_ids[#db_ids + 1] = d.id
    end
    local mig_by_id: {[string]: Object} = {}
    for _, entry in ipairs(entries) do
        local meta = bounds.object(entry.meta)
        if meta and meta.type == "migration" then mig_by_id[entry.id] = entry end
    end

    local staged_entries: {Object} = {}
    local runner_entries: {hub_migrations.Entry} = {}
    local mig_ids: {string} = {}
    local bindings: {[string]: {database_id: string}} = {}

    for _, mig in ipairs(review.migrations) do
        local target_id = mig.database_id
        local db_rec = target_id and allowed_dbs[target_id] or nil
        if not db_rec or db_rec.name ~= mig.database then
            return false, admission.refusal("DATABASE_DENIED", mig.id,
                "migration target " .. tostring(target_id or mig.database) .. " is outside the app's dedicated databases",
                "target only an admitted app.database")
        end
        local def = mig_by_id[mig.id]
        if not def then
            return false, admission.refusal("INVALID", mig.id, "migration entry missing from artifact")
        end
        local meta_target = (bounds.object(def.meta) or {}).target_db
        if type(meta_target) ~= "string" or meta_target ~= db_rec.name then
            return false, admission.refusal("DATABASE_DENIED", mig.id,
                "migration entry target_db " .. tostring(meta_target) .. " does not match admitted database " .. db_rec.name,
                "target only an admitted app.database")
        end
        staged_entries[#staged_entries + 1] = def
        mig_ids[#mig_ids + 1] = mig.id
        bindings[db_rec.name] = {database_id = db_rec.id}
        runner_entries[#runner_entries + 1] = {
            id = mig.id,
            meta = {type = "migration", target_db = db_rec.name, timestamp = string.format("%016d", mig.ordinal)},
            registry = {owner = review.origin.component},
        }
    end

    -- Provision dedicated SQLite database entries first so sql.get resolves them.
    local ok_db, db_err = materialize.provide_databases(review.owner, review.databases)
    if not ok_db then return false, db_err end

    -- Stage migration entries plus ONE narrow execution policy granting ONLY:
    -- db.get on this app's dedicated SQLite DB IDs and funcs.call on its migration IDs.
    local pid = scope_policy_id(review.owner)
    local resources: {string} = {}
    for _, id in ipairs(db_ids) do resources[#resources + 1] = id end
    for _, id in ipairs(mig_ids) do resources[#resources + 1] = id end
    staged_entries[#staged_entries + 1] = {
        id = pid, kind = "security.policy",
        meta = {comment = "Temporary app-local migration execution scope"},
        data = {policy = {actions = {"db.get", "funcs.call"}, resources = resources, effect = "allow"}},
    }

    local stage = staging_owner(review.owner)
    local ok_stage, stage_err = materialize.reconcile_entries(stage, staged_entries)
    if not ok_stage then return false, stage_err end

    -- The body is recorded before the ledger can name it, so a crash leaves a
    -- record without a run and never a run without its record; the next
    -- reconcile of the installation settles it.
    local present: {[string]: boolean} = {}
    local function record(before: boolean): Refusal?
        local bodies: {[string]: string | false} = {}
        for _, id in ipairs(db_ids) do
            local applied, applied_err = M.applied_ids(id)
            if not applied then return applied_err end
            local ran: {[string]: boolean} = {}
            for _, mig_id in ipairs(applied) do ran[mig_id] = true end
            for _, mig in ipairs(review.migrations) do
                if mig.database_id == id then
                    if before then present[mig.id] = ran[mig.id] end
                    if not present[mig.id] and (before or not ran[mig.id]) then bodies[mig.id] = before and mig.checksum end
                end
            end
        end
        local _, save_err = store.record_migrations(review.slot, bodies)
        return save_err
    end
    local intent_err = record(true)
    if intent_err then materialize.clear(stage); return false, intent_err end

    local ok_call, exec_res, exec_err = pcall(function()
        local src = migration_runner.source(runner_entries, bindings, {pid})
        return hub_migrations.execute(src, {operation = "up", entry_ids = mig_ids, components = {review.origin.component}})
    end)

    -- What did not run after all loses its record.
    local record_err = record(false)

    -- Always clear the migration staging overlay and fail closed if cleanup fails.
    local clear_fn = (opts and opts.clear_stage) or materialize.clear
    local ok_clear, clear_err = clear_fn(stage)

    if not ok_call or not exec_res or exec_err then
        local msg = not ok_call and tostring(exec_res) or tostring(exec_err or "migration failed")
        if not ok_clear then msg = msg .. "; staging clear failed: " .. (clear_err and clear_err.message or "unknown") end
        return false, admission.refusal("MIGRATION_FAILED", review.slot.name, msg,
            "fix the migration and submit a new version")
    end
    if record_err then return false, record_err end
    if not ok_clear then
        return false, clear_err or admission.refusal("APPLY_FAILED", stage, "failed to clear migration staging overlay")
    end
    return true, nil
end

return M

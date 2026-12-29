-- SPDX-License-Identifier: MIT
-- Migration runner of applications and libraries: runs wippy/migration strictly
-- scoped to the install's own dedicated SQLite database and staged migration
-- entries, never reaching bee:db or host functions/processes. Also checks
-- ledger compatibility for going back.
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local artifact = require("artifact")
local admission = require("admission")
local materialize = require("materialize")
local store = require("store")
local hub_migrations = require("hub_migrations")
local migration_runner = require("migration_runner")
local entry_facts = require("entry_facts")

local M = {}

type Object = {[string]: unknown}
type Refusal = admission.Refusal

local function staging_owner(owner: string): string
    return owner .. ".migrations"
end

local function scope_policy_id(owner: string): string
    return "bee.gov.grants:mig_scope." .. owner:gsub("[^A-Za-z0-9_.-]", "_")
end

M.applied_ids = store.applied_ids

-- missing_for_back lists applied migrations in the app's dedicated databases that
-- are absent from `old_review.migrations`. A non-empty list refuses going back.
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

type Staged = {
    owner: string, slot: admission.Slot, component: string,
    -- The migrations with the entries they import, as the stage holds them.
    entries: {Object}, resident: {[string]: boolean}?,
    migrations: {hub_migrations.Entry}, checksums: {[string]: string},
    bindings: {[string]: {database_id: string}}?, databases: {string},
}
type ClearStage = (string) -> (boolean, Refusal?)

-- execute runs the staged migrations under ONE narrow policy granting ONLY
-- db.get on the install's own database ids and funcs.call on its migration
-- ids. The stage is an overlay: nothing of it outlives the run.
local function execute(staged: Staged, clear_stage: ClearStage?): (boolean, Refusal?)
    local pid = scope_policy_id(staged.owner)
    local ids: {string}, resources: {string} = {}, {}
    for _, id in ipairs(staged.databases) do resources[#resources + 1] = id end
    for _, mig in ipairs(staged.migrations) do ids[#ids + 1], resources[#resources + 1] = mig.id, mig.id end
    local entries: {Object} = {}
    for _, entry in ipairs(staged.entries) do entries[#entries + 1] = entry end
    entries[#entries + 1] = {
        id = pid, kind = "security.policy",
        meta = {comment = "Temporary migration execution scope of one install"},
        data = {policy = {actions = {"db.get", "funcs.call"}, resources = resources, effect = "allow"}},
    }

    local stage = staging_owner(staged.owner)
    local ok_stage, stage_err = materialize.reconcile_entries(stage, entries, false, staged.resident)
    if not ok_stage then return false, stage_err end

    -- The body is recorded before the ledger can name it. The ledger decides
    -- what ran, so a crash in between leaves a record that counts for nothing.
    local bodies, record_err = store.applied_migrations(staged.slot)
    if bodies then
        local pending = false
        for id, checksum in pairs(staged.checksums) do
            if not bodies[id] then bodies[id], pending = checksum, true end
        end
        if pending then _, record_err = store.record_migrations(staged.slot, bodies) end
    end

    -- Every failure is named: each one leaves something to repair.
    local failures: {Refusal} = {}
    if not record_err then
        local ok_call, exec_res, exec_err = pcall(function()
            local src = migration_runner.source(staged.migrations, staged.bindings, {pid})
            return hub_migrations.execute(src, {operation = "up", entry_ids = ids, components = {staged.component}})
        end)
        if not ok_call or not exec_res or exec_err then
            failures[1] = admission.refusal("MIGRATION_FAILED", staged.slot.name, not ok_call and tostring(exec_res) or tostring(exec_err or "migration failed"),
                "fix the migration and submit a new version")
        end
        _, record_err = store.settle_migrations(staged.slot)
    end
    if record_err then failures[#failures + 1] = record_err end
    local ok_clear, clear_err = (clear_stage or materialize.clear)(stage)
    if not ok_clear then
        failures[#failures + 1] = clear_err or admission.refusal("APPLY_FAILED", stage, "failed to clear migration staging overlay")
    end
    local first = failures[1]
    if not first then return true, nil end
    local messages: {string} = {}
    for _, failure in ipairs(failures) do messages[#messages + 1] = failure.message end
    return false, admission.refusal(first.code, first.target, table.concat(messages, "; "), first.remedy)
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

    local checksums: {[string]: string} = {}
    for _, mig in ipairs(review.migrations) do checksums[mig.id] = mig.checksum end
    return execute({owner = review.owner, slot = review.slot, component = tostring(review.origin.component), entries = staged_entries,
        migrations = runner_entries, checksums = checksums, bindings = bindings, databases = db_ids}, opts and opts.clear_stage)
end

-- applied_library lists the migrations a library's database already ran, none
-- while the host has not provided it.
function M.applied_library(component: string): ({string}?, Refusal?)
    local database = admission.library_database(component)
    if not registry.get(database.id) then return {}, nil end
    return store.applied_ids(database.id)
end

-- run_library runs what a library's database has not run yet, before the
-- library itself is installed: a migration that fails leaves the node without
-- the library. entries are its migrations and everything they import that the
-- node does not hold as it is.
function M.run_library(component: string, entries: {artifact.Entry}): (boolean, Refusal?)
    local slot, owner = admission.library_slot(component)
    local database = admission.library_database(component)
    local saved, save_err = store.save_databases(slot, {database})
    if not saved then return false, save_err end
    local provided, provide_err = materialize.provide_library_database(owner)
    if not provided then return false, provide_err end
    local ran, ran_err = store.applied_ids(database.id)
    if not ran then return false, ran_err end
    local bodies, bodies_err = store.applied_migrations(slot)
    if not bodies then return false, bodies_err end
    local applied: {[string]: boolean}, resident: {[string]: boolean} = {}, {}
    for _, id in ipairs(ran) do applied[id] = true end
    local pending: {hub_migrations.Entry}, checksums: {[string]: string}, staged: {Object} = {}, {}, {}
    for _, entry in ipairs(entries) do
        local facts, invalid = entry_facts.read(entry, component)
        if not facts then return false, invalid end
        local mig = facts.migrations[1]
        if mig and mig.database ~= database.id then
            return false, admission.refusal("DATABASE_DENIED", mig.id, "migration changes the database " .. mig.database .. ", not the library's own", "name no database but the library's own")
        end
        if mig and applied[mig.id] and bodies[mig.id] and bodies[mig.id] ~= mig.checksum then
            return false, admission.refusal("APPLIED_MIGRATION_CHANGED", mig.id, "package changes a migration that already ran on the library's database",
                "restore the migration and append a new one")
        end
        if not mig or not applied[mig.id] then
            staged[#staged + 1], resident[entry.id] = entry, registry.get(entry.id) ~= nil
            if mig then
                checksums[mig.id] = mig.checksum
                pending[#pending + 1] = {id = mig.id, meta = {type = "migration", target_db = database.id, timestamp = tostring(entry.meta.timestamp or "")},
                    registry = {owner = component}}
            end
        end
    end
    if #pending == 0 then return true, nil end
    return execute({owner = owner, slot = slot, component = component, entries = staged, resident = resident,
        migrations = pending, checksums = checksums, databases = {database.id}}, nil)
end

-- library answers the Hub, which installs the library its data belongs to: only
-- the Hub's own scope may name entries to run.
function M.library(value: unknown): {ok: boolean, value: unknown, error: Refusal?}
    if not security.can("bee.hub.execute", "bee.hub.service:worker") then
        return {ok = false, error = admission.refusal("DENIED", nil, "only the Hub asks for a library's data", "install the library from the Library")}
    end
    local request = bounds.object(value)
    local component = request and bounds.id(request.component)
    if not request or not component or bounds.fields(request, {"operation", "component", "entries"}) then
        return {ok = false, error = admission.refusal("INVALID", nil, "library data request is malformed")}
    end
    if request.operation == "applied" then
        local ids, err = M.applied_library(component)
        return {ok = ids ~= nil, value = ids and {migrations = ids} or nil, error = err}
    end
    local entries = request.operation == "migrate" and bounds.dense_list(request.entries, artifact.MAX_ENTRIES, "library migrations") or nil
    if not entries then return {ok = false, error = admission.refusal("INVALID", component, "library data request is malformed")} end
    local done, err = M.run_library(component, entries :: {artifact.Entry})
    return {ok = done, value = done and {} or nil, error = err}
end

return M

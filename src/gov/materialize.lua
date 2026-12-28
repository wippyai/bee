-- SPDX-License-Identifier: MIT
-- Overlay materialization into the Wippy registry: app entries (excluding
-- migrations), capability resources (SQLite DBs, folders, executors, policies),
-- governed application admission records, and driver admission readers.
local registry = require("registry")
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local artifact = require("artifact")
local admission = require("admission")
local driver_access = require("driver_access")
local capabilities = require("capabilities")
local private_check = require("private_check")
local capability_model = require("capability_model")
local store = require("store")

local M = {}

M.ADMISSION_SCHEMA = "bee.governance-application-admission@1"
M.ADMISSION_PREFIX = "bee.gov.admission:"
local RESERVED_PREFIXES = {M.ADMISSION_PREFIX, "bee.gov.admissions:", "bee.gov:admission."}

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type AppBinding = {
    definition_id: string, policies: {string}, thread_access: string,
    appearance_write: boolean?, application_stop: boolean?,
    scope_management: boolean?, close_grace_ms: integer?,
}
type AdmissionRecord = {
    schema_revision: string, workspace_id: string, overlay_owner: string,
    source_node: string, source_workspace: string, artifact_digest: string,
    identity_generation: integer, bindings: {AppBinding},
}

local function refuse(code: string, message: string, target: string?): Refusal
    return admission.refusal(code, target, message, "reconcile or reinstall the application")
end

function M.admission_id(owner: string): string
    return M.ADMISSION_PREFIX .. tostring(hash.sha256(owner))
end

function M.admission_reserved(id: unknown): boolean
    if type(id) ~= "string" then return false end
    for _, pfx in ipairs(RESERVED_PREFIXES) do
        if (id :: string):sub(1, #pfx) == pfx then return true end
    end
    return false
end

local BINDING_FIELDS = {"definition_id", "policies", "thread_access",
    "appearance_write", "application_stop", "scope_management", "close_grace_ms"}

-- Decode host bee.node.application_admission bindings (used by src/node/application.lua).
function M.bindings(raw: unknown): ({AppBinding}?, string?)
    local rows = bounds.dense_list(raw, 64, "application admission bindings")
    if not rows then return nil, "application admission bindings must be a list" end
    local out: {AppBinding} = {}
    local seen: {[string]: boolean} = {}
    for _, item in ipairs(rows) do
        local b = bounds.object(item)
        local extra = b and bounds.fields(b, BINDING_FIELDS) or nil
        local def = b and bounds.id(b.definition_id) or nil
        if not b or extra or not def or seen[def] then
            return nil, extra and ("application binding: " .. extra) or "application binding definition_id is invalid"
        end
        seen[def] = true
        local pols = bounds.ids(b.policies or {}, true, 16)
        if not pols then return nil, "application binding policies are invalid" end
        table.sort(pols)
        local ta_raw = b.thread_access
        if ta_raw ~= nil and ta_raw ~= "none" and ta_raw ~= "observe_post" then
            return nil, "application binding thread_access is invalid"
        end
        local ta: string = ta_raw == "observe_post" and "observe_post" or "none"
        for _, flag in ipairs({"appearance_write", "application_stop", "scope_management"}) do
            if b[flag] ~= nil and type(b[flag]) ~= "boolean" then
                return nil, "application binding " .. flag .. " is invalid"
            end
        end
        local grace = b.close_grace_ms == nil and 250 or bounds.integer(b.close_grace_ms)
        if not grace or grace < 0 then return nil, "application binding close_grace_ms is invalid" end
        out[#out + 1] = {
            definition_id = def, policies = pols, thread_access = ta,
            appearance_write = b.appearance_write == true,
            application_stop = b.application_stop == true,
            scope_management = b.scope_management == true,
            close_grace_ms = grace,
        }
    end
    table.sort(out, function(a: AppBinding, b: AppBinding): boolean return a.definition_id < b.definition_id end)
    return out, nil
end

local function canonical_entry(value: Object): (string?, string?)
    local norm: Object = {}
    for k, v in pairs(value) do if k ~= "registry" then norm[k] = v end end
    if norm.meta == nil or (type(norm.meta) == "table" and next(norm.meta :: Object) == nil) then
        norm.meta = table.create(0, 1)
    end
    return canonical.encode(norm, artifact.MAX_BYTES)
end

local function open_overlay_map(owner: string): (registry.Snapshot?, {[string]: Object}?, Refusal?)
    local snap, serr = registry.overlay(owner)
    if not snap then return nil, nil, refuse("UNAVAILABLE", tostring(serr or "open overlay"), owner) end
    local cur_rows, cerr = snap:entries()
    if not cur_rows then return nil, nil, refuse("UNAVAILABLE", tostring(cerr or "read overlay"), owner) end
    local current: {[string]: Object} = {}
    for _, r in ipairs(cur_rows) do
        local o = bounds.object(r)
        local id = o and bounds.id(o.id) or nil
        if o and id then current[id] = o end
    end
    return snap, current, nil
end

-- Reconcile exact entry list into registry overlay `owner`; `keep` leaves its
-- other entries in place. `resident` names the entries that stand over an
-- installed entry of the same id until the overlay is cleared.
function M.reconcile_entries(owner: string, desired: {Object}, keep: boolean?, resident: {[string]: boolean}?): (boolean, Refusal?)
    local snap, current, err = open_overlay_map(owner)
    if not snap or not current then return false, err end
    local changes = snap:changes()
    if not changes then return false, refuse("UNAVAILABLE", "open overlay changes", owner) end
    local wanted: {[string]: boolean} = {}
    local changed = false
    for _, entry in ipairs(desired) do
        local id = tostring(entry.id)
        wanted[id] = true
        local present = current[id]
        if not present then
            local ok, cerr
            if resident and resident[id] then ok, cerr = changes:update(entry :: any) else ok, cerr = changes:create(entry :: any) end
            if not ok then return false, refuse("APPLY_FAILED", tostring(cerr or "create overlay entry"), id) end
            changed = true
        elseif canonical_entry(present) ~= canonical_entry(entry) then
            local ok, uerr = changes:update(entry :: any)
            if not ok then return false, refuse("APPLY_FAILED", tostring(uerr or "update overlay entry"), id) end
            changed = true
        end
    end
    for id in pairs(current) do
        if not wanted[id] and not keep then
            local ok, derr = changes:delete(id)
            if not ok then return false, refuse("APPLY_FAILED", tostring(derr or "delete overlay entry"), id) end
            changed = true
        end
    end
    if not changed then return true, nil end
    local _, aerr = changes:apply()
    if aerr then return false, refuse("APPLY_FAILED", tostring(aerr), owner) end
    return true, nil
end

function M.clear(owner: string): (boolean, Refusal?)
    return M.reconcile_entries(owner, {})
end

function M.matches(owner: string, desired: {Object}): boolean
    local snap = registry.overlay(owner)
    if not snap then return false end
    local cur_rows = snap:entries()
    if not cur_rows or #cur_rows ~= #desired then return false end
    local current: {[string]: Object} = {}
    for _, r in ipairs(cur_rows) do
        local o = bounds.object(r)
        if o and type(o.id) == "string" then current[o.id :: string] = o end
    end
    for _, entry in ipairs(desired) do
        local present = current[tostring(entry.id)]
        if not present or canonical_entry(present) ~= canonical_entry(entry) then return false end
    end
    return true
end

-- Ensure dedicated app SQLite databases exist in the registry (survives removal & boot).
function M.provide_databases(owner: string, databases: {admission.Database}): (boolean, Refusal?)
    local entries: {Object} = {}
    for _, db_rec in ipairs(databases) do
        local db_entry, derr = capabilities.database(owner, db_rec.name)
        if not db_entry then return false, refuse("INVALID", derr or "invalid database entry", db_rec.id) end
        if tostring(db_entry.id) ~= db_rec.id then
            return false, refuse("INVALID", "database identity does not match owner database", db_rec.id)
        end
        entries[#entries + 1] = db_entry
    end
    if #entries == 0 then return true, nil end
    return M.reconcile_entries(owner, entries, true)
end

-- provide_library_database gives a library its database as an installed entry:
-- the library's own entries are installed for good and depend on it, which an
-- overlay's entry cannot carry, and it is there when the node starts. It stays
-- after the library is removed.
function M.provide_library_database(owner: string): (boolean, Refusal?)
    local entry, invalid = capabilities.library_database(owner)
    if not entry then return false, refuse("INVALID", invalid or "invalid database entry", owner) end
    local snapshot, unread = registry.snapshot()
    if not snapshot then return false, refuse("UNAVAILABLE", tostring(unread), owner) end
    if snapshot:get(tostring(entry.id)) then return true, nil end
    local changes, unstaged = snapshot:changes()
    if not changes then return false, refuse("UNAVAILABLE", tostring(unstaged), owner) end
    local created, refused = changes:create(entry :: any)
    if not created then return false, refuse("APPLY_FAILED", tostring(refused), tostring(entry.id)) end
    local applied, failed = changes:apply()
    if not applied then return false, refuse("APPLY_FAILED", tostring(failed), tostring(entry.id)) end
    return true, nil
end

-- Materialize an approved Artifact + Review into the slot's overlay.
-- private_refusal is why generated folders may not be installed. A volume
-- exposes its whole tree, so it must not hold Bee's private state either; a
-- command runs as the person and may start above it.
function M.private_refusal(volumes: {unknown}, executors: {unknown}): string?
    for _, raw in ipairs(volumes) do
        local data = bounds.object((bounds.object(raw) or {}).data)
        local directory = data and bounds.text(data.directory) or nil
        if not directory then return "generated capability volume is invalid" end
        local refused = private_check.reaches(directory)
        if refused then return refused end
    end
    for _, raw in ipairs(executors) do
        local data = bounds.object((bounds.object(raw) or {}).data)
        local directory = data and bounds.text(data.default_work_dir) or nil
        if not directory then return "generated capability executor is invalid" end
        local refused = private_check.inside(directory)
        if refused then return refused end
    end
    return nil
end

function M.apply(art: artifact.Artifact, review: admission.Review, generation: integer, approval_id: string,
    workspace_folder: Object?): (boolean, Refusal?)
    local entries, err = admission.content(art)
    if not entries then return false, err end

    -- Exclude migration entries from permanent overlay so boot never runs them outside gov.
    local complete: {Object} = {}
    for _, entry in ipairs(entries) do
        if M.admission_reserved(entry.id) or capabilities.reserved(entry.id) then
            return false, refuse("INVALID", "artifact uses reserved host entry identity", entry.id)
        end
        local meta = bounds.object(entry.meta)
        if not (meta and meta.type == "migration") then
            complete[#complete + 1] = entry
        end
    end

    -- Generate capability resources, policies, and capability grant record.
    local app_policies: {string} = {}
    if #review.capabilities > 0 and #review.applications > 0 then
        local app_id = review.applications[1]
        local voc, verr = capability_model.decode(registry.get("bee.capability:catalog"))
        if not voc then return false, refuse("UNAVAILABLE", tostring(verr)) end
        local reqs: {Object} = {}
        for _, c in ipairs(review.capabilities) do
            reqs[#reqs + 1] = {
                application = app_id, capability = c.capability, parameters = c.parameters,
                catalog_revision = c.catalog_revision, template_revision = c.template_revision,
            }
        end
        local prop, perr = capabilities.propose(voc, review.owner, app_id, reqs, workspace_folder)
        if not prop then return false, refuse("CAPABILITY_DENIED", perr or "capability realization failed", app_id) end
        local private_error = M.private_refusal(prop.volumes, prop.executors)
        if private_error then return false, refuse("CAPABILITY_DENIED", private_error, app_id) end
        for _, v in ipairs(prop.volumes) do complete[#complete + 1] = v end
        for _, d in ipairs(prop.databases) do complete[#complete + 1] = d end
        for _, e in ipairs(prop.executors) do complete[#complete + 1] = e end
        for _, p in ipairs(prop.policies) do
            complete[#complete + 1] = p
            app_policies[#app_policies + 1] = tostring(p.id)
        end
        local grant_rec, rerr = capabilities.record(review.owner, review.slot.workspace, app_id, prop,
            approval_id, generation > 0 and generation or 1, art.digest, art.origin.version)
        if not grant_rec then return false, refuse("INVALID", rerr or "build grant record", app_id) end
        complete[#complete + 1] = grant_rec
    end

    -- Build governed application admission record so Node admits the app and its policies.
    if #review.applications > 0 then
        local bindings: {AppBinding} = {}
        for _, app_id in ipairs(review.applications) do
            bindings[#bindings + 1] = {
                definition_id = app_id, policies = app_policies,
                thread_access = "none", close_grace_ms = 250,
            }
        end
        local adm_record: AdmissionRecord = {
            schema_revision = M.ADMISSION_SCHEMA,
            workspace_id = review.slot.workspace,
            overlay_owner = review.owner,
            source_node = review.origin.node,
            source_workspace = review.slot.name,
            artifact_digest = art.digest,
            identity_generation = generation,
            bindings = bindings,
        }
        complete[#complete + 1] = {
            id = M.admission_id(review.owner),
            kind = "registry.entry",
            meta = {type = M.ADMISSION_SCHEMA},
            data = adm_record,
        }
    end

    return M.reconcile_entries(review.owner, complete)
end

-- Read governed application admissions for src/node/application.lua.
type MeasuredAdmission = {id: string, record: AdmissionRecord, digest: string}
type Selection = {governed: {MeasuredAdmission}, packages: {MeasuredAdmission}}

function M.read_admissions(pinned: registry.Snapshot, _revision: string, workspace_id: string, _node_id: string): (Selection?, string?)
    local entries, find_err = pinned:find({[".kind"] = "registry.entry", ["meta.type"] = M.ADMISSION_SCHEMA})
    if find_err then return nil, tostring(find_err) end
    local governed: {MeasuredAdmission} = {}
    for _, entry in ipairs(entries or {}) do
        local data = bounds.object(entry.data)
        local owner = data and bounds.id(data.overlay_owner) or nil
        if data and owner and data.workspace_id == workspace_id and entry.id == M.admission_id(owner) then
            local decoded_bindings, berr = M.bindings(data.bindings)
            if decoded_bindings then
                local rec: AdmissionRecord = {
                    schema_revision = M.ADMISSION_SCHEMA,
                    workspace_id = workspace_id,
                    overlay_owner = owner,
                    source_node = tostring(data.source_node or ""),
                    source_workspace = tostring(data.source_workspace or ""),
                    artifact_digest = tostring(data.artifact_digest or ""),
                    identity_generation = math.floor(tonumber(data.identity_generation) or 1),
                    bindings = decoded_bindings,
                }
                local bytes = canonical.encode(rec) or ""
                governed[#governed + 1] = {id = entry.id, record = rec, digest = tostring(hash.sha256(bytes) or "")}
            end
        end
    end
    table.sort(governed, function(a: MeasuredAdmission, b: MeasuredAdmission): boolean return a.id < b.id end)
    return {governed = governed, packages = {}}, nil
end

function M.catalog_revision(workspace_id: string): string
    local installs = store.list_installs(workspace_id) or {}
    local parts: {string} = {}
    for _, inst in ipairs(installs) do
        parts[#parts + 1] = inst.slot.name .. ":" .. tostring(inst.generation) .. ":" .. tostring(inst.applied_digest or "")
    end
    return tostring(hash.sha256(table.concat(parts, "\n")) or "empty")
end

-- Driver admission readers (for harness and credentials).
local function each_driver_overlay(fn: ({Object}) -> ())
    for _, inst in ipairs(store.list_all_installs() or {}) do
        if inst.applied_digest and inst.slot.name:sub(1, 7) == "driver." then
            local owner = admission.overlay_owner(inst.slot.workspace, inst.slot.name)
            local ov = owner and registry.overlay(owner) or nil
            fn((ov and ov:entries() or {}) :: {Object})
        end
    end
end

function M.driver_bindings(): {string}
    local bindings: {string}, seen: {[string]: boolean} = {}, {}
    each_driver_overlay(function(rows: {Object})
        for _, id in ipairs(driver_access.bindings(rows) or {}) do
            if not seen[id] then seen[id] = true; bindings[#bindings + 1] = id end
        end
    end)
    table.sort(bindings)
    return bindings
end

function M.driver_logins(): {{provider: string, format: string, path: string}}
    local logins: {{provider: string, format: string, path: string}}, seen: {[string]: boolean} = {}, {}
    each_driver_overlay(function(rows: {Object})
        for _, item in ipairs(driver_access.logins(rows) or {}) do
            if not seen[item.provider] then seen[item.provider] = true; logins[#logins + 1] = item end
        end
    end)
    table.sort(logins, function(a, b) return a.provider < b.provider end)
    return logins
end

return M

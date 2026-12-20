-- SPDX-License-Identifier: MIT
-- SQLite persistence for gov_artifact, gov_install, and gov_database.
-- All state transitions on gov_install are generation-fenced (CAS).
local sql = require("sql")
local json = require("json")
local time = require("time")
local registry = require("registry")
local bounds = require("bounds")

local M = {}

local DB_REF = "bee.gov:database_ref"

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Slot = {workspace: string, name: string}
type Origin = {node: string, component: string, version: string, maker: string}
type ArtifactRow = {digest: string, bytes: string, title: string, origin: Origin}
type DatabaseRow = {name: string, id: string, path: string}
type InstallRow = {
    slot: Slot, generation: integer, wanted_digest: string?, approval_id: string?,
    review: Object?, applied_digest: string?, applied_review: Object?,
    previous_digest: string?, previous_review: Object?, problem: Refusal?, follow: boolean,
}

local function refuse(code: string, message: string, target: string?): Refusal
    return {code = code, target = target, message = message, remedy = "refresh state and retry"}
end

function M.database_resource(): string
    local ref = registry.get(DB_REF)
    local data = ref and bounds.object(ref.data) or nil
    local target = (ref and type((ref :: Object).resource_ref) == "string" and ((ref :: Object).resource_ref :: string))
        or (data and bounds.id(data.resource_ref)) or "bee:db"
    return target
end

function M.open(resource: string?): (sql.DB?, Refusal?)
    local db, err = sql.get(resource or M.database_resource())
    if not db then return nil, refuse("UNAVAILABLE", tostring(err or "governance database unavailable")) end
    return db, nil
end

local function now_ms(): integer
    return math.floor(time.now():unix_nano() / 1000000)
end

local function decode_json(raw: unknown): Object?
    if raw == nil or raw == "" then return nil end
    if type(raw) ~= "string" then return nil end
    local ok, decoded = pcall(json.decode, raw)
    if not ok then return nil end
    return bounds.object(decoded)
end

local function encode_opt(val: unknown): string?
    if val == nil then return nil end
    return assert(json.encode(val))
end

local function row_to_install(row: Object): InstallRow
    local prob = decode_json(row.problem)
    return {
        slot = {workspace = tostring(row.workspace), name = tostring(row.slot)},
        generation = math.floor(tonumber(row.generation) or 0),
        wanted_digest = type(row.wanted_digest) == "string" and row.wanted_digest ~= "" and (row.wanted_digest :: string) or nil,
        approval_id = type(row.approval_id) == "string" and row.approval_id ~= "" and (row.approval_id :: string) or nil,
        review = decode_json(row.review),
        applied_digest = type(row.applied_digest) == "string" and row.applied_digest ~= "" and (row.applied_digest :: string) or nil,
        applied_review = decode_json(row.applied_review),
        previous_digest = type(row.previous_digest) == "string" and row.previous_digest ~= "" and (row.previous_digest :: string) or nil,
        previous_review = decode_json(row.previous_review),
        problem = prob and (prob :: Refusal) or nil,
        follow = tonumber(row.follow) == 1,
    }
end

-- Immutable artifacts.
function M.save_artifact(art: ArtifactRow, resource: string?): (string?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local existing, qerr = db:query("SELECT bytes FROM gov_artifact WHERE digest = ?", {art.digest})
    if qerr then db:release(); return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if existing and #existing > 0 then
        db:release()
        if existing[1].bytes ~= art.bytes then
            return nil, refuse("CONFLICT", "stored artifact bytes differ for digest " .. art.digest, art.digest)
        end
        return art.digest, nil
    end
    local _, ierr = db:execute(
        "INSERT OR IGNORE INTO gov_artifact(digest, bytes, title, origin, created_at) VALUES (?, ?, ?, ?, ?)",
        {art.digest, art.bytes, art.title, assert(json.encode(art.origin)), now_ms()})
    db:release()
    if ierr then return nil, refuse("UNAVAILABLE", tostring(ierr)) end
    return art.digest, nil
end

function M.get_artifact(digest: string, resource: string?): (ArtifactRow?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local rows, qerr = db:query("SELECT digest, bytes, title, origin FROM gov_artifact WHERE digest = ?", {digest})
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if not rows or #rows == 0 then return nil, refuse("NOT_FOUND", "artifact not found", digest) end
    local r = rows[1]
    local origin = decode_json(r.origin)
    if not origin then return nil, refuse("INVALID", "stored artifact origin is malformed", digest) end
    return {digest = tostring(r.digest), bytes = tostring(r.bytes), title = tostring(r.title), origin = origin :: Origin}, nil
end

-- Install rows.
function M.get_install(slot: Slot, resource: string?): (InstallRow?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local rows, qerr = db:query(
        "SELECT workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow FROM gov_install WHERE workspace = ? AND slot = ?",
        {slot.workspace, slot.name})
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if not rows or #rows == 0 then return nil, nil end
    return row_to_install(rows[1]), nil
end

function M.list_installs(workspace: string, resource: string?): ({InstallRow}?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local rows, qerr = db:query(
        "SELECT workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow FROM gov_install WHERE workspace = ? ORDER BY slot ASC",
        {workspace})
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    local out: {InstallRow} = {}
    for _, r in ipairs(rows or {}) do out[#out + 1] = row_to_install(r) end
    return out, nil
end

function M.list_all_installs(resource: string?): ({InstallRow}?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local rows, qerr = db:query(
        "SELECT workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow FROM gov_install ORDER BY workspace ASC, slot ASC")
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    local out: {InstallRow} = {}
    for _, r in ipairs(rows or {}) do out[#out + 1] = row_to_install(r) end
    return out, nil
end

function M.find_by_approval(approval_id: string, resource: string?): (InstallRow?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local rows, qerr = db:query(
        "SELECT workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow FROM gov_install WHERE approval_id = ?",
        {approval_id})
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    if not rows or #rows == 0 then return nil, nil end
    return row_to_install(rows[1]), nil
end

-- Generation-fenced CAS update (increments generation by 1 on every intent change).
type Patch = {
    wanted_digest: string?, set_wanted: boolean?,
    approval_id: string?, set_approval: boolean?,
    review: Object?, set_review: boolean?,
    applied_digest: string?, set_applied: boolean?,
    applied_review: Object?, set_applied_review: boolean?,
    previous_digest: string?, set_previous: boolean?,
    previous_review: Object?, set_previous_review: boolean?,
    problem: Refusal?, set_problem: boolean?,
    follow: boolean?, set_follow: boolean?,
    bump_generation: boolean?,
}

function M.cas_install(slot: Slot, expected_generation: integer, patch: Patch, resource: string?): (InstallRow?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local tx, berr = db:begin()
    if not tx then db:release(); return nil, refuse("UNAVAILABLE", tostring(berr)) end
    local rows, qerr = tx:query(
        "SELECT workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow FROM gov_install WHERE workspace = ? AND slot = ?",
        {slot.workspace, slot.name})
    if qerr then tx:rollback(); db:release(); return nil, refuse("UNAVAILABLE", tostring(qerr)) end
    local current = (rows and #rows > 0) and row_to_install(rows[1]) or nil
    local cur_gen = current and current.generation or 0
    if cur_gen ~= expected_generation then
        tx:rollback(); db:release()
        return nil, refuse("CONFLICT", "install generation changed (expected " .. tostring(expected_generation) .. ", found " .. tostring(cur_gen) .. ")", slot.name)
    end
    local next_gen = patch.bump_generation == false and cur_gen or (cur_gen + 1)
    local wanted = patch.set_wanted and patch.wanted_digest or (current and current.wanted_digest or nil)
    local appr = patch.set_approval and patch.approval_id or (current and current.approval_id or nil)
    local rev = patch.set_review and patch.review or (current and current.review or nil)
    local app_dig = patch.set_applied and patch.applied_digest or (current and current.applied_digest or nil)
    local app_rev = patch.set_applied_review and patch.applied_review or (current and current.applied_review or nil)
    local prev_dig = patch.set_previous and patch.previous_digest or (current and current.previous_digest or nil)
    local prev_rev = patch.set_previous_review and patch.previous_review or (current and current.previous_review or nil)
    local prob = patch.set_problem and patch.problem or (current and current.problem or nil)
    local follow_val = patch.set_follow and (patch.follow == true) or (current and current.follow == true or false)
    local ts = now_ms()
    if not current then
        local _, ierr = tx:execute(
            [[INSERT INTO gov_install(workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow, updated_at)
              VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)]],
            {slot.workspace, slot.name, next_gen, wanted, appr, encode_opt(rev), app_dig, encode_opt(app_rev),
             prev_dig, encode_opt(prev_rev), encode_opt(prob), follow_val and 1 or 0, ts})
        if ierr then tx:rollback(); db:release(); return nil, refuse("UNAVAILABLE", tostring(ierr)) end
    else
        local res, uerr = tx:execute(
            [[UPDATE gov_install SET generation = ?, wanted_digest = ?, approval_id = ?, review = ?,
              applied_digest = ?, applied_review = ?, previous_digest = ?, previous_review = ?,
              problem = ?, follow = ?, updated_at = ?
              WHERE workspace = ? AND slot = ? AND generation = ?]],
            {next_gen, wanted, appr, encode_opt(rev), app_dig, encode_opt(app_rev),
             prev_dig, encode_opt(prev_rev), encode_opt(prob), follow_val and 1 or 0, ts,
             slot.workspace, slot.name, expected_generation})
        if uerr then tx:rollback(); db:release(); return nil, refuse("UNAVAILABLE", tostring(uerr)) end
        if res and res.rows_affected == 0 then
            tx:rollback(); db:release()
            return nil, refuse("CONFLICT", "concurrent install modification detected", slot.name)
        end
    end
    local _, cerr = tx:commit()
    db:release()
    if cerr then return nil, refuse("UNAVAILABLE", tostring(cerr)) end
    return {
        slot = {workspace = slot.workspace, name = slot.name}, generation = next_gen,
        wanted_digest = wanted, approval_id = appr, review = rev,
        applied_digest = app_dig, applied_review = app_rev,
        previous_digest = prev_dig, previous_review = prev_rev,
        problem = prob, follow = follow_val,
    }, nil
end

-- Durable dedicated SQLite database identities (outlive app removal).
function M.save_databases(slot: Slot, databases: {DatabaseRow}, resource: string?): (boolean, Refusal?)
    if #databases == 0 then return true, nil end
    local db, err = M.open(resource)
    if not db then return false, err end
    for _, item in ipairs(databases) do
        local _, ierr = db:execute(
            "INSERT OR IGNORE INTO gov_database(workspace, slot, name, id, path) VALUES (?, ?, ?, ?, ?)",
            {slot.workspace, slot.name, item.name, item.id, item.path})
        if ierr then db:release(); return false, refuse("UNAVAILABLE", tostring(ierr)) end
    end
    db:release()
    return true, nil
end

function M.get_databases(slot: Slot, resource: string?): {DatabaseRow}
    local db = M.open(resource)
    if not db then return {} end
    local rows = db:query("SELECT name, id, path FROM gov_database WHERE workspace = ? AND slot = ? ORDER BY name ASC", {slot.workspace, slot.name})
    db:release()
    local out: {DatabaseRow} = {}
    for _, r in ipairs(rows or {}) do
        out[#out + 1] = {name = tostring(r.name), id = tostring(r.id), path = tostring(r.path)}
    end
    return out
end

function M.all_databases(resource: string?): {{workspace: string, slot: string, name: string, id: string, path: string}}
    local db = M.open(resource)
    if not db then return {} end
    local check = db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'gov_database'")
    if not check or #check == 0 then db:release(); return {} end
    local rows = db:query("SELECT workspace, slot, name, id, path FROM gov_database ORDER BY workspace ASC, slot ASC, name ASC")
    db:release()
    local out: {{workspace: string, slot: string, name: string, id: string, path: string}} = {}
    for _, r in ipairs(rows or {}) do
        out[#out + 1] = {workspace = tostring(r.workspace), slot = tostring(r.slot), name = tostring(r.name), id = tostring(r.id), path = tostring(r.path)}
    end
    return out
end

return M

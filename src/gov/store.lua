-- SPDX-License-Identifier: MIT
-- SQLite persistence for gov_artifact, gov_install, gov_slot_lock, and gov_database.
-- Cross-process slot mutations serialize via short-transaction durable leases with
-- monotonic fencing tokens; external I/O executes outside SQLite write locks.
local sql = require("sql")
local json = require("json")
local time = require("time")
local registry = require("registry")
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local transaction = require("transaction")

local M = {}

local DB_REF = "bee.gov:database_ref"
M.DEFAULT_LEASE_TTL_MS = 30000
M.MAX_LEASE_TTL_MS = 300000

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Slot = {workspace: string, name: string}
type Origin = {node: string, component: string, version: string, maker: string}
type ArtifactRow = {digest: string, bytes: string, title: string, origin: Origin}
type DatabaseRow = {name: string, id: string, path: string}
type AllDatabaseRow = {workspace: string, slot: string, name: string, id: string, path: string}
type InstallRow = {
    slot: Slot, generation: integer, wanted_digest: string?, approval_id: string?,
    review: Object?, review_malformed: boolean?, applied_digest: string?,
    applied_review: Object?, applied_review_malformed: boolean?,
    previous_digest: string?, previous_review: Object?, previous_review_malformed: boolean?,
    problem: Refusal?, follow: boolean,
}
type SlotLease = {
    slot: Slot, fence: integer, holder: string, operation: string,
    expires_at: integer, effect_active: boolean, recovered: boolean,
}
type FenceExpectation = {
    generation: integer,
    wanted_digest: string?, check_wanted: boolean?,
    approval_id: string?, check_approval: boolean?,
    review_digest: string?,
}
type ClockFn = () -> integer
type ClockSource = integer | ClockFn
type SlotOptions = {
    resource: string?, lease: SlotLease?, ttl_ms: integer?, now_ms: ClockSource?,
    effect_active: boolean?,
    check_wanted: boolean?, expected_wanted: string?,
    check_approval: boolean?, expected_approval: string?,
    expected_review_digest: string?,
}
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

local function refuse(code: string, message: string, target: string?): Refusal
    return {code = code, target = target, message = message, remedy = "refresh state and retry"}
end

local function valid_slot(slot: unknown): Slot?
    local obj = bounds.object(slot)
    local ws = obj and bounds.id(obj.workspace) or nil
    local name = obj and bounds.id(obj.name) or nil
    if not ws or not name then return nil end
    return {workspace = ws, name = name}
end

local function now_ms(clock: ClockSource?): integer
    if type(clock) == "number" then return math.floor(clock) end
    if type(clock) == "function" then return math.floor((clock :: ClockFn)()) end
    return math.floor(time.now():unix_nano() / 1000000)
end

local function lease_ttl(raw: integer?): integer
    if raw == nil then return M.DEFAULT_LEASE_TTL_MS end
    local v = bounds.integer(raw)
    if not v or v < 1 then return M.DEFAULT_LEASE_TTL_MS end
    return math.min(v, M.MAX_LEASE_TTL_MS)
end

local function decode_json(raw: unknown): (Object?, boolean)
    if raw == nil or raw == "" then return nil, false end
    if type(raw) ~= "string" then return nil, true end
    local ok, decoded = pcall(json.decode, raw)
    if not ok then return nil, true end
    local obj = bounds.object(decoded)
    if not obj then return nil, true end
    return obj, false
end

local function encode_opt(val: unknown): string?
    if val == nil then return nil end
    return assert(json.encode(val))
end

local function review_digest_of(rev: Object): string?
    local bytes = canonical.encode(rev, 262144)
    if not bytes then return nil end
    return hash.sha256(bytes)
end

local function result_refusal(res: transaction.Result, target: string?): Refusal
    local code = res.code or "UNAVAILABLE"
    if code == "INTERNAL" or code == "STORAGE" then code = "UNAVAILABLE" end
    return refuse(code, tostring(res.message or "governance storage error"), target)
end

function M.database_resource(): (string?, Refusal?)
    local ref = registry.get(DB_REF)
    if not ref then return "bee:db", nil end
    local ref_obj = bounds.object(ref)
    if not ref_obj then return nil, refuse("INVALID", "governance database reference is malformed", DB_REF) end
    if ref_obj.resource_ref ~= nil then
        local direct = bounds.id(ref_obj.resource_ref)
        if not direct then return nil, refuse("INVALID", "governance database resource_ref is invalid", DB_REF) end
        return direct, nil
    end
    local data = ref_obj.data ~= nil and bounds.object(ref_obj.data) or nil
    if ref_obj.data ~= nil and not data then
        return nil, refuse("INVALID", "governance database reference data is malformed", DB_REF)
    end
    if data and data.resource_ref ~= nil then
        local nested = bounds.id(data.resource_ref)
        if not nested then return nil, refuse("INVALID", "governance database resource_ref is invalid", DB_REF) end
        return nested, nil
    end
    return "bee:db", nil
end

function M.open(resource: string?): (sql.DB?, Refusal?)
    local target = resource
    if target == nil then
        local resolved, rerr = M.database_resource()
        if not resolved then return nil, rerr end
        target = resolved
    elseif not bounds.id(target) then
        return nil, refuse("INVALID", "database resource identifier is invalid")
    end
    local db, err = sql.get(assert(target))
    if not db then return nil, refuse("UNAVAILABLE", tostring(err or "governance database unavailable")) end
    return db, nil
end

local function row_to_install(row: Object): InstallRow
    local rev, rev_bad = decode_json(row.review)
    local app_rev, app_bad = decode_json(row.applied_review)
    local prev_rev, prev_bad = decode_json(row.previous_review)
    local prob = decode_json(row.problem)
    return {
        slot = {workspace = tostring(row.workspace), name = tostring(row.slot)},
        generation = math.floor(tonumber(row.generation) or 0),
        wanted_digest = type(row.wanted_digest) == "string" and row.wanted_digest ~= "" and (row.wanted_digest :: string) or nil,
        approval_id = type(row.approval_id) == "string" and row.approval_id ~= "" and (row.approval_id :: string) or nil,
        review = rev,
        review_malformed = rev_bad or nil,
        applied_digest = type(row.applied_digest) == "string" and row.applied_digest ~= "" and (row.applied_digest :: string) or nil,
        applied_review = app_rev,
        applied_review_malformed = app_bad or nil,
        previous_digest = type(row.previous_digest) == "string" and row.previous_digest ~= "" and (row.previous_digest :: string) or nil,
        previous_review = prev_rev,
        previous_review_malformed = prev_bad or nil,
        problem = prob and (prob :: Refusal) or nil,
        follow = tonumber(row.follow) == 1,
    }
end

local function read_install_tx(tx: sql.Transaction, slot: Slot): (InstallRow?, transaction.Result?)
    local rows, qerr = tx:query(
        "SELECT workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow FROM gov_install WHERE workspace = ? AND slot = ?",
        {slot.workspace, slot.name})
    if qerr then return nil, transaction.sql_failure(qerr, "read install row") end
    if not rows or #rows == 0 then return nil, nil end
    return row_to_install(rows[1]), nil
end

local function verify_and_renew_lease_tx(tx: sql.Transaction, lease: SlotLease, ts: integer, ttl: integer, set_active: boolean?): transaction.Result?
    local rows, qerr = tx:query(
        "SELECT fence, holder, expires_at, effect_active FROM gov_slot_lock WHERE workspace = ? AND slot = ?",
        {lease.slot.workspace, lease.slot.name})
    if qerr then return transaction.sql_failure(qerr, "read slot lease") end
    if not rows or #rows == 0 then
        return transaction.failure("CONFLICT", "slot lease is not held")
    end
    local r = rows[1]
    local cur_fence = math.floor(tonumber(r.fence) or 0)
    local cur_holder = type(r.holder) == "string" and r.holder ~= "" and (r.holder :: string) or nil
    local cur_exp = math.floor(tonumber(r.expires_at) or 0)
    local cur_active = tonumber(r.effect_active) == 1
    if cur_fence ~= lease.fence or cur_holder ~= lease.holder or (cur_exp <= ts and not cur_active) then
        return transaction.failure("CONFLICT", "slot lease fence lost")
    end
    local next_active = cur_active
    if set_active == true then next_active = true
    elseif set_active == false then next_active = false end
    local next_exp = ts + ttl
    local res, uerr = tx:execute(
        "UPDATE gov_slot_lock SET expires_at = ?, effect_active = ?, updated_at = ? WHERE workspace = ? AND slot = ? AND fence = ? AND holder = ?",
        {next_exp, next_active and 1 or 0, ts, lease.slot.workspace, lease.slot.name, lease.fence, lease.holder})
    if uerr then return transaction.sql_failure(uerr, "renew slot lease") end
    if not res or res.rows_affected ~= 1 then
        return transaction.failure("CONFLICT", "slot lease fence lost")
    end
    lease.expires_at = next_exp
    lease.effect_active = next_active
    return nil
end

local function check_expectation_tx(tx: sql.Transaction, slot: Slot, exp: FenceExpectation): (InstallRow?, transaction.Result?)
    local current, rerr = read_install_tx(tx, slot)
    if rerr then return nil, rerr end
    local cur_gen = current and current.generation or 0
    if cur_gen ~= exp.generation then
        return nil, transaction.failure("CONFLICT", "install generation changed (expected " .. tostring(exp.generation) .. ", found " .. tostring(cur_gen) .. ")")
    end
    if exp.check_wanted then
        local cur_wanted = current and current.wanted_digest or nil
        if cur_wanted ~= exp.wanted_digest then
            return nil, transaction.failure("CONFLICT", "install wanted digest changed")
        end
    end
    if exp.check_approval then
        local cur_appr = current and current.approval_id or nil
        if cur_appr ~= exp.approval_id then
            return nil, transaction.failure("CONFLICT", "install approval identity changed")
        end
    end
    if exp.review_digest ~= nil then
        if not current or current.review_malformed or not current.review then
            return nil, transaction.failure("INVALID", "persisted review is missing or malformed")
        end
        local dig = review_digest_of(current.review)
        if not dig or dig ~= exp.review_digest then
            return nil, transaction.failure("CONFLICT", "persisted review digest changed")
        end
    end
    return current, nil
end

-- Durable cross-process per-slot lease with monotonic fence and TTL crash recovery.
function M.acquire_slot(slot_raw: Slot, operation: string, opts: SlotOptions?): (SlotLease?, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot or not bounds.id(operation) then
        return nil, refuse("INVALID", "slot and operation identifiers are required")
    end
    local cfg = opts or {}
    local db, err = M.open(cfg.resource)
    if not db then return nil, err end
    local ts = now_ms(cfg.now_ms)
    local ttl = lease_ttl(cfg.ttl_ms)
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local rows, qerr = tx:query(
            "SELECT fence, holder, operation, expires_at, effect_active FROM gov_slot_lock WHERE workspace = ? AND slot = ?",
            {slot.workspace, slot.name})
        if qerr then return transaction.sql_failure(qerr, "read slot lock") end
        if rows and #rows > 0 then
            local r = rows[1]
            local cur_fence = math.floor(tonumber(r.fence) or 0)
            local cur_holder = type(r.holder) == "string" and r.holder ~= "" and (r.holder :: string) or nil
            local cur_op = type(r.operation) == "string" and r.operation ~= "" and (r.operation :: string) or "mutation"
            local cur_exp = math.floor(tonumber(r.expires_at) or 0)
            local cur_active = tonumber(r.effect_active) == 1
            if cur_holder and (cur_active or cur_exp > ts) then
                local msg = cur_active and ("slot external effect is active (" .. cur_op .. ")")
                    or ("slot mutation is already running (" .. cur_op .. ")")
                return transaction.failure("BUSY", msg)
            end
            local next_fence = cur_fence + 1
            local holder = operation .. ":" .. tostring(next_fence) .. ":" .. tostring(ts)
            local next_exp = ts + ttl
            local ures, uerr = tx:execute(
                "UPDATE gov_slot_lock SET fence = ?, holder = ?, operation = ?, expires_at = ?, effect_active = 0, updated_at = ? WHERE workspace = ? AND slot = ? AND fence = ?",
                {next_fence, holder, operation, next_exp, ts, slot.workspace, slot.name, cur_fence})
            if uerr then return transaction.sql_failure(uerr, "acquire slot lock") end
            if not ures or ures.rows_affected ~= 1 then
                return transaction.failure("BUSY", "concurrent slot lock acquisition")
            end
            local lease: SlotLease = {
                slot = slot, fence = next_fence, holder = holder, operation = operation,
                expires_at = next_exp, effect_active = false,
                recovered = cur_holder ~= nil and cur_exp <= ts,
            }
            return transaction.success(lease, false)
        end
        local next_fence = 1
        local holder = operation .. ":1:" .. tostring(ts)
        local next_exp = ts + ttl
        local _, ierr = tx:execute(
            "INSERT INTO gov_slot_lock(workspace, slot, fence, holder, operation, expires_at, effect_active, updated_at) VALUES (?, ?, ?, ?, ?, ?, 0, ?)",
            {slot.workspace, slot.name, next_fence, holder, operation, next_exp, ts})
        if ierr then return transaction.sql_failure(ierr, "insert slot lock") end
        local lease: SlotLease = {
            slot = slot, fence = next_fence, holder = holder, operation = operation,
            expires_at = next_exp, effect_active = false, recovered = false,
        }
        return transaction.success(lease, false)
    end))
    if not res.ok then return nil, result_refusal(res, slot.name) end
    return res.value :: SlotLease, nil
end

function M.release_slot(lease: SlotLease, opts: SlotOptions?): (boolean, Refusal?)
    local cfg = opts or {}
    local db, err = M.open(cfg.resource)
    if not db then return false, err end
    local ts = now_ms(cfg.now_ms)
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local _, uerr = tx:execute(
            "UPDATE gov_slot_lock SET holder = NULL, operation = NULL, expires_at = 0, effect_active = 0, updated_at = ? WHERE workspace = ? AND slot = ? AND fence = ? AND holder = ?",
            {ts, lease.slot.workspace, lease.slot.name, lease.fence, lease.holder})
        if uerr then return transaction.sql_failure(uerr, "release slot lock") end
        return transaction.success(true, false)
    end))
    if not res.ok then return false, result_refusal(res, lease.slot.name) end
    return true, nil
end

-- Verify live lease ownership, renew TTL, and prove exact generation/digest/review before external effects.
function M.prove_slot_fence(lease: SlotLease, expected: FenceExpectation?, opts: SlotOptions?): (boolean, Refusal?)
    local cfg = opts or {}
    local db, err = M.open(cfg.resource)
    if not db then return false, err end
    local ts = now_ms(cfg.now_ms)
    local ttl = lease_ttl(cfg.ttl_ms)
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local lerr = verify_and_renew_lease_tx(tx, lease, ts, ttl, cfg.effect_active)
        if lerr then return lerr end
        if expected then
            local _, eerr = check_expectation_tx(tx, lease.slot, expected)
            if eerr then return eerr end
        end
        return transaction.success(true, false)
    end))
    if not res.ok then return false, result_refusal(res, lease.slot.name) end
    return true, nil
end

-- Run an external effect outside any DB write transaction while marking the
-- slot lease non-stealable (effect_active = 1) until the effect returns or
-- exclusive startup recovery runs clear_stale_leases.
function M.run_slot_effect(lease: SlotLease, expected: FenceExpectation?, opts: SlotOptions?, fn: () -> (boolean, Refusal?)): (boolean, Refusal?)
    local cfg = opts or {}
    local ok_f, ferr = M.prove_slot_fence(lease, expected, {
        resource = cfg.resource, lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
        effect_active = true,
    })
    if not ok_f then return false, ferr end
    local ok_run, eff_ok, eff_err = pcall(fn)
    local ok_end, end_err = M.prove_slot_fence(lease, nil, {
        resource = cfg.resource, lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
        effect_active = false,
    })
    if not ok_run then return false, refuse("INTERNAL", tostring(eff_ok), lease.slot.name) end
    if not ok_end then return false, end_err end
    return eff_ok == true, eff_err
end

-- Boot crash recovery: invalidate any abandoned slot leases and bump their fence tokens.
function M.clear_stale_leases(opts: SlotOptions?): (integer?, Refusal?)
    local cfg = opts or {}
    local db, err = M.open(cfg.resource)
    if not db then return nil, err end
    local ts = now_ms(cfg.now_ms)
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local ures, uerr = tx:execute(
            "UPDATE gov_slot_lock SET fence = fence + 1, holder = NULL, operation = NULL, expires_at = 0, effect_active = 0, updated_at = ? WHERE holder IS NOT NULL",
            {ts})
        if uerr then return transaction.sql_failure(uerr, "clear stale slot leases") end
        return transaction.success(ures and ures.rows_affected or 0, false)
    end))
    if not res.ok then return nil, result_refusal(res) end
    return math.floor(tonumber(res.value) or 0), nil
end

function M.with_slot_lock(slot_raw: Slot, operation: string, opts: SlotOptions?, fn: (SlotLease) -> (any, Refusal?, any)): (any, Refusal?, any)
    local slot = valid_slot(slot_raw)
    if not slot then return nil, refuse("INVALID", "slot identifier is required"), nil end
    local cfg = opts or {}
    if cfg.lease then
        local existing = cfg.lease
        if existing.slot.workspace ~= slot.workspace or existing.slot.name ~= slot.name then
            return nil, refuse("INVALID", "slot lease does not match target slot", slot.name), nil
        end
        return fn(existing)
    end
    local lease, aerr = M.acquire_slot(slot, operation, cfg)
    if not lease then return nil, aerr, nil end
    local ok_run, out, ref_err, extra = pcall(fn, lease)
    M.release_slot(lease, cfg)
    if not ok_run then return nil, refuse("INTERNAL", tostring(out), slot.name), nil end
    return out, ref_err, extra
end

-- Immutable artifacts.
function M.save_artifact(art: ArtifactRow, resource: string?): (string?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local ts = now_ms(nil)
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        local existing, qerr = tx:query("SELECT bytes FROM gov_artifact WHERE digest = ?", {art.digest})
        if qerr then return transaction.sql_failure(qerr, "read artifact") end
        if existing and #existing > 0 then
            if existing[1].bytes ~= art.bytes then
                return transaction.failure("CONFLICT", "stored artifact bytes differ for digest " .. art.digest)
            end
            return transaction.success(art.digest, true)
        end
        local _, ierr = tx:execute(
            "INSERT INTO gov_artifact(digest, bytes, title, origin, created_at) VALUES (?, ?, ?, ?, ?)",
            {art.digest, art.bytes, art.title, assert(json.encode(art.origin)), ts})
        if ierr then return transaction.sql_failure(ierr, "insert artifact") end
        return transaction.success(art.digest, false)
    end))
    if not res.ok then return nil, result_refusal(res, art.digest) end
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
    local origin, bad = decode_json(r.origin)
    if bad or not origin then return nil, refuse("INVALID", "stored artifact origin is malformed", digest) end
    return {digest = tostring(r.digest), bytes = tostring(r.bytes), title = tostring(r.title), origin = origin :: Origin}, nil
end

-- Install rows.
function M.get_install(slot_raw: Slot, resource: string?): (InstallRow?, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return nil, refuse("INVALID", "slot identifier is invalid") end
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

type CasOptions = string | SlotOptions

-- Generation-fenced and lease-fenced CAS update (increments generation by 1 on intent change).
function M.cas_install(slot_raw: Slot, expected_generation: integer, patch: Patch, resource_or_opts: CasOptions?): (InstallRow?, Refusal?)
    local slot = valid_slot(slot_raw)
    local exp_gen = bounds.integer(expected_generation)
    if not slot or not exp_gen or exp_gen < 0 then
        return nil, refuse("INVALID", "valid slot and nonnegative expected_generation are required")
    end
    local cfg: SlotOptions = type(resource_or_opts) == "table" and (resource_or_opts :: SlotOptions)
        or {resource = type(resource_or_opts) == "string" and (resource_or_opts :: string) or nil}
    local db, err = M.open(cfg.resource)
    if not db then return nil, err end
    local ts = now_ms(cfg.now_ms)
    local ttl = lease_ttl(cfg.ttl_ms)
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        if cfg.lease then
            if cfg.lease.slot.workspace ~= slot.workspace or cfg.lease.slot.name ~= slot.name then
                return transaction.failure("INVALID", "slot lease does not match target slot")
            end
            local lerr = verify_and_renew_lease_tx(tx, cfg.lease, ts, ttl)
            if lerr then return lerr end
        end
        local exp: FenceExpectation = {
            generation = exp_gen,
            check_wanted = cfg.check_wanted, wanted_digest = cfg.expected_wanted,
            check_approval = cfg.check_approval, approval_id = cfg.expected_approval,
            review_digest = cfg.expected_review_digest,
        }
        local current, cerr = check_expectation_tx(tx, slot, exp)
        if cerr then return cerr end
        local cur_gen = current and current.generation or 0
        local next_gen = patch.bump_generation == false and cur_gen or (cur_gen + 1)
        local wanted: string? = current and current.wanted_digest or nil
        if patch.set_wanted then wanted = patch.wanted_digest end
        local appr: string? = current and current.approval_id or nil
        if patch.set_approval then appr = patch.approval_id end
        local rev: Object? = current and current.review or nil
        if patch.set_review then rev = patch.review end
        local app_dig: string? = current and current.applied_digest or nil
        if patch.set_applied then app_dig = patch.applied_digest end
        local app_rev: Object? = current and current.applied_review or nil
        if patch.set_applied_review then app_rev = patch.applied_review end
        local prev_dig: string? = current and current.previous_digest or nil
        if patch.set_previous then prev_dig = patch.previous_digest end
        local prev_rev: Object? = current and current.previous_review or nil
        if patch.set_previous_review then prev_rev = patch.previous_review end
        local prob: Refusal? = current and current.problem or nil
        if patch.set_problem then prob = patch.problem end
        local follow_val = current and current.follow == true or false
        if patch.set_follow then follow_val = patch.follow == true end
        if not current then
            local _, ierr = tx:execute(
                [[INSERT INTO gov_install(workspace, slot, generation, wanted_digest, approval_id, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow, updated_at)
                  VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)]],
                {slot.workspace, slot.name, next_gen, wanted, appr, encode_opt(rev), app_dig, encode_opt(app_rev),
                 prev_dig, encode_opt(prev_rev), encode_opt(prob), follow_val and 1 or 0, ts})
            if ierr then return transaction.sql_failure(ierr, "insert install row") end
        else
            local ures, uerr = tx:execute(
                [[UPDATE gov_install SET generation = ?, wanted_digest = ?, approval_id = ?, review = ?,
                  applied_digest = ?, applied_review = ?, previous_digest = ?, previous_review = ?,
                  problem = ?, follow = ?, updated_at = ?
                  WHERE workspace = ? AND slot = ? AND generation = ?]],
                {next_gen, wanted, appr, encode_opt(rev), app_dig, encode_opt(app_rev),
                 prev_dig, encode_opt(prev_rev), encode_opt(prob), follow_val and 1 or 0, ts,
                 slot.workspace, slot.name, exp_gen})
            if uerr then return transaction.sql_failure(uerr, "update install row") end
            if not ures or ures.rows_affected == 0 then
                return transaction.failure("CONFLICT", "concurrent install modification detected")
            end
        end
        local updated: InstallRow = {
            slot = {workspace = slot.workspace, name = slot.name}, generation = next_gen,
            wanted_digest = wanted, approval_id = appr, review = rev,
            applied_digest = app_dig, applied_review = app_rev,
            previous_digest = prev_dig, previous_review = prev_rev,
            problem = prob, follow = follow_val,
        }
        return transaction.success(updated, false)
    end))
    if not res.ok then return nil, result_refusal(res, slot.name) end
    return res.value :: InstallRow, nil
end

-- Durable dedicated SQLite database identities (outlive app removal).
function M.save_databases(slot_raw: Slot, databases: {DatabaseRow}, resource: string?): (boolean, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return false, refuse("INVALID", "slot identifier is invalid") end
    if #databases == 0 then return true, nil end
    local db, err = M.open(resource)
    if not db then return false, err end
    local res = transaction.release(db, "gov", transaction.write(db, "gov", function(tx: sql.Transaction): transaction.Result
        for _, item in ipairs(databases) do
            local _, ierr = tx:execute(
                "INSERT OR IGNORE INTO gov_database(workspace, slot, name, id, path) VALUES (?, ?, ?, ?, ?)",
                {slot.workspace, slot.name, item.name, item.id, item.path})
            if ierr then return transaction.sql_failure(ierr, "save database identity") end
        end
        return transaction.success(true, false)
    end))
    if not res.ok then return false, result_refusal(res, slot.name) end
    return true, nil
end

function M.get_databases(slot_raw: Slot, resource: string?): ({DatabaseRow}, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return {}, refuse("INVALID", "slot identifier is invalid") end
    local db, err = M.open(resource)
    if not db then return {}, err end
    local rows, qerr = db:query("SELECT name, id, path FROM gov_database WHERE workspace = ? AND slot = ? ORDER BY name ASC", {slot.workspace, slot.name})
    db:release()
    if qerr then return {}, refuse("UNAVAILABLE", tostring(qerr), slot.name) end
    local out: {DatabaseRow} = {}
    for _, r in ipairs(rows or {}) do
        out[#out + 1] = {name = tostring(r.name), id = tostring(r.id), path = tostring(r.path)}
    end
    return out, nil
end

function M.all_databases(resource: string?): ({AllDatabaseRow}, Refusal?)
    local db, err = M.open(resource)
    if not db then return {}, err end
    local check, cerr = db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'gov_database'")
    if cerr then db:release(); return {}, refuse("UNAVAILABLE", tostring(cerr)) end
    if not check or #check == 0 then db:release(); return {}, nil end
    local rows, qerr = db:query("SELECT workspace, slot, name, id, path FROM gov_database ORDER BY workspace ASC, slot ASC, name ASC")
    db:release()
    if qerr then return {}, refuse("UNAVAILABLE", tostring(qerr)) end
    local out: {AllDatabaseRow} = {}
    for _, r in ipairs(rows or {}) do
        out[#out + 1] = {workspace = tostring(r.workspace), slot = tostring(r.slot), name = tostring(r.name), id = tostring(r.id), path = tostring(r.path)}
    end
    return out, nil
end

return M

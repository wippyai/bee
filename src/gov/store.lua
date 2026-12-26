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
local outcome = require("outcome")
local clock = require("clock")

local M = {}

local DB_REF = "bee.gov:database_ref"
local INSTALL_COLS = "workspace, slot, generation, wanted_digest, approval_id, approved, review, applied_digest, applied_review, previous_digest, previous_review, problem, follow"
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
    slot: Slot, generation: integer, wanted_digest: string?, approval_id: string?, approved: boolean?,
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
type ApprovalOutcome = {state: outcome.State, result: Object}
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
    -- what became of the approved change this patch closes
    outcome: ApprovalOutcome?,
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

function M.now_ms(clock: ClockSource?): integer
    if type(clock) == "number" then return math.floor(clock) end
    if type(clock) == "function" then return math.floor((clock :: ClockFn)()) end
    return math.floor(time.now():unix_nano() / 1000000)
end

local now_ms = M.now_ms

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

local function nonempty_str(v: unknown): string?
    return type(v) == "string" and v ~= "" and (v :: string) or nil
end

local function pick_opt<T>(set: boolean?, next_val: T?, cur_val: T?): T?
    if set then return next_val end
    return cur_val
end

local function result_refusal(res: transaction.Result, target: string?): Refusal
    local code = res.code or "UNAVAILABLE"
    if code == "INTERNAL" or code == "STORAGE" then code = "UNAVAILABLE" end
    return refuse(code, tostring(res.message or "governance storage error"), target)
end

local function check_ref(container: Object, ref_id: string): (string?, boolean, Refusal?)
    if container.resource_ref == nil then return nil, false, nil end
    local id = bounds.id(container.resource_ref)
    if not id then return nil, false, refuse("INVALID", "resource_ref is invalid", ref_id) end
    return id, true, nil
end

function M.resolve_ref(ref_id: string, default_ref: string): (string?, Refusal?)
    local ref = registry.get(ref_id)
    if not ref then return default_ref, nil end
    local ref_obj = bounds.object(ref)
    if not ref_obj then return nil, refuse("INVALID", "resource reference is malformed", ref_id) end
    local direct, has_direct, derr = check_ref(ref_obj, ref_id)
    if derr then return nil, derr end
    local nested: string?, has_nested: boolean = nil, false
    if ref_obj.data ~= nil then
        local data = bounds.object(ref_obj.data)
        if not data then return nil, refuse("INVALID", "resource reference data is malformed", ref_id) end
        local nerr: Refusal?
        nested, has_nested, nerr = check_ref(data, ref_id)
        if nerr then return nil, nerr end
    end
    if has_direct and has_nested and direct ~= nested then
        return nil, refuse("INVALID", "resource reference conflicts with data.resource_ref", ref_id)
    end
    return direct or nested or default_ref, nil
end

function M.database_resource(): (string?, Refusal?)
    return M.resolve_ref(DB_REF, "bee:db")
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

local function query_rows(resource: string?, query: string, params: {unknown}?, target: string?): ({Object}?, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local rows, qerr = db:query(query, params)
    db:release()
    if qerr then return nil, refuse("UNAVAILABLE", tostring(qerr), target) end
    return (rows or {}) :: {Object}, nil
end

local function in_write_tx(resource: string?, target: string?, fn: (sql.Transaction) -> transaction.Result): (unknown, Refusal?)
    local db, err = M.open(resource)
    if not db then return nil, err end
    local res = transaction.release(db, "gov", transaction.write(db, "gov", fn))
    if not res.ok then return nil, result_refusal(res, target) end
    return res.value, nil
end

local function row_to_install(row: Object): InstallRow
    local rev, rev_bad = decode_json(row.review)
    local app_rev, app_bad = decode_json(row.applied_review)
    local prev_rev, prev_bad = decode_json(row.previous_review)
    local prob = decode_json(row.problem)
    return {
        slot = {workspace = tostring(row.workspace), name = tostring(row.slot)},
        generation = math.floor(tonumber(row.generation) or 0),
        wanted_digest = nonempty_str(row.wanted_digest), approval_id = nonempty_str(row.approval_id),
        approved = tonumber(row.approved) == 1 or nil, review = rev, review_malformed = rev_bad or nil,
        applied_digest = nonempty_str(row.applied_digest), applied_review = app_rev, applied_review_malformed = app_bad or nil,
        previous_digest = nonempty_str(row.previous_digest), previous_review = prev_rev, previous_review_malformed = prev_bad or nil,
        problem = prob and (prob :: Refusal) or nil, follow = tonumber(row.follow) == 1,
    }
end

local function read_install_tx(tx: sql.Transaction, slot: Slot): (InstallRow?, transaction.Result?)
    local rows, qerr = tx:query(
        "SELECT " .. INSTALL_COLS .. " FROM gov_install WHERE workspace = ? AND slot = ?",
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
    local cur_holder = nonempty_str(r.holder)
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
    if exp.check_wanted and (current and current.wanted_digest or nil) ~= exp.wanted_digest then
        return nil, transaction.failure("CONFLICT", "install wanted digest changed")
    end
    if exp.check_approval and (current and current.approval_id or nil) ~= exp.approval_id then
        return nil, transaction.failure("CONFLICT", "install approval identity changed")
    end
    if exp.review_digest ~= nil then
        if not current or current.review_malformed or not current.review then
            return nil, transaction.failure("INVALID", "persisted review is missing or malformed")
        end
        if review_digest_of(current.review) ~= exp.review_digest then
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
    local ts, ttl = now_ms(cfg.now_ms), lease_ttl(cfg.ttl_ms)
    local val, err = in_write_tx(cfg.resource, slot.name, function(tx: sql.Transaction): transaction.Result
        local rows, qerr = tx:query(
            "SELECT fence, holder, operation, expires_at, effect_active FROM gov_slot_lock WHERE workspace = ? AND slot = ?",
            {slot.workspace, slot.name})
        if qerr then return transaction.sql_failure(qerr, "read slot lock") end
        local next_fence, recovered = 1, false
        local holder: string
        if rows and #rows > 0 then
            local r = rows[1]
            local cur_fence = math.floor(tonumber(r.fence) or 0)
            local cur_holder = nonempty_str(r.holder)
            local cur_op = nonempty_str(r.operation) or "mutation"
            local cur_exp = math.floor(tonumber(r.expires_at) or 0)
            local cur_active = tonumber(r.effect_active) == 1
            if cur_holder and (cur_active or cur_exp > ts) then
                return transaction.failure("BUSY", cur_active
                    and ("slot external effect is active (" .. cur_op .. ")")
                    or ("slot mutation is already running (" .. cur_op .. ")"))
            end
            next_fence, recovered = cur_fence + 1, cur_holder ~= nil and cur_exp <= ts
            holder = operation .. ":" .. tostring(next_fence) .. ":" .. tostring(ts)
            local ures, uerr = tx:execute(
                "UPDATE gov_slot_lock SET fence = ?, holder = ?, operation = ?, expires_at = ?, effect_active = 0, updated_at = ? WHERE workspace = ? AND slot = ? AND fence = ?",
                {next_fence, holder, operation, ts + ttl, ts, slot.workspace, slot.name, cur_fence})
            if uerr then return transaction.sql_failure(uerr, "acquire slot lock") end
            if not ures or ures.rows_affected ~= 1 then return transaction.failure("BUSY", "concurrent slot lock acquisition") end
        else
            holder = operation .. ":1:" .. tostring(ts)
            local _, ierr = tx:execute(
                "INSERT INTO gov_slot_lock(workspace, slot, fence, holder, operation, expires_at, effect_active, updated_at) VALUES (?, ?, ?, ?, ?, ?, 0, ?)",
                {slot.workspace, slot.name, next_fence, holder, operation, ts + ttl, ts})
            if ierr then return transaction.sql_failure(ierr, "insert slot lock") end
        end
        local lease: SlotLease = {
            slot = slot, fence = next_fence, holder = holder,
            operation = operation, expires_at = ts + ttl, effect_active = false, recovered = recovered,
        }
        return transaction.success(lease, false)
    end)
    if err then return nil, err end
    return val :: SlotLease, nil
end

function M.release_slot(lease: SlotLease, opts: SlotOptions?): (boolean, Refusal?)
    local cfg = opts or {}
    local ts = now_ms(cfg.now_ms)
    local _, err = in_write_tx(cfg.resource, lease.slot.name, function(tx: sql.Transaction): transaction.Result
        local _, uerr = tx:execute(
            "UPDATE gov_slot_lock SET holder = NULL, operation = NULL, expires_at = 0, effect_active = 0, updated_at = ? WHERE workspace = ? AND slot = ? AND fence = ? AND holder = ?",
            {ts, lease.slot.workspace, lease.slot.name, lease.fence, lease.holder})
        if uerr then return transaction.sql_failure(uerr, "release slot lock") end
        return transaction.success(true, false)
    end)
    return err == nil, err
end

-- Verify live lease ownership, renew TTL, and prove exact generation/digest/review before external effects.
function M.prove_slot_fence(lease: SlotLease, expected: FenceExpectation?, opts: SlotOptions?): (boolean, Refusal?)
    local cfg = opts or {}
    local ts, ttl = now_ms(cfg.now_ms), lease_ttl(cfg.ttl_ms)
    local _, err = in_write_tx(cfg.resource, lease.slot.name, function(tx: sql.Transaction): transaction.Result
        local lerr = verify_and_renew_lease_tx(tx, lease, ts, ttl, cfg.effect_active)
        if lerr then return lerr end
        if expected then
            local _, eerr = check_expectation_tx(tx, lease.slot, expected)
            if eerr then return eerr end
        end
        return transaction.success(true, false)
    end)
    return err == nil, err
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
    local ts = now_ms(cfg.now_ms)
    local val, err = in_write_tx(cfg.resource, nil, function(tx: sql.Transaction): transaction.Result
        local ures, uerr = tx:execute(
            "UPDATE gov_slot_lock SET fence = fence + 1, holder = NULL, operation = NULL, expires_at = 0, effect_active = 0, updated_at = ? WHERE holder IS NOT NULL",
            {ts})
        if uerr then return transaction.sql_failure(uerr, "clear stale slot leases") end
        return transaction.success(ures and ures.rows_affected or 0, false)
    end)
    if err then return nil, err end
    return math.floor(tonumber(val) or 0), nil
end

function M.with_slot_lock(slot_raw: Slot, operation: string, opts: SlotOptions?, fn: (SlotLease) -> (any, Refusal?)): (any, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return nil, refuse("INVALID", "slot identifier is required") end
    local cfg = opts or {}
    if cfg.lease then
        local existing = cfg.lease
        if existing.slot.workspace ~= slot.workspace or existing.slot.name ~= slot.name then
            return nil, refuse("INVALID", "slot lease does not match target slot", slot.name)
        end
        return fn(existing)
    end
    local lease, aerr = M.acquire_slot(slot, operation, cfg)
    if not lease then return nil, aerr end
    local ok_run, out, ref_err = pcall(fn, lease)
    M.release_slot(lease, cfg)
    if not ok_run then return nil, refuse("INTERNAL", tostring(out), slot.name) end
    return out, ref_err
end

-- Immutable artifacts.
function M.save_artifact(art: ArtifactRow, resource: string?): (string?, Refusal?)
    local ts = now_ms(nil)
    local _, err = in_write_tx(resource, art.digest, function(tx: sql.Transaction): transaction.Result
        local existing, qerr = tx:query("SELECT bytes FROM gov_artifact WHERE digest = ?", {art.digest})
        if qerr then return transaction.sql_failure(qerr, "read artifact") end
        if existing and #existing > 0 then
            if existing[1].bytes ~= art.bytes then return transaction.failure("CONFLICT", "stored artifact bytes differ for digest " .. art.digest) end
            return transaction.success(art.digest, true)
        end
        local _, ierr = tx:execute("INSERT INTO gov_artifact(digest, bytes, title, origin, created_at) VALUES (?, ?, ?, ?, ?)",
            {art.digest, art.bytes, art.title, assert(json.encode(art.origin)), ts})
        if ierr then return transaction.sql_failure(ierr, "insert artifact") end
        return transaction.success(art.digest, false)
    end)
    if err then return nil, err end
    return art.digest, nil
end

function M.get_artifact(digest: string, resource: string?): (ArtifactRow?, Refusal?)
    local rows, err = query_rows(resource, "SELECT digest, bytes, title, origin FROM gov_artifact WHERE digest = ?", {digest})
    if not rows then return nil, err end
    if #rows == 0 then return nil, refuse("NOT_FOUND", "artifact not found", digest) end
    local r = rows[1]
    local origin, bad = decode_json(r.origin)
    if bad or not origin then return nil, refuse("INVALID", "stored artifact origin is malformed", digest) end
    return {digest = tostring(r.digest), bytes = tostring(r.bytes), title = tostring(r.title), origin = origin :: Origin}, nil
end

local function list_install_rows(resource: string?, query: string, params: {unknown}?): ({InstallRow}?, Refusal?)
    local rows, err = query_rows(resource, query, params)
    if not rows then return nil, err end
    local out: {InstallRow} = {}
    for _, r in ipairs(rows) do out[#out + 1] = row_to_install(r) end
    return out, nil
end

local function one_install_row(resource: string?, query: string, params: {unknown}): (InstallRow?, Refusal?)
    local rows, err = list_install_rows(resource, query, params)
    if not rows then return nil, err end
    return rows[1], nil
end

function M.get_install(slot_raw: Slot, resource: string?): (InstallRow?, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return nil, refuse("INVALID", "slot identifier is invalid") end
    return one_install_row(resource, "SELECT " .. INSTALL_COLS .. " FROM gov_install WHERE workspace = ? AND slot = ?", {slot.workspace, slot.name})
end

function M.list_installs(workspace: string, resource: string?): ({InstallRow}?, Refusal?)
    return list_install_rows(resource, "SELECT " .. INSTALL_COLS .. " FROM gov_install WHERE workspace = ? ORDER BY slot ASC", {workspace})
end

function M.list_all_installs(resource: string?): ({InstallRow}?, Refusal?)
    return list_install_rows(resource, "SELECT " .. INSTALL_COLS .. " FROM gov_install ORDER BY workspace ASC, slot ASC")
end

-- The install rows one approval decides, inside the transaction deciding it.
-- approve authorizes the exact generation and review the person read; close
-- returns the slot to what is installed and says why.
type ApprovalRows = {
    approve: (approval_id: string, slot: Slot, generation: integer, review_digest: string) -> string?,
    close: (approval_id: string, problem: Refusal) -> string?,
}
function M.approval_rows(tx: sql.Transaction): ApprovalRows
    return {
        approve = function(approval_id: string, slot: Slot, generation: integer, review_digest: string): string?
            local row, err = read_install_tx(tx, slot)
            if err then return "STORAGE: " .. tostring(err.message) end
            if not row or row.approval_id ~= approval_id or row.generation ~= generation or not row.review
                or review_digest_of(row.review) ~= review_digest then
                return "CONFLICT: a newer choice for " .. slot.name .. " replaced this request"
            end
            local _, update_error = tx:execute("UPDATE gov_install SET approved = 1 WHERE workspace = ? AND slot = ? AND generation = ?",
                {slot.workspace, slot.name, generation})
            return update_error and "STORAGE: " .. tostring(update_error) or nil
        end,
        close = function(approval_id: string, problem: Refusal): string?
            local _, update_error = tx:execute([[UPDATE gov_install SET generation = generation + 1, wanted_digest = applied_digest,
                review = applied_review, approval_id = NULL, approved = 0, problem = ? WHERE approval_id = ?]], {encode_opt(problem), approval_id})
            return update_error and "STORAGE: " .. tostring(update_error) or nil
        end,
    }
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
    local ts, ttl = now_ms(cfg.now_ms), lease_ttl(cfg.ttl_ms)
    local val, err = in_write_tx(cfg.resource, slot.name, function(tx: sql.Transaction): transaction.Result
        if cfg.lease then
            if cfg.lease.slot.workspace ~= slot.workspace or cfg.lease.slot.name ~= slot.name then
                return transaction.failure("INVALID", "slot lease does not match target slot")
            end
            local lerr = verify_and_renew_lease_tx(tx, cfg.lease, ts, ttl)
            if lerr then return lerr end
        end
        local current, cerr = check_expectation_tx(tx, slot, {
            generation = exp_gen, check_wanted = cfg.check_wanted, wanted_digest = cfg.expected_wanted,
            check_approval = cfg.check_approval, approval_id = cfg.expected_approval, review_digest = cfg.expected_review_digest,
        })
        if cerr then return cerr end
        local next_gen = patch.bump_generation == false and (current and current.generation or 0) or ((current and current.generation or 0) + 1)
        local wanted = pick_opt(patch.set_wanted, patch.wanted_digest, current and current.wanted_digest or nil)
        local appr = pick_opt(patch.set_approval, patch.approval_id, current and current.approval_id or nil)
        local approved = appr ~= nil and current ~= nil and current.approval_id == appr and current.approved == true
        if current and current.approval_id and current.approved and appr ~= current.approval_id then
            local superseded: ApprovalOutcome = {state = "canceled", result = {ok = false, applied = false, reason = "superseded"}}
            local ending = patch.outcome or superseded
            local report_error = outcome.report(tx, current.approval_id, ending.state, ending.result, clock.stamp(ts))
            if report_error then return transaction.failure("INTERNAL", report_error) end
        end
        local rev = pick_opt(patch.set_review, patch.review, current and current.review or nil)
        local app_dig = pick_opt(patch.set_applied, patch.applied_digest, current and current.applied_digest or nil)
        local app_rev = pick_opt(patch.set_applied_review, patch.applied_review, current and current.applied_review or nil)
        local prev_dig = pick_opt(patch.set_previous, patch.previous_digest, current and current.previous_digest or nil)
        local prev_rev = pick_opt(patch.set_previous_review, patch.previous_review, current and current.previous_review or nil)
        local prob = pick_opt(patch.set_problem, patch.problem, current and current.problem or nil)
        local follow_val = patch.set_follow and (patch.follow == true) or (not patch.set_follow and current ~= nil and current.follow == true)
        local values: {unknown} = {next_gen, wanted, appr, approved and 1 or 0, encode_opt(rev), app_dig, encode_opt(app_rev),
            prev_dig, encode_opt(prev_rev), encode_opt(prob), follow_val and 1 or 0, ts}
        if not current then
            local _, ierr = tx:execute(
                "INSERT INTO gov_install(" .. INSTALL_COLS .. ", updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                {slot.workspace, slot.name, table.unpack(values)})
            if ierr then return transaction.sql_failure(ierr, "insert install row") end
        else
            values[#values + 1], values[#values + 2], values[#values + 3] = slot.workspace, slot.name, exp_gen
            local ures, uerr = tx:execute(
                "UPDATE gov_install SET generation = ?, wanted_digest = ?, approval_id = ?, approved = ?, review = ?, applied_digest = ?, applied_review = ?, previous_digest = ?, previous_review = ?, problem = ?, follow = ?, updated_at = ? WHERE workspace = ? AND slot = ? AND generation = ?",
                values)
            if uerr then return transaction.sql_failure(uerr, "update install row") end
            if not ures or ures.rows_affected == 0 then return transaction.failure("CONFLICT", "concurrent install modification detected") end
        end
        return transaction.success({
            slot = {workspace = slot.workspace, name = slot.name}, generation = next_gen,
            wanted_digest = wanted, approval_id = appr, approved = approved or nil, review = rev, applied_digest = app_dig, applied_review = app_rev,
            previous_digest = prev_dig, previous_review = prev_rev, problem = prob, follow = follow_val,
        }, false)
    end)
    if err then return nil, err end
    return val :: InstallRow, nil
end

-- Durable dedicated SQLite database identities (outlive app removal).
function M.save_databases(slot_raw: Slot, databases: {DatabaseRow}, resource: string?): (boolean, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return false, refuse("INVALID", "slot identifier is invalid") end
    if #databases == 0 then return true, nil end
    local _, err = in_write_tx(resource, slot.name, function(tx: sql.Transaction): transaction.Result
        for _, item in ipairs(databases) do
            local _, ierr = tx:execute(
                "INSERT OR IGNORE INTO gov_database(workspace, slot, name, id, path) VALUES (?, ?, ?, ?, ?)",
                {slot.workspace, slot.name, item.name, item.id, item.path})
            if ierr then return transaction.sql_failure(ierr, "save database identity") end
        end
        return transaction.success(true, false)
    end)
    return err == nil, err
end

-- record_migrations replaces the slot's records of the bodies its migrations run with.
function M.record_migrations(slot_raw: Slot, bodies: {[string]: string}, resource: string?): (boolean, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return false, refuse("INVALID", "slot identifier is invalid") end
    local _, err = in_write_tx(resource, slot.name, function(tx: sql.Transaction): transaction.Result
        local _, ierr = tx:execute("DELETE FROM gov_applied_migration WHERE workspace = ? AND slot = ?", {slot.workspace, slot.name})
        for id, checksum in pairs(bodies) do
            if not ierr then
                _, ierr = tx:execute("INSERT INTO gov_applied_migration(workspace, slot, id, checksum) VALUES (?, ?, ?, ?)", {slot.workspace, slot.name, id, checksum})
            end
        end
        if ierr then return transaction.sql_failure(ierr, "record migrations") end
        return transaction.success(true, false)
    end)
    return err == nil, err
end

-- applied_ids lists what the ledger of an application's own database names.
function M.applied_ids(database_id: string): ({string}?, Refusal?)
    local db, open_err = sql.get(database_id)
    if not db then return nil, refuse("UNAVAILABLE", "cannot open app database: " .. tostring(open_err), database_id) end
    local tables, terr = db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = '_migrations'")
    local rows, qerr = {}, terr
    if tables and #tables > 0 then rows, qerr = db:query("SELECT id FROM _migrations WHERE id != 'bee.persist:state_writer' ORDER BY id ASC") end
    db:release()
    if qerr or not rows then return nil, refuse("UNAVAILABLE", tostring(qerr), database_id) end
    local out: {string} = {}
    for _, r in ipairs(rows) do
        if type(r.id) == "string" then out[#out + 1] = r.id :: string end
    end
    return out, nil
end

-- applied_migrations returns the body each migration of the slot ran with. The
-- ledger in the application's database decides what ran and the record holds
-- its body, so a record the ledger does not name counts for nothing; `stale`
-- reports one. While a database is not provided its ledger cannot be read and
-- the records stand.
function M.applied_migrations(slot_raw: Slot, resource: string?): ({[string]: string}?, Refusal?, boolean?)
    local slot = valid_slot(slot_raw)
    if not slot then return nil, refuse("INVALID", "slot identifier is invalid") end
    local rows, err = query_rows(resource, "SELECT id, checksum FROM gov_applied_migration WHERE workspace = ? AND slot = ?", {slot.workspace, slot.name}, slot.name)
    if not rows then return nil, err end
    if #rows == 0 then return {}, nil, false end
    local databases, db_err = M.get_databases(slot, resource)
    if db_err then return nil, db_err end
    local ran: {[string]: boolean}, readable = {}, true
    for _, item in ipairs(databases) do
        local ids = M.applied_ids(item.id)
        readable = readable and ids ~= nil
        for _, id in ipairs(ids or {}) do ran[id] = true end
    end
    local out: {[string]: string}, stale = {}, false
    for _, r in ipairs(rows) do
        local id = tostring(r.id)
        if ran[id] or not readable then out[id] = tostring(r.checksum) else stale = true end
    end
    return out, nil, stale
end

-- settle_migrations drops the records of migrations that did not run, before
-- the application's database stops being provided.
function M.settle_migrations(slot: Slot, resource: string?): (boolean, Refusal?)
    local ran, err, stale = M.applied_migrations(slot, resource)
    if not ran then return false, err end
    if not stale then return true, nil end
    return M.record_migrations(slot, ran, resource)
end

function M.get_databases(slot_raw: Slot, resource: string?): ({DatabaseRow}, Refusal?)
    local slot = valid_slot(slot_raw)
    if not slot then return {}, refuse("INVALID", "slot identifier is invalid") end
    local rows, err = query_rows(resource, "SELECT name, id, path FROM gov_database WHERE workspace = ? AND slot = ? ORDER BY name ASC", {slot.workspace, slot.name}, slot.name)
    if not rows then return {}, err end
    local out: {DatabaseRow} = {}
    for _, r in ipairs(rows) do
        out[#out + 1] = {name = tostring(r.name), id = tostring(r.id), path = tostring(r.path)}
    end
    return out, nil
end

function M.all_databases(resource: string?): ({AllDatabaseRow}, Refusal?)
    local check, cerr = query_rows(resource, "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'gov_database'")
    if not check then return {}, cerr end
    if #check == 0 then return {}, nil end
    local rows, err = query_rows(resource, "SELECT workspace, slot, name, id, path FROM gov_database ORDER BY workspace ASC, slot ASC, name ASC")
    if not rows then return {}, err end
    local out: {AllDatabaseRow} = {}
    for _, r in ipairs(rows) do
        out[#out + 1] = {workspace = tostring(r.workspace), slot = tostring(r.slot), name = tostring(r.name), id = tostring(r.id), path = tostring(r.path)}
    end
    return out, nil
end

return M

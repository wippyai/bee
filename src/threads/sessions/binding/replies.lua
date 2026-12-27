-- MIT. The entry of every session operation: the caller verified once, its
-- one transaction, the reply it answers and the session as callers see it.
local sql = require("sql")
local hash = require("hash")
local bounds = require("bounds")
local access = require("access")
local database = require("database")
local transaction = require("transaction")
local session_store = require("session_store")
local protocol = require("protocol")
local profile_values = require("profile_values")

local M = {}
type Object = {[string]: unknown}
type Reply = {ok: boolean, value?: unknown, error?: Object}
type Result = transaction.Result
type Principal = access.Principal
type Description = session_store.Description

function M.fail(code: string, message: string, operation_key: string?): Reply
    return {ok = false, error = {code = code, message = message, retry = "never", operation_key = operation_key}}
end

-- unavailable refuses what may succeed later: a keyed operation repeats under
-- its key, which takes effect once, and a read asks again.
function M.unavailable(message: string, operation_key: string?): Reply
    return {ok = false, error = {code = "UNAVAILABLE", message = message, retry = operation_key and "same_key" or "refresh", operation_key = operation_key}}
end

-- relay answers the refusal another owner gave. One that names no reason, or
-- says that owner is busy, may succeed later.
function M.relay(code: string?, message: string, operation_key: string?): Reply
    if not code or code == "UNAVAILABLE" or code == "BUSY" then return M.unavailable(message, operation_key) end
    return M.fail(code, message, operation_key)
end

function M.succeed(value: unknown): Reply
    return {ok = true, value = value}
end

function M.request_input(request: unknown): (Object?, Reply?)
    local input = bounds.object(request)
    if not input then return nil, M.fail("INVALID", "request must be an object", nil) end
    return input, nil
end

-- principal is the verified caller, or the refusal of one that has no
-- workspace to act from.
function M.principal(operation_key: string?): (Principal?, Reply?)
    local who, unknown_caller = access.sessions_principal()
    if not who then return nil, M.fail("DENIED", tostring(unknown_caller), operation_key) end
    return who, nil
end

function M.key(value: unknown): string?
    if type(value) ~= "string" or #value < 1 or #value > 128 or value:find("%c") then return nil end
    return value
end

function M.ref(value: unknown): string?
    if type(value) ~= "string" or #value < 1 or #value > 256 or value:find("%c") then return nil end
    return value
end

-- derived is the key of a step an operation takes under its own key.
function M.derived(prefix: string, seed: string): string
    return prefix .. ":" .. assert(hash.sha256("bee.sessions." .. prefix .. "\n" .. seed))
end

local CODES: {[string]: string} = {NOT_FOUND = "NOT_FOUND", DENIED = "DENIED", CONFLICT = "CONFLICT", STALE = "STALE",
    BUDGET_EXCEEDED = "BUDGET_EXCEEDED", INVALID_ARGUMENT = "INVALID", INTERNAL = "INTERNAL"}
-- answer is the reply of a stored result. A refusal of the store and stored
-- data it cannot read keep their meaning; anything else may succeed later.
function M.answer(result: Result, operation_key: string?): Reply
    if result.ok then return M.succeed(result.value) end
    local code, message = CODES[result.code or ""], result.message or "session store unavailable"
    return code and M.fail(code, message, operation_key) or M.unavailable(message, operation_key)
end

local function run(open: (sql.DB, (sql.Transaction) -> Result) -> Result, body: (sql.Transaction, Principal) -> Result): Result
    local who, unknown_caller = access.sessions_principal()
    if not who then return transaction.failure("DENIED", tostring(unknown_caller)) end
    local db, open_error = database.open()
    if not db then return transaction.failure("UNAVAILABLE", open_error or "thread database unavailable") end
    local result = open(db, function(tx: sql.Transaction): Result return body(tx, who) end)
    db:release()
    return result
end

-- write and read run body in one transaction for the verified caller. No
-- terminal, placement or registry work belongs inside it.
function M.write(body: (sql.Transaction, Principal) -> Result): Result return run(transaction.write, body) end
function M.read(body: (sql.Transaction, Principal) -> Result): Result return run(transaction.read, body) end

function M.describe(session: string): (Description?, Result)
    local described: Description? = nil
    local result = M.read(function(tx: sql.Transaction, who: Principal): Result
        local refused: Result? = nil
        described, refused = session_store.describe(tx, access.visible(who, session), session)
        return refused or transaction.success(nil, false)
    end)
    return result.ok and described or nil, result
end

-- snapshot is a session as every caller sees it.
function M.snapshot(session: Description): protocol.SessionSnapshot
    local route = session.route
    local limits: Object = table.create(0, 1)
    for name, limit in pairs(route.budgets or {}) do limits[name] = limit end
    local saved: protocol.ProfileRef? = nil
    if route.saved_profile_id and route.saved_profile_revision then saved = {id = route.saved_profile_id, revision = route.saved_profile_revision} end
    local actions: {protocol.Action} = {}
    -- A recorded profile the current schema does not read is not shown; the
    -- snapshot carries why.
    local effective: protocol.EffectiveProfile? = nil
    local refusal: string? = nil
    if route.effective_profile ~= nil then
        local _, unread = profile_values.profile(route.effective_profile)
        if unread then refusal = "This session's " .. unread .. ". Start a new session."
        else effective = route.effective_profile :: protocol.EffectiveProfile end
    end
    return {terminal = route.delivery == "hook", session = session.session, thread_ref = session.thread_ref, thread_shared = session.thread_shared,
        name = session.name, workspace = session.workspace, driver = route.driver_binding_ref, provider = route.provider, definition = route.definition,
        last_result = session.last_result :: protocol.LastResult?, revision = session.revision, incarnation = 1, title = session.title,
        lifecycle = session.state :: protocol.Lifecycle, activity = session.activity, activity_evidence = session.activity_evidence,
        execution = {state = session.execution_running and "running" or "quiescent", evidence_at = session.updated_at, stale = false},
        queue_count = session.queued, effective_limits = limits :: protocol.Limits,
        saved_profile = saved, actions = actions,
        effective_profile = effective, admission_refusal = refusal, profile_digest = route.profile_digest,
        budget_consumption = session.budget_consumption, continuity = {mode = "provider_resume"}}
end

return M

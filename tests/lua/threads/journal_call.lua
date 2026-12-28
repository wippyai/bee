-- MIT. Runs one operation of the Sessions store as the calling principal, so
-- a suite holds each step of the owner to its rule on its own.
local sql = require("sql")
local access = require("access")
local boundary = require("boundary")
local bounds = require("bounds")
local journal = require("journal")
local observation = require("observation")
local records = require("records")
local service_types = require("service_types")
local session_store = require("session_store")
local transaction = require("transaction")
local work_queries = require("work_queries")
local work_store = require("work_store")
type Result = transaction.Result
type Principal = access.Principal
type Object = {[string]: unknown}
type Operation = (sql.Transaction, Principal, Object) -> Result

local function answer(value: unknown, refused: Result?): Result
    return refused or transaction.success(value, false)
end
local function claimed(tx: sql.Transaction, who: Principal, request: Object, step: (work_store.Active) -> Result): Result
    local active, refused = work_store.claimed(tx, who, tostring(request.turn), tostring(request.claim))
    if not active then return assert(refused) end
    return step(active)
end
-- own_thread is the thread a session gets when its test names none.
local function own_thread(tx: sql.Transaction, who: Principal, key: string): string
    local thread = "session-thread-" .. key
    local rows = assert(tx:query("SELECT thread_id FROM bee_thread_heads WHERE thread_id = ?", {thread}))
    if #rows == 0 then
        assert(not transaction.insert_head(tx, {thread_id = thread, owner_actor = who.id, title = "Session", created_at = transaction.now(), workspace_id = who.workspace}))
        assert(not transaction.insert_member(tx, thread, who.id, "owner", 1))
    end
    return thread
end

local OPERATIONS: {[string]: Operation} = {
    session_create = function(tx, who, request)
        local key = tostring(request.operation_key)
        return session_store.create(tx, who, {thread_id = bounds.id(request.thread_id) or own_thread(tx, who, key), title = bounds.text(request.title) or "Session",
            route = bounds.object(request.route) or {}, operation_key = key})
    end,
    session_attach = function(tx, who, request)
        return session_store.attach(tx, who, tostring(request.session), tostring(request.attempt_id), bounds.object(request.admission) or {}, tostring(request.operation_key))
    end,
    session_describe = function(tx, who, request)
        return answer(session_store.describe(tx, access.visible(who, tostring(request.session)), tostring(request.session), true))
    end,
    session_scan = function(tx, who, request)
        return answer(session_store.scan(tx, who, bounds.id(request.workspace), bounds.text(request.cursor), bounds.integer(request.limit) or session_store.MAX_SCAN))
    end,
    session_transition = function(tx, who, request)
        return session_store.transition(tx, who, tostring(request.session), tostring(request.state), tostring(request.operation_key),
            {expected_revision = bounds.integer(request.expected_revision), exited_attempt = bounds.id(request.exited_attempt)})
    end,
    work_send = function(tx, who, request)
        local queued, refused = work_store.queue(tx, who, tostring(request.session), request.input, tostring(request.operation_key), nil, nil)
        if not queued then return assert(refused) end
        return transaction.success(queued.receipt, queued.session == nil)
    end,
    work_describe = function(tx, who, request) return answer(work_queries.describe(tx, who, tostring(request.work))) end,
    work_history = function(tx, who, request)
        return answer(work_queries.history(tx, who, tostring(request.session), bounds.count(request.cursor) or 0, bounds.count(request.limit) or work_queries.MAX_HISTORY))
    end,
    work_cancel = function(tx, who, request) return work_store.cancel(tx, who, tostring(request.work), bounds.text(request.reason), tostring(request.operation_key)) end,
    turn_reserve = function(tx, who, request)
        local session, missing = session_store.describe(tx, access.visible(who, tostring(request.session)), tostring(request.session))
        if not session then return assert(missing) end
        if session.active_turn then return transaction.success({state = "busy"}, false) end
        if session.state ~= "active" then return transaction.success({state = session.state}, false) end
        local row = assert(journal.session(tx, session.session, nil))
        local active, refused = work_store.reserve(tx, who, row, nil)
        return answer(active and {turn = active.turn.turn_ref, claim = active.turn.claim_token, work = active.work.work_ref, state = "reserved",
            input_digest = active.turn.input_digest} or {state = "idle"}, refused)
    end,
    turn_pull = function(tx, who, request)
        return claimed(tx, who, request, function(active: work_store.Active): Result
            local used, refused = session_store.consumption(tx, active.session.session_ref)
            return answer({work = active.work.work_ref, session = active.session.session_ref, phase = active.turn.phase, input = records.decode_json(active.work.input_json),
                input_digest = active.turn.input_digest, sender = {kind = active.work.sender_kind, id = active.work.sender_id}, session_consumption = used,
                checkpoint = active.turn.checkpoint_json and records.decode_json(active.turn.checkpoint_json) or nil}, refused)
        end)
    end,
    turn_accept = function(tx, who, request)
        return claimed(tx, who, request, function(active: work_store.Active): Result
            return work_store.accept(tx, who, active, bounds.object(request.checkpoint) or {}, tostring(request.operation_key))
        end)
    end,
    turn_observation = function(tx, who, request)
        return claimed(tx, who, request, function(active: work_store.Active): Result
            return work_store.observe(tx, who, active, assert(observation.decode(request.observation)), bounds.object(request.checkpoint), tostring(request.operation_key))
        end)
    end,
    work_settle = function(tx, who, request)
        return claimed(tx, who, request, function(active: work_store.Active): Result
            return work_store.settle(tx, who, active, request.result :: work_store.Settled, tostring(request.operation_key))
        end)
    end,
    work_uncertain = function(tx, who, request)
        return claimed(tx, who, request, function(active: work_store.Active): Result
            return work_store.doubt(tx, who, active, request.evidence :: work_store.Evidence, tostring(request.operation_key))
        end)
    end,
    operation_lookup = function(tx, who, request) return answer(work_queries.operation(tx, who, "operation_key", tostring(request.operation_key))) end,
    operation_describe = function(tx, who, request) return answer(work_queries.operation(tx, who, "operation_ref", tostring(request.operation))) end,
}

local function handle(raw: unknown): service_types.Reply
    local call = assert(bounds.object(raw))
    local name, request = tostring(call.operation), assert(bounds.object(call.request))
    return boundary.run(function(db: sql.DB): Result
        local who = access.sessions_principal()
        if not who then return transaction.failure("DENIED", "only the Sessions owner may use the session store") end
        if name == "work_await" then
            return work_queries.await(db, who, assert(bounds.array(request.works, 64)) :: {string}, bounds.integer(request.wait_ms) or 0)
        end
        local operation = assert(OPERATIONS[name], "no session operation " .. name)
        return transaction.write(db, function(tx: sql.Transaction): Result return operation(tx, who, request) end)
    end, request)
end
return {handle = handle}

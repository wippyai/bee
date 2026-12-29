-- MIT. Types queued messages into an agent's terminal after it ends a turn, or
-- as its window's launch prompt. Terminal and registry work runs after commit.
local sql = require("sql")
local bounds = require("bounds")
local hash = require("hash")
local canonical = require("canonical")
local security = require("security")
local funcs = require("funcs")
local access = require("access")
local database = require("database")
local transaction = require("transaction")
local journal = require("journal")
local records = require("records")
local session_store = require("session_store")
local work_store = require("work_store")
local cancellation = require("cancellation")
local replies = require("replies")
local M = {}
type Object = replies.Object
type Reply = replies.Reply
type Result = replies.Result
type Principal = replies.Principal
type Plan = work_store.Plan
local fail, unavailable, succeed = replies.fail, replies.unavailable, replies.succeed
local request_input, key, ref = replies.request_input, replies.key, replies.ref
local object = bounds.object
local TYPE = "bee.harness.binding:present_type"
local RESUME = "bee.harness.binding:present_restore"
local ACTIVITY = "bee.harness.binding:present_activity"
local DELIVER = "bee.threads.sessions.binding:deliver"

-- The sender line above a turn's message, naming the turn by a digest of its ref
-- that survives how a terminal renders pasted text.
local function marker(turn: string): string
    return "[Bee message #" .. assert(hash.sha256(turn)):sub(1, 12)
end

-- A turn's message as typed: sender line, then the message.
local function message_text(turn: string, input: unknown, sender: string?): string?
    local prompt = type(input) == "string" and input or (canonical.encode(input, 16384, 16))
    if not prompt then return nil end
    if not sender then return marker(turn) .. "]\n" .. prompt end
    if #sender > 60 then sender = sender:sub(1, 57) .. "..." end
    return marker(turn) .. " from " .. sender .. "]\n" .. prompt
end

-- Whether the submitted prompt carries the turn's sender line.
function M.typed_for(submitted: string, turn: string): boolean
    local start = marker(turn)
    local at = submitted:find(start, 1, true)
    local after = at and submitted:sub(at + #start, at + #start)
    return after == "]" or after == " "
end

-- What a harness call answered, or why it did not.
function M.outcome(target: string, request: Object): (Object?, string?)
    local raw, call_error = funcs.call(target, request)
    local reply = object(raw)
    if not call_error and reply and reply.ok == true then return object(reply.value) or {}, nil end
    local fault = reply and object(reply.error)
    return nil, tostring(call_error or (fault and (fault.message or fault.code)) or "no reply")
end

-- A message the terminal refuses settles its turn as undelivered.
local function type_message(session: string, message: work_store.Typed): string?
    local text = message_text(message.turn, message.input, message.sender)
    if not text then return "the queued message is unreadable" end
    local typed, refused = M.outcome(TYPE, {session = session, text = text})
    if typed then return nil end
    local settled = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local active, stopped = work_store.claimed(tx, who, message.turn, message.claim)
        if not active then return assert(stopped) end
        local accepted = work_store.accept(tx, who, active, {attempt_id = message.attempt_id}, replies.derived("deliver-accept", message.turn))
        if not accepted.ok then return accepted end
        return work_store.settle(tx, who, active, {state = "failed", error = {code = "UNDELIVERED",
            message = ("The session's terminal could not take the message: " .. tostring(refused)):sub(1, 4096)}}, replies.derived("deliver-failed", message.turn))
    end)
    return not settled.ok and (settled.message or "could not settle the undelivered turn") or nil
end

function M.session_row(tx: sql.Transaction, who: Principal, session: string): (journal.Session?, journal.Route?, Result?)
    local row, row_error = journal.session(tx, session, access.visible(who, session))
    if not row then return nil, nil, records.missing(row_error, "session") end
    local route, route_error = journal.route(row)
    if not route then return nil, nil, transaction.failure("INTERNAL", route_error or "session route is corrupt") end
    return row, route, nil
end

-- Settles the messages waiting for an agent that did not start; waits answer with
-- the reason.
function M.start_failed(session: string, attempt: string, reason: string): Reply
    local settled = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = M.session_row(tx, who, session)
        if not row then return assert(missing) end
        local refused = work_store.refuse(tx, who, row, attempt, reason, replies.derived)
        return refused or transaction.success(nil, false)
    end)
    return settled.ok and succeed({session = session, attempt_id = attempt}) or replies.answer(settled)
end

-- Runs what a committed plan asks of the terminal.
function M.execute(session: string, plan: Plan): string?
    if plan.kind == "type" then return type_message(session, plan) end
    if plan.kind == "warn" then return plan.message end
    if plan.kind == "idle" then
        local _, err = funcs.call(ACTIVITY, {session = session, state = "idle"})
        return err and tostring(err) or nil
    end
    if plan.kind == "none" then return nil end
    local resumed, refused = M.outcome(RESUME, {session = session})
    if resumed and resumed.started == false and plan.await_turn then
        return "the session's terminal is already running with no completed turn; the message waits for its first turn to end or a restart"
    end
    return refused
end

type Attempt = {plan: Plan, undecided: string?}
-- Queues a message and, for a ready terminal, reserves its turn in the same
-- transaction. refusals maps a decided definition to why it takes no work, or "";
-- an undecided definition queues nothing.
local function queue_and_plan(session: string, operation_key: string, input: unknown, origin: work_store.Origin?, refusals: {[string]: string}): (Result, Attempt)
    local attempt: Attempt = {plan = {kind = "none"}}
    local sent = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local route: journal.Route? = nil
        local queued, refused = work_store.queue(tx, who, session, input, operation_key, origin, function(_: journal.Session, stored: journal.Route): Result?
            route = stored
            if stored.delivery ~= "hook" then return transaction.failure("CONFLICT", "this session predates terminal sessions and cannot run; close it and open a new one") end
            local definition = stored.definition
            if not definition then return nil end
            local refusal = refusals[definition]
            if not refusal then
                attempt.undecided = definition
                return transaction.failure("UNAVAILABLE", "the session's launch definition is not decided")
            end
            return refusal ~= "" and transaction.failure("CONFLICT", refusal) or nil
        end)
        if not queued then return assert(refused) end
        if queued.session and route then
            local planned, stopped = work_store.plan(tx, who, queued.session, route)
            if not planned then return assert(stopped) end
            attempt.plan = planned
        end
        return transaction.success(queued.receipt, false)
    end)
    return sent, attempt
end

-- Bound on reattachment under another definition while one is decided.
local SEND_ATTEMPTS = 3

-- Queues a message under a definition that takes work. refusal reads the registry
-- and store, so it runs between transactions. The second result is why delivery
-- waits.
function M.send(session: string, operation_key: string, input: unknown, origin: work_store.Origin?, refusal: (string) -> string?): (Reply, string?)
    local refusals: {[string]: string} = {}
    for _ = 1, SEND_ATTEMPTS do
        local sent, attempt = queue_and_plan(session, operation_key, input, origin, refusals)
        local undecided = attempt.undecided
        if not undecided then
            if not sent.ok then return replies.answer(sent, operation_key), nil end
            return succeed(sent.value), M.execute(session, attempt.plan)
        end
        refusals[undecided] = refusal(undecided) or ""
    end
    return unavailable("the session's launch definition keeps changing; retry with the same operation key", operation_key), nil
end

function M.deliver(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local session = ref(request.session)
    if not session or bounds.fields(request, {"session"}) then return fail("INVALID", "delivery needs one session ref") end
    local plan: Plan = {kind = "none"}
    local planned = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, route, missing = M.session_row(tx, who, session)
        if not row or not route then return assert(missing) end
        local next_plan, stopped = work_store.plan(tx, who, row, route)
        if not next_plan then return assert(stopped) end
        plan = next_plan
        return transaction.success(nil, false)
    end)
    if not planned.ok then return replies.answer(planned) end
    local problem = M.execute(session, plan)
    if problem then return unavailable(problem) end
    return succeed({session = session})
end

-- Delivers every message the node held at stop, each as its session's owner.
function M.deliver_waiting(): Reply
    local db, open_error = database.open()
    if not db then return unavailable(open_error or "thread database unavailable") end
    local rows: {{[string]: unknown}}? = nil
    local listed = transaction.read(db, function(tx: sql.Transaction): Result
        local found, unread = journal.waiting_sessions(tx)
        rows = found
        return found and transaction.success(nil, false) or transaction.failure("STORAGE", unread or "read waiting sessions")
    end)
    db:release()
    if not listed.ok or not rows then return replies.answer(listed) end
    local delivered, problems: {string} = 0, {}
    for _, row in ipairs(rows) do
        local session = tostring(row.session_ref)
        -- The runtime raises for an owner it may not act as; other sessions continue.
        local acted, raw, call_error = pcall(function(): (unknown, unknown)
            local actor = assert(security.new_actor(tostring(row.owner_actor), {workspace_id = tostring(row.workspace_id)}))
            local raw, refused = assert(funcs.new():with_actor(actor)):call(DELIVER, {session = session})
            return raw, refused
        end)
        local reply = acted and object(raw) or nil
        local fault = reply and object(reply.error)
        if reply and reply.ok == true then delivered = delivered + 1
        else problems[#problems + 1] = session .. ": " .. tostring(not acted and raw or call_error or (fault and fault.message) or "no reply") end
    end
    return succeed({delivered = delivered, problems = problems})
end

-- Reads a session whose window the caller may run.
local function window(raw_request: unknown, purpose: string): (session_store.Description?, Reply?)
    local request, refused = request_input(raw_request)
    if not request then return nil, refused end
    local session = ref(request.session)
    if not session or bounds.fields(request, {"session"}) then return nil, fail("INVALID", purpose .. " needs one session ref") end
    local stored, result = replies.describe(session)
    if not stored then return nil, replies.answer(result) end
    if stored.route.delivery ~= "hook" then return nil, fail("INVALID", "only a window session has a terminal") end
    if not stored.route.definition or not security.can("bee.sessions.attach", stored.route.definition) then
        return nil, fail("DENIED", purpose .. " requires a host grant")
    end
    return stored, nil
end

-- Reserves the message waiting for a starting window as its launch prompt.
function M.launch_prompt(raw_request: unknown): Reply
    local stored, refused = window(raw_request, "a launch prompt")
    if not stored then return assert(refused) end
    if stored.state ~= "active" or (stored.active_turn and stored.active_turn.phase ~= "reserved") then return succeed({}) end
    local plan: work_store.Typed? = nil
    local taken = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = M.session_row(tx, who, stored.session)
        if not row then return assert(missing) end
        local active, stopped = work_store.in_flight(tx, who, row)
        if not active and not stopped then active, stopped = work_store.reserve(tx, who, row, nil) end
        if stopped then return stopped end
        if active and active.turn.phase == "reserved" then
            plan, stopped = work_store.typed(tx, who, active, tostring(stored.route.native_attempt_id))
        end
        return stopped or transaction.success(nil, false)
    end)
    if not taken.ok then return replies.answer(taken) end
    if not plan then return succeed({}) end
    local text = message_text(plan.turn, plan.input, plan.sender)
    if not text then return unavailable("the waiting message is unreadable", nil) end
    return succeed({prompt = text})
end

-- Whether a window may stop its agent: no turn in flight, nothing waiting and
-- placement proves the agent idle. An uncountable placement keeps it running.
function M.idle_check(raw_request: unknown): Reply
    local stored, refused = window(raw_request, "an idle check")
    if not stored then return assert(refused) end
    local attempt = stored.route.native_attempt_id
    if stored.state ~= "active" or stored.active_turn or stored.queued ~= 0 or not attempt then return succeed({stop = false}) end
    return succeed({stop = cancellation.quiet(stored.route, attempt)})
end

return M

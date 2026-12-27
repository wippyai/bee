-- MIT. Terminal-window message delivery for session owners: a queued message
-- is typed into the agent's terminal once the agent has ended a turn, and the
-- launch prompt, idle check and hook boundary carry a window's agent through
-- its turns. Terminal and registry work runs after a transaction commits.
local sql = require("sql")
local bounds = require("bounds")
local json = require("json")
local hash = require("hash")
local canonical = require("canonical")
local security = require("security")
local funcs = require("funcs")
local access = require("access")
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

-- marker opens the sender line Bee types above a turn's message. It names the
-- turn by a digest of its ref, which the agent's submitted prompt carries in
-- whatever form its terminal renders pasted text.
local function marker(turn: string): string
    return "[Bee message #" .. assert(hash.sha256(turn)):sub(1, 12)
end

-- message_text is what a turn's message types into the agent's prompt: its
-- sender line above the message.
local function message_text(turn: string, input: unknown, sender: string?): string?
    local prompt = type(input) == "string" and input or (canonical.encode(input, 16384, 16))
    if not prompt then return nil end
    if not sender then return marker(turn) .. "]\n" .. prompt end
    if #sender > 60 then sender = sender:sub(1, 57) .. "..." end
    return marker(turn) .. " from " .. sender .. "]\n" .. prompt
end

-- typed_for is whether the prompt the agent submitted is the message Bee typed
-- for the turn: it carries that turn's sender line.
local function typed_for(submitted: string, turn: string): boolean
    local start = marker(turn)
    local at = submitted:find(start, 1, true)
    local after = at and submitted:sub(at + #start, at + #start)
    return after == "]" or after == " "
end

-- outcome is what a harness call answered, or why it did not.
local function outcome(target: string, request: Object): (Object?, string?)
    local raw, call_error = funcs.call(target, request)
    local reply = object(raw)
    if not call_error and reply and reply.ok == true then return object(reply.value) or {}, nil end
    local fault = reply and object(reply.error)
    return nil, tostring(call_error or (fault and (fault.message or fault.code)) or "no reply")
end

-- type_message types a turn's message into its session's terminal. One the
-- terminal refuses settles its turn as undelivered.
local function type_message(session: string, message: work_store.Typed): string?
    local text = message_text(message.turn, message.input, message.sender)
    if not text then return "the queued message is unreadable" end
    local typed, refused = outcome(TYPE, {session = session, text = text})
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

-- execute does what a plan asks of the session's terminal once its
-- transaction committed.
local function execute(session: string, plan: Plan): string?
    if plan.kind == "type" then return type_message(session, plan) end
    if plan.kind == "warn" then return plan.message end
    if plan.kind == "idle" then
        local _, err = funcs.call(ACTIVITY, {session = session, state = "idle"})
        return err and tostring(err) or nil
    end
    if plan.kind == "none" then return nil end
    local resumed, refused = outcome(RESUME, {session = session})
    if resumed and resumed.started == false and plan.await_turn then
        return "the session's terminal is already running with no completed turn; the message waits for its first turn to end or a restart"
    end
    return refused
end

-- session_row reads the session an operation changes, with its route.
local function session_row(tx: sql.Transaction, who: Principal, session: string): (journal.Session?, journal.Route?, Result?)
    local row, row_error = journal.session(tx, session, access.visible(who, session))
    if not row then return nil, nil, records.missing(row_error, "session") end
    local route, route_error = journal.route(row)
    if not route then return nil, nil, transaction.failure("INTERNAL", route_error or "session route is corrupt") end
    return row, route, nil
end

-- send queues a message and, when the session's terminal is ready to take it,
-- reserves its turn in the same transaction. refusal names why a launch
-- definition takes no work; it runs between transactions, and the message
-- commits only under a definition it cleared. The second result is why the
-- message is not delivered yet.
function M.send(session: string, operation_key: string, input: unknown, origin: work_store.Origin?, refusal: (string) -> string?): (Reply, string?)
    local refusals: {[string]: string} = {}
    local sent: Result = transaction.failure("STALE", "session route changed; retry with the same operation key")
    local plan: Plan = {kind = "none"}
    for _ = 1, 3 do
        local unchecked: string? = nil
        plan = {kind = "none"}
        sent = replies.write(function(tx: sql.Transaction, who: Principal): Result
            local route: journal.Route? = nil
            local queued, refused = work_store.queue(tx, who, session, input, operation_key, origin, function(_: journal.Session, stored: journal.Route): Result?
                route = stored
                if stored.delivery ~= "hook" then return transaction.failure("CONFLICT", "this session predates terminal sessions and cannot run; close it and open a new one") end
                local definition = stored.definition
                if definition and not refusals[definition] then
                    unchecked = definition
                    return transaction.failure("STALE", "session route changed; retry with the same operation key")
                end
                return definition and refusals[definition] ~= "" and transaction.failure("CONFLICT", refusals[definition]) or nil
            end)
            if not queued then return assert(refused) end
            if queued.session and route then
                local planned, stopped = work_store.plan(tx, who, queued.session, route)
                if not planned then return assert(stopped) end
                plan = planned
            end
            return transaction.success(queued.receipt, false)
        end)
        if not unchecked then break end
        refusals[unchecked] = refusal(unchecked) or ""
    end
    if not sent.ok then return replies.answer(sent, operation_key), nil end
    return succeed(sent.value), execute(session, plan)
end

-- window reads a session whose window the caller may run.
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

-- launch_prompt hands a window that starts its agent the message waiting for
-- it: the reserved message, or the next queued one, which it reserves. The
-- agent takes it as its launch prompt, so nothing is typed into a terminal
-- that is still starting. A session with nothing waiting has no prompt.
function M.launch_prompt(raw_request: unknown): Reply
    local stored, refused = window(raw_request, "a launch prompt")
    if not stored then return assert(refused) end
    if stored.state ~= "active" or (stored.active_turn and stored.active_turn.phase ~= "reserved") then return succeed({}) end
    local plan: work_store.Typed? = nil
    local taken = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = session_row(tx, who, stored.session)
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

-- idle_check tells a window whether it may stop its agent: no turn is in
-- flight, nothing waits, and the placement proves the agent alive with no
-- work of its own. A placement that cannot count that work keeps it running.
function M.idle_check(raw_request: unknown): Reply
    local stored, refused = window(raw_request, "an idle check")
    if not stored then return assert(refused) end
    local attempt = stored.route.native_attempt_id
    if stored.state ~= "active" or stored.active_turn or stored.queued ~= 0 or not attempt then return succeed({stop = false}) end
    return succeed({stop = cancellation.quiet(stored.route, attempt)})
end

local EVENTS = {"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "StopFailure", "PermissionRequest"}
local POINTS: {[string]: string} = {SessionStart = "session.start", UserPromptSubmit = "prompt.submit", PreToolUse = "tool.before", PostToolUse = "tool.after"}
local BOUNDARY = {"session", "binding_id", "event", "operation_key", "attempt_id", "permission", "input", "answer", "hook_payload"}

-- turn_ended settles the turn its agent ended and plans the next message. A
-- turn another attempt took is not this agent's to end.
local function turn_ended(stored: session_store.Description, attempt: string, result: work_store.Settled, event_key: string): Reply
    local plan: Plan = {kind = "none"}
    local ended = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, route, missing = session_row(tx, who, stored.session)
        if not row or not route then return assert(missing) end
        local active, stopped = work_store.in_flight(tx, who, row)
        if stopped then return stopped end
        if not active or active.turn.phase ~= "accepted" then return transaction.success(nil, false) end
        local checkpoint = records.object(records.decode_json(tostring(active.turn.checkpoint_json)))
        if not checkpoint or checkpoint.attempt_id ~= attempt then return transaction.success(nil, false) end
        local settled = work_store.settle(tx, who, active, result, replies.derived("hook-stop", event_key))
        if not settled.ok then return settled end
        if row.state ~= "active" then return transaction.success(nil, false) end
        local planned, refused = work_store.plan(tx, who, row, route)
        if not planned then return assert(refused) end
        plan = planned
        return transaction.success(nil, false)
    end)
    if not ended.ok then return replies.answer(ended, event_key) end
    local problem = plan.kind ~= "warn" and execute(stored.session, plan) or nil
    return problem and unavailable(problem, event_key) or succeed({})
end

-- prompt_taken records a prompt the agent submits: the message Bee typed for
-- the reserved turn, which accepts that turn, or the person's own prompt,
-- which becomes the session's work when no turn is in flight.
local function prompt_taken(session: string, attempt: string, input: string?, event_key: string): Result
    return replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = session_row(tx, who, session)
        if not row then return assert(missing) end
        local active, stopped = work_store.in_flight(tx, who, row)
        if stopped then return stopped end
        if active then
            if active.turn.phase ~= "reserved" or not input or not typed_for(input, active.turn.turn_ref) then return transaction.success(nil, false) end
        elseif input then
            local queued, refused = work_store.queue(tx, who, session, input, replies.derived("hook-native", event_key), nil, nil)
            if not queued then return assert(refused) end
            if not queued.session then return transaction.success(nil, false) end
            active, stopped = work_store.reserve(tx, who, row, tostring((queued.receipt :: Object).work))
            if not active then return stopped or transaction.failure("INTERNAL", "native prompt turn unavailable") end
        else return transaction.success(nil, false) end
        return work_store.accept(tx, who, active, {attempt_id = attempt, hook_event = event_key}, replies.derived("hook-accept", event_key))
    end)
end

-- prompt_denied rejects the message Bee typed for the reserved turn.
local function prompt_denied(session: string, attempt: string, reason: string, event_key: string): Result
    return replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = session_row(tx, who, session)
        if not row then return assert(missing) end
        local active, stopped = work_store.in_flight(tx, who, row)
        if stopped then return stopped end
        if not active or active.turn.phase ~= "reserved" then return transaction.success(nil, false) end
        local accepted = work_store.accept(tx, who, active, {attempt_id = attempt, hook_event = event_key}, replies.derived("hook-deny-accept", event_key))
        if not accepted.ok then return accepted end
        return work_store.settle(tx, who, active, {state = "rejected", error = {code = "HOOK_DENIED", message = reason}}, replies.derived("hook-deny-settle", event_key))
    end)
end

function M.hook_boundary(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local who = replies.principal()
    local session, event, event_key = ref(request.session), bounds.member(request.event, EVENTS), key(request.operation_key)
    local attempt, payload = bounds.id(request.attempt_id), object(request.hook_payload) or {}
    if not session or not who or who.id ~= session or not event or not event_key or not attempt or bounds.fields(request, BOUNDARY) then
        return fail("INVALID", "hook boundary identity is invalid", event_key)
    end
    local input, answer = bounds.text(request.input, 65536), bounds.text(request.answer, 65536)
    if request.input ~= nil and (event ~= "UserPromptSubmit" or not input) then return fail("INVALID", "native prompt is invalid", event_key) end
    if request.answer ~= nil and (event ~= "Stop" or not answer) then return fail("INVALID", "the agent's reply is invalid", event_key) end
    if not security.can("bee.sessions.hook_boundary", session) then return fail("DENIED", "hook boundary requires the authenticated gateway", event_key) end
    local stored, result = replies.describe(session)
    if not stored then return replies.answer(result, event_key) end
    local route, active = stored.route, stored.active_turn
    if route.delivery ~= "hook" then
        if event == "Stop" or event == "StopFailure" then return succeed({}) end
        local binding = bounds.id(request.binding_id)
        if not binding then return fail("INVALID", "managed hook has no binding", event_key) end
        local target = event == "PermissionRequest" and "bee.harness.binding:permission_hook" or "bee.harness.binding:extension_hook"
        local answered, failure = outcome(target, {binding_id = binding, event_id = event_key, payload = request.hook_payload})
        return answered and succeed(answered) or unavailable(failure or "managed hook unavailable", event_key)
    end
    if route.native_attempt_id ~= attempt then return fail("STALE", "hook belongs to an earlier native attachment", event_key) end
    -- The turn's result is the agent's final message; a harness whose stop
    -- carries no message ended its turn with the reply only on its screen.
    if event == "Stop" or event == "StopFailure" then
        local ended: work_store.Settled = {state = "succeeded", schema = work_store.OUTPUT,
            value = {text = answer or "The agent ended its turn; its reply is shown in its terminal"}}
        if event == "StopFailure" then
            ended = {state = "failed", error = {code = "INTERACTIVE_FAILED", message = bounds.text(payload.error_details, 4096) or "Interactive turn failed"}}
        end
        return turn_ended(stored, attempt, ended, event_key)
    end
    if event == "PermissionRequest" then
        local permission = bounds.object(request.permission)
        if not permission then return fail("INVALID", "permission hook omitted its request", event_key) end
        local fields: Object = {session = session, definition = route.definition, plan_digest = route.plan_digest,
            driver_binding_ref = route.driver_binding_ref, profile_id = route.profile_id, effective_profile = route.effective_profile,
            attempt_id = attempt, thread_id = stored.thread_ref, action_id = permission.action_id, binding_id = permission.binding_id,
            turn = active and active.turn, claim = active and active.claim, event_id = event_key, payload = permission.payload,
            saved_profile_id = route.saved_profile_id, saved_profile_revision = route.saved_profile_revision, transport = permission.transport}
        local response, response_error = funcs.call("bee.harness.permission.external.binding:answer_hook", fields)
        if response_error then return unavailable(tostring(response_error), event_key) end
        local reply = bounds.object(response)
        if not reply or type(reply.ok) ~= "boolean" then return unavailable("invalid permission hook reply", event_key) end
        if reply.ok ~= true then
            local fault = bounds.object(reply.error)
            return fail("PERMISSION_REFUSED", fault and bounds.text(fault.message, 4096) or "permission hook refused", event_key)
        end
        return succeed(reply.value)
    end
    local tool_input: unknown, tool_output: unknown = payload.tool_input, payload.tool_response
    if type(tool_input) == "string" then tool_input = json.decode(tool_input) end
    local extension, extension_error = outcome("bee.threads.hooks:dispatch", {session_ref = session, thread_id = stored.thread_ref,
        workspace_id = stored.workspace, point = POINTS[event], occurrence_id = event_key, turn_ref = active and active.turn,
        tool_name = payload.tool_name, tool_call_id = payload.tool_use_id, input = tool_input, output = tool_output, text = input})
    if not extension then return unavailable(extension_error or "hook dispatcher unavailable", event_key) end
    if event == "UserPromptSubmit" then
        local taken = extension.denied == true and prompt_denied(session, attempt, tostring(extension.reason), event_key)
            or extension.denied ~= true and prompt_taken(session, attempt, input, event_key) or nil
        if taken and not taken.ok then return replies.answer(taken, event_key) end
    end
    return succeed({extension_response = extension, hook_driver = route.provider})
end
return M

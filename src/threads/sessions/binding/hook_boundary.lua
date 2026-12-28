-- MIT. What an agent's own hooks tell its session: the prompt it submits
-- takes a turn, its stop ends one, and its tool calls and permission requests
-- are answered by the hooks and the person Bee asks.
local sql = require("sql")
local bounds = require("bounds")
local json = require("json")
local security = require("security")
local funcs = require("funcs")
local access = require("access")
local transaction = require("transaction")
local journal = require("journal")
local session_store = require("session_store")
local work_store = require("work_store")
local delivery = require("delivery")
local replies = require("replies")
local M = {}
type Object = replies.Object
type Reply = replies.Reply
type Result = replies.Result
type Principal = replies.Principal
type Plan = work_store.Plan
type PromptFact = "ready" | "waiting" | "busy"
local fail, unavailable, succeed = replies.fail, replies.unavailable, replies.succeed
local request_input, key, ref = replies.request_input, replies.key, replies.ref

local EVENTS = {"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "Stop", "StopFailure", "PermissionRequest", "Status"}
local POINTS: {[string]: string} = {SessionStart = "session.start", UserPromptSubmit = "prompt.submit", PreToolUse = "tool.before", PostToolUse = "tool.after", Status = "prompt.report"}
local BOUNDARY = {"session", "binding_id", "event", "operation_key", "attempt_id", "permission", "input", "answer", "hook_payload"}

-- turn_ended settles the turn its agent ended and plans the next message. A
-- turn another attempt took is not this agent's to end.
local function turn_ended(stored: session_store.Description, attempt: string, result: work_store.Settled, event_key: string): Reply
    local plan: Plan = {kind = "none"}
    local ended = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, route, missing = delivery.session_row(tx, who, stored.session)
        if not row or not route then return assert(missing) end
        local active, stopped = work_store.in_flight(tx, who, row)
        if stopped then return stopped end
        if not active or active.turn.phase ~= "accepted" then return transaction.success(nil, false) end
        local checkpoint, corrupt = journal.checkpoint(active.turn.checkpoint_json)
        if corrupt then return transaction.failure("INTERNAL", corrupt) end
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
    local problem = plan.kind ~= "warn" and delivery.execute(stored.session, plan) or nil
    return problem and unavailable(problem, event_key) or succeed({})
end

-- prompt_reported records what the agent shows at its prompt and types the
-- waiting message once it waits there. A turn already in flight and a held
-- queue plan nothing to type.
local function prompt_reported(session: string, attempt: string, fact: PromptFact, standing: boolean, event_key: string): Reply
    local plan: Plan = {kind = "none"}
    local reported = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = delivery.session_row(tx, who, session)
        if not row then return assert(missing) end
        local ready, refused = session_store.report_prompt(tx, row, attempt, fact, standing)
        if refused then return refused end
        if not ready then return transaction.success(nil, false) end
        local current, route, unread = delivery.session_row(tx, who, session)
        if not current or not route then return assert(unread) end
        local planned, stopped = work_store.plan(tx, who, current, route)
        if not planned then return assert(stopped) end
        plan = planned
        return transaction.success(nil, false)
    end)
    if not reported.ok then return replies.answer(reported, event_key) end
    local problem = plan.kind == "type" and delivery.execute(session, plan) or nil
    return problem and unavailable(problem, event_key) or succeed({})
end

-- prompt_taken records a prompt the agent submits: the message Bee typed for
-- the reserved turn, which accepts that turn, or the person's own prompt,
-- which becomes the session's work when no turn is in flight.
local function prompt_taken(session: string, attempt: string, input: string?, event_key: string): Result
    return replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, _, missing = delivery.session_row(tx, who, session)
        if not row then return assert(missing) end
        local active, stopped = work_store.in_flight(tx, who, row)
        if stopped then return stopped end
        if active then
            if active.turn.phase ~= "reserved" or not input or not delivery.typed_for(input, active.turn.turn_ref) then return transaction.success(nil, false) end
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
        local row, _, missing = delivery.session_row(tx, who, session)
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
    local who = access.sessions_principal()
    local session, event, event_key = ref(request.session), bounds.member(request.event, EVENTS), key(request.operation_key)
    local attempt = bounds.id(request.attempt_id)
    if not session or not who or who.id ~= session or not event or not event_key or not attempt or bounds.fields(request, BOUNDARY) then
        return fail("INVALID", "hook boundary identity is invalid", event_key)
    end
    local payload = request.hook_payload == nil and {} or bounds.object(request.hook_payload)
    if not payload then return fail("INVALID", "hook payload must be an object", event_key) end
    local input, answer = bounds.text(request.input, 65536), bounds.text(request.answer, 65536)
    if request.input ~= nil and (event ~= "UserPromptSubmit" or not input) then return fail("INVALID", "native prompt is invalid", event_key) end
    if request.answer ~= nil and (event ~= "Stop" or not answer) then return fail("INVALID", "the agent's reply is invalid", event_key) end
    if not security.can("bee.sessions.hook_boundary", session) then return fail("DENIED", "hook boundary requires the authenticated gateway", event_key) end
    local stored, result = replies.describe(session)
    if not stored then return replies.answer(result, event_key) end
    local route, active = stored.route, stored.active_turn
    if route.delivery ~= "hook" then
        if event == "Stop" or event == "StopFailure" or event == "Status" then return succeed({}) end
        local binding = bounds.id(request.binding_id)
        if not binding then return fail("INVALID", "managed hook has no binding", event_key) end
        local target = event == "PermissionRequest" and "bee.harness.binding:permission_hook" or "bee.harness.binding:extension_hook"
        local answered, failure = delivery.outcome(target, {binding_id = binding, event_id = event_key, payload = request.hook_payload})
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
    if event == "SessionStart" and payload.source ~= nil then tool_input = {source = payload.source} end
    if event == "Status" then tool_input = {agent_state = payload.agent_state, tool_confirmation_pending = payload.tool_confirmation_pending} end
    local extension, extension_error = delivery.outcome("bee.threads.hooks:dispatch", {session_ref = session, thread_id = stored.thread_ref,
        workspace_id = stored.workspace, point = POINTS[event], occurrence_id = event_key, turn_ref = active and active.turn,
        tool_name = payload.tool_name, tool_call_id = payload.tool_use_id, input = tool_input, output = tool_output, text = input})
    if not extension then return unavailable(extension_error or "hook dispatcher unavailable", event_key) end
    if event == "UserPromptSubmit" then
        local taken = extension.denied == true and prompt_denied(session, attempt, tostring(extension.reason), event_key)
            or extension.denied ~= true and prompt_taken(session, attempt, input, event_key) or nil
        if taken and not taken.ok then return replies.answer(taken, event_key) end
    end
    local fact: PromptFact? = nil
    if extension.prompt == "ready" then fact = "ready" elseif extension.prompt == "waiting" then fact = "waiting"
    elseif extension.prompt == "busy" then fact = "busy" end
    if fact then
        local reported = prompt_reported(session, attempt, fact, event == "Status", event_key)
        if reported.ok ~= true then return reported end
    end
    -- A Status report has no answer to give the agent.
    if event == "Status" then return succeed({}) end
    return succeed({extension_response = extension, hook_driver = route.provider})
end

return M

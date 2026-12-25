-- MIT. Terminal-window message delivery for session owners: a queued message
-- is typed into the agent's terminal once the agent has ended a turn, and the
-- launch prompt, idle check and hook boundary carry a window's agent through
-- its turns.
local bounds = require("bounds")
local json = require("json")
local journal = require("journal")
local database = require("database")
local work_store = require("work_store")
local hash = require("hash")
local canonical = require("canonical")
local security = require("security")
local funcs = require("funcs")
local cancellation = require("cancellation")
local replies = require("replies")
local M = {}
type Object = replies.Object
type Reply = replies.Reply
local object = replies.object
local fail = replies.fail
local unavailable = replies.unavailable
local succeed = replies.succeed
local request_input = replies.request_input
local identity = replies.identity
local key = replies.key
local ref = replies.ref
local describe = replies.describe
local TYPE = "bee.harness.binding:present_type"
local RESUME = "bee.harness.binding:present_restore"
local ACTIVITY = "bee.harness.binding:present_activity"

-- The turn's result is the agent's final message; a harness whose stop
-- carries no message ended its turn with the reply only on its screen.
local function reply_of(answer: unknown): string
    if type(answer) == "string" then return answer end
    return "The agent ended its turn; its reply is shown in its terminal"
end

-- prompt_text is a message's input as the text typed for it.
local function prompt_text(value: unknown): string?
    if type(value) == "string" then return value end
    return (canonical.encode(value, 16384, 16))
end

-- marker opens the sender line Bee types above a turn's message. It names the
-- turn by a digest of its ref, which the agent's submitted prompt carries in
-- whatever form its terminal renders pasted text.
local function marker(turn: string): string
    return "[Bee message #" .. assert(hash.sha256(turn)):sub(1, 12)
end

-- message_text is what a queued message types into the agent's prompt: the
-- turn's sender line, naming a sender other than the session the way
-- Sessions lists it, above the message.
local function message_text(turn: string, input: unknown, sender: Object?, session: string, sender_title: string?): string?
    local prompt = prompt_text(input)
    if not prompt then return nil end
    if not sender or sender.id == session then return marker(turn) .. "]\n" .. prompt end
    local name = tostring(sender.id)
    if sender_title and sender_title ~= "" then
        name = sender_title
    elseif sender.kind == "session" and sender_title == nil then
        local current = describe(name)
        local title = current and bounds.text(current.title, 512)
        if title and title ~= "" then name = title end
    end
    if #name > 60 then name = name:sub(1, 57) .. "..." end
    return marker(turn) .. " from " .. name .. "]\n" .. prompt
end

local SEND_CODES: {[string]: string} = {
    NOT_FOUND = "NOT_FOUND", DENIED = "DENIED", CONFLICT = "CONFLICT",
    BUDGET_EXCEEDED = "BUDGET_EXCEEDED", STALE = "STALE", INVALID_ARGUMENT = "INVALID",
}

local function with_db(fn: (any) -> work_store.Result): (work_store.Result?, string?)
    local db, err = database.open()
    if not db then return nil, err or "thread database unavailable" end
    local res = fn(db)
    db:release()
    return res, nil
end

-- settle_reserved_via_journal accepts and settles a reserved turn through the
-- journal contract when the caller has no direct store authority.
local function settle_reserved_via_journal(turn: string, claim: string, input_digest: unknown,
    checkpoint: Object, accept_key: string, settle_key: string, result: Object): string?
    local _, accept_error = journal.invoke("turn_accept", {turn = turn, claim = claim,
        input_digest = input_digest, checkpoint = checkpoint, operation_key = accept_key})
    if accept_error then return accept_error end
    local _, settle_error = journal.invoke("work_settle", {turn = turn, claim = claim,
        operation_key = settle_key, result = result})
    return settle_error
end

local function derived_key(prefix: string, seed: string): string
    if #prefix + #seed <= 128 then return prefix .. seed end
    return prefix .. assert(hash.sha256(seed)):sub(1, 64)
end

-- execute_delivery performs post-commit terminal IO for a delivery plan
-- produced by either local session_send or hook stop delivery.
local function execute_delivery(session: string, plan: Object, key_seed: string, caller: string?): string?
    local kind = plan.kind
    if kind == "none" then return nil end
    if kind == "warn" then return tostring(plan.message or "session delivery deferred") end
    if kind == "resume" then
        local resumed, err = funcs.call(RESUME, {session = session})
        local reply = object(resumed)
        if not err and reply and reply.ok == true then
            local value = object(reply.value)
            if value and value.started == false and plan.await_turn == true then
                return "the session's terminal is already running with no completed turn; the message waits for its first turn to end or a restart"
            end
            return nil
        end
        local fault = reply and object(reply.error)
        return tostring(err or (fault and fault.message) or "the session's terminal could not resume")
    end
    if kind == "idle" then
        local _, err = funcs.call(ACTIVITY, {session = session, state = "idle"})
        return err and tostring(err) or nil
    end
    if kind ~= "type" then return nil end
    local turn, claim = tostring(plan.turn), tostring(plan.claim)
    local sender_title = caller and (type(plan.sender_title) == "string" and plan.sender_title or "") or nil
    local text = message_text(turn, plan.input, object(plan.sender), session, sender_title)
    if not text then return "the queued message is unreadable" end
    local typed, err = funcs.call(TYPE, {session = session, text = text})
    local reply = object(typed)
    if not err and reply and reply.ok == true then return nil end
    local fault = reply and object(reply.error)
    local reason = tostring(err or (fault and fault.message) or "no reply")
    local attempt_id = tostring(plan.native_attempt_id or turn)
    if caller then
        local settled, open_err = with_db(function(db: any): work_store.Result
            return work_store.fail_undelivered(db, caller, turn, claim, tostring(plan.input_digest), attempt_id, key_seed, reason)
        end)
        if not settled then return open_err end
        return not settled.ok and (settled.message or "could not settle undelivered turn") or nil
    end
    local message = ("The session's terminal could not take the message: " .. reason):sub(1, 4096)
    return settle_reserved_via_journal(turn, claim, plan.input_digest, {attempt_id = attempt_id},
        derived_key("deliver-accept:", key_seed), derived_key("deliver-failed:", key_seed),
        {state = "failed", error = {code = "UNDELIVERED", message = message}})
end

-- send checks the session's immutable launch definition outside any
-- transaction, then queues and (when ready) reserves/pulls in one write
-- transaction, releasing the database before any registry or terminal IO.
function M.send(session: string, operation_key: string, input: unknown, check_delivery: ((string) -> string?)?): (Reply, string?)
    local caller = identity()
    if not caller then return fail("DENIED", "the authenticated caller has no workspace identity", operation_key), nil end
    local request = {session = session, operation_key = operation_key, input = input, output_schema = "bee:Text@1"}
    local checked_def: string? = nil
    local checked_refusal: string? = nil
    local function error_reply(result: work_store.Result): Reply
        local code = result.code and SEND_CODES[result.code]
        return code and fail(code, result.message or "send refused", operation_key) or unavailable(result.message or "Threads returned no work receipt", operation_key)
    end
    local last: work_store.Result? = nil
    for _ = 1, 3 do
        local info, open_err = with_db(function(db: any): work_store.Result
            return work_store.session_route(db, caller, session)
        end)
        if not info then return unavailable(assert(open_err), operation_key), nil end
        if not info.ok then return error_reply(info), nil end
        local route = object(info.value) or {}
        local def = route.deliverable == true and type(route.definition) == "string" and route.definition or nil
        if def and check_delivery and def ~= checked_def then checked_def, checked_refusal = def, check_delivery(def) end
        local check = {revision = bounds.integer(route.revision), definition = def, refusal = def and checked_refusal or nil}
        local result, send_err = with_db(function(db: any): work_store.Result
            return work_store.session_send(db, caller, request, check)
        end)
        if not result then return unavailable(assert(send_err), operation_key), nil end
        last = result
        if result.ok or result.code ~= "STALE" then break end
    end
    local result = assert(last)
    if not result.ok then return error_reply(result), nil end
    local value = object(result.value)
    local receipt, plan = value and value.receipt, value and object(value.delivery)
    if not receipt or not plan then return unavailable("Threads returned no work receipt", operation_key), nil end
    return succeed(receipt), execute_delivery(session, plan, "send:" .. operation_key, caller)
end

-- typed_for is whether the prompt the agent submitted is the message Bee typed
-- for the turn: it carries that turn's sender line.
local function typed_for(submitted: string, turn: string): boolean
    local start = marker(turn)
    local at = submitted:find(start, 1, true)
    local after = at and submitted:sub(at + #start, at + #start)
    return after == "]" or after == " "
end

local function pull_turn(turn: string, claim: string): (Object?, string?)
    local pulled, pull_error = journal.invoke("turn_pull", {turn = turn, claim = claim})
    local value = object(pulled)
    if pull_error or not value then return nil, pull_error or "turn input is unavailable" end
    return value, nil
end

local function reserve_and_pull(session: string, op_key: string, work: unknown): (string?, string?, Object?, string?)
    local reserved, err = journal.invoke("turn_reserve", {session = session, operation_key = op_key, work = work})
    local next_turn = object(reserved)
    if err or not next_turn then return nil, nil, nil, err or "the next message could not be reserved" end
    if not next_turn.turn then return nil, nil, next_turn, nil end
    local turn, claim = tostring(next_turn.turn), tostring(next_turn.claim)
    local pulled, pull_err = pull_turn(turn, claim)
    if not pulled then return nil, nil, nil, pull_err end
    return turn, claim, pulled, nil
end

-- claimed_and_pulled recovers an active turn's claim and pulls its envelope.
local function claimed_and_pulled(active: Object, op_key: string): (string?, Object?, string?)
    local recovered, err = journal.invoke("turn_recover", {turn = active.turn, operation_key = op_key})
    local claim = object(recovered)
    local value = claim and bounds.text(claim.claim, 128)
    if err or not value then return nil, nil, err or "the turn's claim is unavailable" end
    local pulled, pull_err = pull_turn(tostring(active.turn), value)
    if not pulled then return nil, nil, pull_err end
    return value, pulled, nil
end

-- launch_prompt hands a window that starts its agent the message waiting for
-- it: the reserved message, or the next queued one, which it reserves. The
-- agent takes it as its launch prompt, so nothing is typed into a terminal
-- that is still starting. A session with nothing waiting has no prompt.
function M.launch_prompt(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local session = ref(request.session)
    if not session or bounds.fields(request, {"session"}) then return fail("INVALID", "launch_prompt needs one session ref") end
    local raw, read_error = journal.invoke("session_describe", {session = session})
    local stored = object(raw)
    local route = stored and object(stored.route)
    if read_error or not stored or not route then return unavailable(read_error or "session is unavailable", nil) end
    if route.delivery ~= "hook" then return fail("INVALID", "only a window session starts a terminal") end
    local definition = ref(route.definition)
    if not definition or not security.can("bee.sessions.attach", definition) then return fail("DENIED", "a launch prompt requires a host grant") end
    if stored.state ~= "active" then return succeed({}) end
    local active = object(stored.active_turn)
    local turn: string? = nil
    local input: Object? = nil
    if active then
        if active.phase ~= "reserved" then return succeed({}) end
        local pulled: Object? = nil
        local err: string? = nil
        local current_claim = bounds.text(active.claim, 128)
        if current_claim then
            pulled, err = pull_turn(tostring(active.turn), current_claim)
        end
        if not pulled then
            local recover_key = derived_key("launch-recover:", tostring(active.turn) .. ":" .. tostring(route.native_attempt_id) .. ":" .. tostring(active.owner_epoch))
            _, pulled, err = claimed_and_pulled(active, recover_key)
        end
        if not pulled then return unavailable(err or "the waiting message is unreadable", nil) end
        turn, input = tostring(active.turn), pulled
    else
        local reserved_turn, _, pulled, err = reserve_and_pull(session,
            derived_key("launch:", tostring(route.native_attempt_id) .. ":" .. tostring(stored.head_sequence)), nil)
        if not pulled then return unavailable(err or "the waiting message is unreadable", nil) end
        if not reserved_turn then return succeed({}) end
        turn, input = reserved_turn, pulled
    end
    local text = message_text(assert(turn), input.input, object(input.sender), session)
    if not text then return unavailable("the waiting message is unreadable", nil) end
    return succeed({prompt = text})
end

-- idle_check tells a window whether it may stop its agent: no turn is in
-- flight, nothing waits, and the placement proves the agent alive with no
-- work of its own. A placement that cannot count that work keeps it running.
function M.idle_check(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local session = ref(request.session)
    if not session or bounds.fields(request, {"session"}) then return fail("INVALID", "idle_check needs one session ref") end
    local raw, read_error = journal.invoke("session_describe", {session = session})
    local stored = object(raw)
    local route = stored and object(stored.route)
    if read_error or not stored or not route then return unavailable(read_error or "session is unavailable", nil) end
    if route.delivery ~= "hook" then return fail("INVALID", "only a window session runs a terminal") end
    local definition = ref(route.definition)
    if not definition or not security.can("bee.sessions.attach", definition) then return fail("DENIED", "an idle check requires a host grant") end
    if stored.state ~= "active" or stored.active_turn ~= nil or bounds.integer(stored.queued) ~= 0 then return succeed({stop = false}) end
    local attempt = bounds.id(route.native_attempt_id)
    if not attempt then return succeed({stop = false}) end
    return succeed({stop = cancellation.quiet(route.placement_methods, attempt, route)})
end

-- deliver_next reserves and delivers the session's next queued message after
-- a turn ends through the journal contract, sharing execute_delivery with
-- send. After a failed turn nothing is typed: the queue waits until the agent
-- ends a turn it was prompted for in its terminal, or restarts.
local function deliver_next(session: string, key_seed: string): string?
    local raw, read_error = journal.invoke("session_describe", {session = session})
    local stored = object(raw)
    local route = stored and object(stored.route)
    if read_error or not stored or not route then return read_error or "the session is unavailable" end
    if route.delivery ~= "hook" or stored.state ~= "active" or stored.active_turn ~= nil then return nil end
    if stored.terminal_input == "held" then
        return bounds.integer(stored.queued) == 0 and execute_delivery(session, {kind = "idle"}, key_seed, nil) or nil
    end
    if stored.terminal_input ~= "ready" then return execute_delivery(session, {kind = "resume", await_turn = true}, key_seed, nil) end
    local turn, claim, input, err = reserve_and_pull(session, derived_key("deliver:", key_seed), nil)
    if not input then return err end
    if not turn or not claim then
        return input.state == "idle" and execute_delivery(session, {kind = "idle"}, key_seed, nil) or nil
    end
    return execute_delivery(session, {kind = "type", turn = turn, claim = claim, input_digest = input.input_digest,
        input = input.input, sender = object(input.sender), native_attempt_id = route.native_attempt_id}, key_seed, nil)
end

function M.hook_boundary(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local caller = identity()
    local session, event, event_key = ref(request.session), request.event, key(request.operation_key)
    local attempt = bounds.id(request.attempt_id)
    if not session or caller ~= session or not event_key or not attempt or bounds.fields(request, {"session", "binding_id", "event", "operation_key", "attempt_id", "permission", "input", "answer", "hook_payload"})
        or (event ~= "SessionStart" and event ~= "UserPromptSubmit" and event ~= "PreToolUse" and event ~= "PostToolUse" and event ~= "Stop" and event ~= "StopFailure" and event ~= "PermissionRequest") then return fail("INVALID", "hook boundary identity is invalid", event_key) end
    if request.input ~= nil and (event ~= "UserPromptSubmit" or bounds.text(request.input, 65536) == nil) then return fail("INVALID", "native prompt is invalid", event_key) end
    if request.answer ~= nil and (event ~= "Stop" or bounds.text(request.answer, 65536) == nil) then return fail("INVALID", "the agent's reply is invalid", event_key) end
    if not security.can("bee.sessions.hook_boundary", session) then return fail("DENIED", "hook boundary requires the authenticated gateway", event_key) end
    local raw, err = journal.invoke("session_describe", {session = session})
    local stored = object(raw)
    local route = stored and object(stored.route)
    if err or not route then return unavailable(err or "interactive route unavailable", event_key) end
    if route.delivery ~= "hook" then
        if event == "Stop" or event == "StopFailure" then return succeed({}) end
        local binding = bounds.id(request.binding_id)
        if not binding then return fail("INVALID", "managed hook has no binding", event_key) end
        local target = event == "PermissionRequest" and "bee.harness.binding:permission_hook" or "bee.harness.binding:extension_hook"
        local raw, failure = funcs.call(target, {binding_id = binding, event_id = event_key, payload = request.hook_payload})
        local reply = bounds.object(raw)
        if failure or not reply or reply.ok ~= true then
            local fault = reply and bounds.object(reply.error)
            return unavailable(tostring(failure or (fault and fault.message) or "managed hook unavailable"), event_key)
        end
        return succeed(reply.value)
    end
    if route.native_attempt_id ~= attempt then return fail("STALE", "hook belongs to an earlier native attachment", event_key) end
    local extension_response: Object? = nil
    local points = {SessionStart = "session.start", UserPromptSubmit = "prompt.submit", PreToolUse = "tool.before", PostToolUse = "tool.after"}
    local point = points[tostring(event)]
    if point then
        local payload = bounds.object(request.hook_payload) or {}
        local tool_input: unknown = payload.tool_input
        local tool_output: unknown = payload.tool_response
        if type(tool_input) == "string" then tool_input = json.decode(tool_input) end
        local active_turn = bounds.object(stored.active_turn)
        local response, failure = funcs.call("bee.threads.hooks:dispatch", {session_ref = session, thread_id = stored.thread_ref,
            workspace_id = stored.workspace, point = point, occurrence_id = event_key, turn_ref = active_turn and active_turn.turn,
            tool_name = payload.tool_name, tool_call_id = payload.tool_use_id, input = tool_input, output = tool_output, text = request.input})
        local reply = bounds.object(response)
        if failure or not reply or reply.ok ~= true then
            local fault = reply and bounds.object(reply.error)
            return unavailable(tostring(failure or (fault and fault.message) or "hook dispatcher unavailable"), event_key)
        end
        extension_response = assert(bounds.object(reply.value))
        if extension_response.denied == true then
            if event == "UserPromptSubmit" and active_turn and active_turn.phase == "reserved" then
                local current, input, pull_error = claimed_and_pulled(active_turn, "hook-deny:" .. event_key)
                if not current or not input then return unavailable(pull_error or "denied turn input unavailable", event_key) end
                local settle_error = settle_reserved_via_journal(tostring(active_turn.turn), current, input.input_digest,
                    {attempt_id = attempt, hook_event = event_key}, "hook-deny-accept:" .. event_key, "hook-deny-settle:" .. event_key,
                    {state = "rejected", error = {code = "HOOK_DENIED", message = extension_response.reason}})
                if settle_error then return unavailable(settle_error, event_key) end
            end
            return succeed({extension_response = extension_response, hook_driver = route.provider})
        end
        if event ~= "UserPromptSubmit" then return succeed({extension_response = extension_response, hook_driver = route.provider}) end
    end
    if event == "PermissionRequest" then
        local permission = bounds.object(request.permission)
        local active = bounds.object(stored.active_turn)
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
    local event_digest, digest_error = hash.sha256(event_key)
    if not event_digest then return unavailable(tostring(digest_error), event_key) end
    local boundary_key = event_digest
    local active = object(stored.active_turn)
    if event ~= "UserPromptSubmit" then
        if not active or active.phase ~= "accepted" then return succeed({}) end
        local claim, turn, pull_error = claimed_and_pulled(active, "hook-recover:" .. boundary_key)
        local checkpoint = turn and object(turn.checkpoint)
        if not claim or not checkpoint then return unavailable(pull_error or "interactive checkpoint unavailable", event_key) end
        if checkpoint.attempt_id ~= attempt then return succeed({}) end
        local payload = bounds.object(request.hook_payload)
        local reason = payload and bounds.text(payload.error_details, 4096) or "Interactive turn failed"
        local settled, settle_error = journal.invoke("work_settle", {turn = active.turn, claim = claim,
            operation_key = "hook-stop:" .. boundary_key, result = event == "Stop" and {state = "succeeded", schema = "bee:Text@1", value = {text = reply_of(request.answer)}}
                or {state = "failed", error = {code = "INTERACTIVE_FAILED", message = reason}}})
        if settle_error or not settled then return unavailable(settle_error or "interactive turn settlement unavailable", event_key) end
        local problem = deliver_next(session, "after:" .. boundary_key)
        if problem then return unavailable(problem, event_key) end
        return succeed({})
    end
    -- A prompt the agent submits is either the message Bee typed for the
    -- reserved turn, which accepts that turn, or the person's own prompt,
    -- which becomes the session's work when no turn is in flight.
    local function submit_reply(): Reply
        return succeed({extension_response = extension_response, hook_driver = extension_response and route.provider or nil})
    end
    local turn_ref: string? = nil
    local claim: string? = nil
    local input: Object? = nil
    if active and active.phase == "reserved" then
        local current, typed, pull_error = claimed_and_pulled(active, "hook-recover:" .. boundary_key)
        if not current or not typed then return unavailable(pull_error or "interactive turn input unavailable", event_key) end
        if type(request.input) ~= "string" or not typed_for(request.input, tostring(active.turn)) then return submit_reply() end
        turn_ref, claim, input = tostring(active.turn), current, typed
    elseif not active and request.input ~= nil then
        local sent, send_error = journal.invoke("work_send", {session = session, operation_key = "hook-native:" .. boundary_key,
            input = request.input, output_schema = "bee:Text@1"})
        local native_work = object(sent)
        if send_error or not native_work then return unavailable(send_error or "native prompt journal unavailable", event_key) end
        local reserved_turn, reserved_claim, pulled, pull_err = reserve_and_pull(session, "hook-native-start:" .. boundary_key, native_work.work)
        if not pulled then return unavailable(pull_err or "native prompt turn unavailable", event_key) end
        if not reserved_turn or not reserved_claim then return submit_reply() end
        turn_ref, claim, input = reserved_turn, reserved_claim, pulled
    else
        return submit_reply()
    end
    if assert(input).phase == "settled" then return submit_reply() end
    local accepted, accept_error = journal.invoke("turn_accept", {turn = turn_ref, claim = claim, input_digest = assert(input).input_digest,
        checkpoint = {attempt_id = route.native_attempt_id, hook_event = event_key}, operation_key = "hook-accept:" .. boundary_key})
    if accept_error or not accepted then return unavailable(accept_error or "interactive turn accept unavailable", event_key) end
    return submit_reply()
end
return M

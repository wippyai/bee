-- MIT. Session, work and operation observations, and the close and removal a
-- session reaches once its agent is proved stopped.
local sql = require("sql")
local bounds = require("bounds")
local access = require("access")
local database = require("database")
local transaction = require("transaction")
local hash = require("hash")
local cancellation = require("cancellation")
local time = require("time")
local logger = require("logger")
local funcs = require("funcs")
local approval_requests = require("approval_requests")
local commits = require("commits")
local seam = require("seam")
local security = require("security")
local protocol = require("protocol")
local removal = require("removal")
local resolution = require("resolution")
local replies = require("replies")
local catalog_service = require("catalog_service")
local session_store = require("session_store")
local work_store = require("work_store")
local work_queries = require("work_queries")
local records = require("records")
local journal = require("journal")

local M = {}
type Object = replies.Object
type Reply = replies.Reply
type Result = replies.Result
type Principal = replies.Principal
type Described = work_queries.Described
type WorkAwait = protocol.WorkAwait

local fail, unavailable, succeed = replies.fail, replies.unavailable, replies.succeed
local request_input, key, ref = replies.request_input, replies.key, replies.ref

-- admission_refusal is the step the person takes before an active terminal
-- session's agent may use its tools again: the hook refuses each tool call
-- of a session whose admitted choices stand changed.
local function admission_refusal(session: session_store.Description): string?
    local route = session.route
    if route.delivery ~= "hook" or session.state ~= "active" or not route.definition or not route.driver_binding_ref or not route.profile_id then return nil end
    local _, _, refusal = resolution.standing({definition_ref = route.definition, binding_ref = route.driver_binding_ref, profile_id = route.profile_id,
        workspace_id = session.workspace, saved_profile_id = route.saved_profile_id, saved_profile_revision = route.saved_profile_revision})
    return refusal
end

local function uncertainty_of(work: Described): protocol.Evidence?
    local none: {string} = {}
    return work.uncertainty and {summary = work.uncertainty.summary, artifacts = none} or nil
end

-- result_of is the settled result of a work as callers see it.
local function result_of(work: Described): protocol.Result?
    local result = work.result
    if not result then return nil end
    if result.state == "succeeded" then
        return {outcome = "succeeded", schema = result.schema, value = result.value, artifacts = result.artifacts or {}, usage = result.usage or {}}
    end
    return {outcome = result.state, error = {code = result.error.code, message = result.error.message, retry = "never"}, artifacts = result.artifacts or {}} :: protocol.Result
end

-- observed reports a work as an await observation. A work without a result or
-- uncertainty is pending; its wait ended at the caller's timeout.
local function observed(work: Described): WorkAwait
    local cursor, result, evidence = tostring(work.revision), result_of(work), uncertainty_of(work)
    if result and (result.outcome == "succeeded" or result.error.code ~= "AGENT_EXITED") then
        return {subject_kind = "work", subject = work.work, cursor = cursor, tag = "ready", result = result}
    end
    if evidence then return {subject_kind = "work", subject = work.work, cursor = cursor, tag = "uncertain", evidence = evidence} end
    return {subject_kind = "work", subject = work.work, cursor = cursor, tag = "pending", reason = "timeout"}
end

local function described(work: string): (Described?, Result)
    local value: Described? = nil
    local result = replies.read(function(tx: sql.Transaction, who: Principal): Result
        local refused: Result? = nil
        value, refused = work_queries.describe(tx, who, work)
        return refused or transaction.success(nil, false)
    end)
    return value, result
end

-- blocking records the calling session's wait for the time a read is about to
-- block, on the node where the session lives. A caller that is no session
-- records nothing.
function M.blocking(): (integer) -> (() -> (), Result?)
    return function(wait_ms: integer): (() -> (), Result?)
        local function nothing() end
        local who = access.sessions_principal()
        if not who or not who.id:match("^bs:") then return nothing, nil end
        local begun = replies.write(function(tx: sql.Transaction, caller: Principal): Result
            return session_store.begin_wait(tx, caller, wait_ms)
        end)
        if not begun.ok then return nothing, begun end
        local value = bounds.object(begun.value)
        local wait = value and bounds.id(value.wait)
        if not wait then return nothing, nil end
        return function()
            local ended = replies.write(function(tx: sql.Transaction, _: Principal): Result return session_store.end_wait(tx, wait) end)
            if not ended.ok then logger:warn("Session wait stays recorded until its deadline", {wait = wait, cause = tostring(ended.message)}) end
        end, nil
    end
end

-- awaited observes works once one of them reached an outcome or wait_ms passed.
local function awaited(works: {string}, wait_ms: integer): ({[string]: WorkAwait}?, Result)
    local who, unknown_caller = access.sessions_principal()
    if not who then return nil, transaction.failure("DENIED", tostring(unknown_caller)) end
    local db, open_error = database.open()
    if not db then return nil, transaction.failure("UNAVAILABLE", open_error or "thread database unavailable") end
    local result = work_queries.await(db, who, works, wait_ms, M.blocking())
    db:release()
    if not result.ok then return nil, result end
    local observations: {[string]: WorkAwait} = {}
    for _, work in ipairs((result.value :: work_queries.Awaited).works) do observations[work.work] = observed(work) end
    return observations, result
end

local function now_ms(): integer
    return math.floor(time.now():unix_nano() / 1000000)
end

local function timeout_of(request: Object): integer?
    if request.timeout_ms == nil then return protocol.DEFAULT_TIMEOUT_MS end
    local timeout = bounds.count(request.timeout_ms)
    if not timeout or timeout > protocol.MAX_TIMEOUT_MS then return nil end
    return timeout
end

-- waits answers what each named session waits for, to a caller that may read
-- sessions through the sessions contract. With review it names one session and
-- also answers the request waiting on its thread, as the approvals owner's
-- waiting does for a member of that thread, or why it may not.
function M.waits(raw_request: unknown): Reply
    if not security.can("contract.call", "list") then return fail("DENIED", "reading session waits requires reading sessions") end
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local sessions = bounds.array(request.sessions, session_store.MAX_SCAN)
    local banner = request.review == true
    if not sessions or bounds.fields(request, {"sessions", "review"}) or (banner and #sessions ~= 1) then
        return fail("INVALID", "waits reads a bounded list of sessions, or one with its review")
    end
    local review_fault: string? = nil
    if banner then
        local session = ref(sessions[1])
        if not session then return fail("INVALID", "sessions must be session refs") end
        local thread_id: string? = nil
        local read = replies.read(function(tx: sql.Transaction, who: Principal): Result
            local stored, stored_error = journal.session(tx, session, access.visible(who, session))
            if not stored then return records.missing(stored_error, "session") end
            thread_id = stored.thread_id
            return transaction.success(nil, false)
        end)
        if not thread_id then return replies.answer(read) end
        local denied = approval_requests.thread_access(funcs.new(), thread_id)
        if denied then banner, review_fault = false, denied.message end
    end
    return replies.answer(replies.read(function(tx: sql.Transaction, who: Principal): Result
        local found: Object = table.create(0, 1)
        local reviews: Object = table.create(0, 1)
        for _, raw in ipairs(sessions) do
            local session = ref(raw)
            if not session then return transaction.failure("INVALID_ARGUMENT", "sessions must be session refs") end
            local current, unread = session_store.describe(tx, access.visible(who, session), session, true, banner)
            if current then found[session], reviews[session] = current.wait, current.review
            elseif unread and unread.code ~= "NOT_FOUND" then return unread end
        end
        return transaction.success({waits = found, reviews = reviews, review_fault = review_fault}, false)
    end))
end

-- relayed_wait says whether a request for another bee's answer may block: a
-- bounded await or join that names refs.
local function relayed_wait(operation: string, request: Object): integer?
    local timeout = timeout_of(request)
    if not timeout or timeout == 0 then return nil end
    if operation == "await" then
        local subject = ref(request.subject)
        return subject and protocol.subject_kind(subject) and timeout or nil
    end
    local works = bounds.array(request.works, 64)
    if not works or #works < 1 then return nil end
    for _, raw in ipairs(works) do
        local work = ref(raw)
        if not work or work:sub(1, 3) ~= "bw:" then return nil end
    end
    return timeout
end

-- relayed waits for another bee to answer an await or join. The calling session
-- lives here, so its wait is recorded here while the call is with that bee.
function M.relayed(operation: string, request: Object, relay: () -> Reply): Reply
    local timeout = relayed_wait(operation, request)
    if not timeout then return relay() end
    local release, refused = M.blocking()(timeout)
    if refused then return replies.answer(refused, key(request.operation_key)) end
    return commits.holding(release, relay)
end

-- finish_removal completes a removal the session's close waited for.
function M.finish_removal(session: string): string?
    local stored, result = replies.describe(session)
    if not stored then return result.message or "closed session unavailable" end
    if not stored.removal_requested or stored.state ~= "closed" then return nil end
    return removal.complete(stored)
end

-- finish_closing closes a closing session once placement proves its agent
-- stopped: its unsettled work is cancelled and the session closes in one
-- transaction. Until then the session stays closing.
function M.finish_closing(session: string): string?
    local current, read = replies.describe(session)
    if not current then return read.message or "closing session unavailable" end
    if current.state ~= "closing" then return nil end
    local attempt = current.route.native_attempt_id
    local artifacts: {string} = {}
    if attempt then
        local stopped = cancellation.stop(current.route, attempt)
        if stopped.state == "pending" then return nil end
        if stopped.state ~= "stopped" then return stopped.evidence.summary end
        artifacts = stopped.evidence.artifacts
    elseif current.queued > 0 or current.execution_running then return nil end
    local closed = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local row, row_error = journal.session(tx, session, access.visible(who, session))
        if not row then return records.missing(row_error, "closing session") end
        local refused = attempt and work_store.drain(tx, who, row, attempt, artifacts, replies.derived) or nil
        return refused or session_store.transition(tx, who, session, "closed", replies.derived("close-final", session))
    end)
    if not closed.ok then return closed.message or "the session was not closed" end
    return M.finish_removal(session)
end

type Observed = {state: protocol.OperationState, awaits: string?}
-- operation_state reports one of the caller's operations. awaits names the
-- work whose settlement completes a pending one.
local function operation_state(subject: string): (Observed?, Result)
    local stored: work_queries.Operation? = nil
    local read = replies.read(function(tx: sql.Transaction, who: Principal): Result
        local refused: Result? = nil
        stored, refused = work_queries.operation(tx, who, "operation_ref", subject)
        return refused or transaction.success(nil, false)
    end)
    if not stored then return nil, read end
    local target = tostring(stored.target)
    local kept = stored.receipt or {}
    local receipt: protocol.OperationReceipt = stored.receipt :: protocol.OperationReceipt
    local observation: protocol.OperationAwait
    local awaits: string? = nil
    local function waiting(): protocol.OperationAwait
        return {subject_kind = "operation", subject = subject, cursor = "1", tag = "pending", reason = "timeout"}
    end
    if stored.operation == "work_cancel" then
        local work, refused = described(target)
        if not work then return nil, refused end
        local result, evidence = result_of(work), uncertainty_of(work)
        if result then
            local cancelled = result.outcome == "cancelled"
            observation = {subject_kind = "operation", subject = subject, cursor = "1", tag = "ready", result = {kind = "control",
                value = {effect = "cancel", state = cancelled and "stopped" or "already_terminal", work = target,
                    evidence = {summary = cancelled and "the work cancellation is settled" or "the work was already terminal", artifacts = result.artifacts}}}}
        elseif evidence then
            observation = {subject_kind = "operation", subject = subject, cursor = "1", tag = "uncertain", evidence = evidence}
        else observation, awaits = waiting(), target end
    elseif stored.operation == "session_transition" and (kept.state == "closing" or kept.state == "closed") then
        receipt = {operation = subject, subject = target, state = "requested", effect = "close"}
        local close_error = M.finish_closing(target)
        if close_error then return nil, transaction.failure("UNAVAILABLE", close_error) end
        local current, refused = replies.describe(target)
        if not current then return nil, refused end
        if current.state == "closed" then
            local closed: protocol.ControlResult = {effect = "close", state = "closed", session = target, cleanup = "complete"}
            observation = {subject_kind = "operation", subject = subject, cursor = "1", tag = "ready", result = {kind = "control", value = closed}}
        elseif current.activity == "blocked" or current.quiet then
            -- A quiet turn holds the close whatever it waits for.
            local blocker: protocol.Blocker = {kind = current.quiet and "stalled" or "recovery",
                message = "session work must settle before the session can close", subject = target, actions = {}}
            observation = {subject_kind = "operation", subject = subject, cursor = "1", tag = "blocked", blocker = blocker}
        else observation = waiting() end
    else
        if stored.operation == "session_create" then
            local current, refused = replies.describe(target)
            if not current then return nil, refused end
            receipt = {session = target, operation = subject, snapshot = replies.snapshot(current)}
        end
        observation = {subject_kind = "operation", subject = subject, cursor = "1", tag = "ready", result = {kind = "receipt", value = receipt}}
    end
    return {awaits = awaits, state = {operation = subject, operation_key = tostring(stored.operation_key), revision = 1, receipt = receipt,
        observation = observation}}, read
end

function M.get(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    if bounds.fields(request, {"session", "work", "operation"}) then return fail("INVALID", "get accepts one exact ref") end
    local session, work, operation = ref(request.session), ref(request.work), ref(request.operation)
    local named = 0
    for _ in pairs(request) do named = named + 1 end
    if named ~= 1 or not (session or work or operation) then return fail("INVALID", "get needs exactly one subject") end
    if session then
        local current, result = replies.describe(session)
        if not current then return replies.answer(result) end
        local value = replies.snapshot(current)
        -- The standing refusal and why the recorded profile is absent are both
        -- the person's next step.
        local standing, recorded = admission_refusal(current), value.admission_refusal
        value.admission_refusal = standing and recorded and standing .. " " .. recorded or standing or recorded
        return succeed({kind = "session", value = value})
    elseif work then
        local value, result = described(work)
        if not value then return replies.answer(result) end
        return succeed({kind = "work", value = {work = value.work, session = value.session, sender = value.sender, revision = value.revision,
            cancelling = value.cancelling and not value.result, phase = value.phase, uncertainty = uncertainty_of(value), result = result_of(value)}})
    end
    local state, result = operation_state(assert(operation))
    if not state then return replies.answer(result) end
    return succeed({kind = "operation", value = state.state})
end

-- blocked is why a queued work will not be delivered while it waits: the
-- session's driver takes no work, or its agent's last turn failed.
local function blocked(work: string): Reply?
    local waiting = described(work)
    local owner = waiting and waiting.phase == "queued" and replies.describe(waiting.session) or nil
    if not waiting or not owner then return nil end
    local undeliverable = owner.route.definition and catalog_service.delivery_refusal(owner.route.definition)
    if undeliverable then return fail("CONFLICT", undeliverable) end
    if owner.terminal_input ~= "held" or owner.state ~= "active" or owner.active_turn then return nil end
    return succeed({subject_kind = "work", subject = work, cursor = tostring(waiting.revision), tag = "blocked",
        blocker = {kind = "recovery", subject = waiting.session, actions = {},
            message = "the agent's last turn failed: " .. (owner.last_result and owner.last_result.summary or "no reason given"):sub(1, 1024)
                .. "\nThe message stays queued until the agent takes a prompt in its terminal or restarts"}})
end

-- await waits up to timeout_ms for the subject to settle and reports it;
-- reaching the timeout reports pending and cancels nothing.
function M.await(raw_request: unknown): Reply
    seam.call("bee.threads.sessions.await.invoked")
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local subject = ref(request.subject)
    local kind = subject and protocol.subject_kind(subject)
    if not subject or not kind or bounds.fields(request, {"subject", "timeout_ms"}) then return fail("INVALID", "await needs a work or operation ref") end
    local timeout = timeout_of(request)
    if not timeout then return fail("INVALID", "timeout_ms is outside its bound") end
    if kind == "work" then
        local stopped = blocked(subject)
        if stopped then return stopped end
        local observations, result = awaited({subject}, timeout)
        return observations and succeed(observations[subject]) or replies.answer(result)
    end
    local state, result = operation_state(subject)
    if state and state.awaits and timeout > 0 then
        local observations, waited = awaited({state.awaits}, timeout)
        if not observations then return replies.answer(waited) end
        state, result = operation_state(subject)
    end
    return state and succeed(state.state.observation) or replies.answer(result)
end

function M.join(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    if not operation_key or bounds.fields(request, {"works", "policy", "quorum", "timeout_ms", "operation_key"}) then
        return fail("INVALID", "join requires works and operation_key", operation_key)
    end
    local raw_works = bounds.array(request.works, 64)
    if not raw_works or #raw_works < 1 then return fail("INVALID", "works must hold 1 to 64 work refs", operation_key) end
    local policy = request.policy == nil and "all_success" or request.policy
    if policy ~= "all_success" and policy ~= "all_settled" and policy ~= "first_success" and policy ~= "quorum" then
        return fail("INVALID", "join policy is invalid", operation_key)
    end
    local quorum: integer? = nil
    if policy == "quorum" then
        quorum = bounds.count(request.quorum)
        if not quorum or quorum < 1 or quorum > #raw_works then return fail("INVALID", "quorum must be from 1 to the number of works", operation_key) end
    elseif request.quorum ~= nil then
        return fail("INVALID", "quorum is only valid with the quorum policy", operation_key)
    end
    local timeout = timeout_of(request)
    if not timeout then return fail("INVALID", "timeout_ms is outside its bound", operation_key) end
    local deadline_at = now_ms() + timeout
    local who, unknown_caller = replies.principal(operation_key)
    if not who then return assert(unknown_caller) end
    local works: {string} = {}
    local seen: {[string]: boolean} = {}
    local node: string? = nil
    for index, raw in ipairs(raw_works) do
        local work = ref(raw)
        if not work then return fail("INVALID", "works must be distinct work refs", operation_key) end
        if work:sub(1, 3) ~= "bw:" or seen[work] then return fail("INVALID", "works must be distinct work refs", operation_key) end
        local work_node, work_workspace = work:match("^bw:([^:]+):([^:]+):")
        if not work_node or work_workspace ~= who.workspace or (node and work_node ~= node) then
            return fail("INVALID", "works must belong to this workspace and node", operation_key)
        end
        node = work_node
        seen[work] = true
        works[index] = work
    end
    local digest = assert(hash.sha256("bee.sessions.join\n" .. operation_key .. "\n" .. table.concat(works, "\n")))
    local joined_ref = "bj:" .. (node or "node") .. ":" .. who.workspace .. ":" .. digest:sub(1, 32)
    -- decide applies the policy to the current child observations; pending
    -- means the policy needs a child that has not settled yet.
    local function decide(children: {WorkAwait}): Object
        local successful: {string} = {}
        local values: {unknown} = {}
        local pending = false
        local blocked: protocol.Blocker? = nil
        local uncertain: protocol.Evidence? = nil
        for index, tagged in ipairs(children) do
            if tagged.tag == "pending" then pending = true
            elseif tagged.tag == "blocked" then blocked = tagged.blocker
            elseif tagged.tag == "uncertain" then uncertain = tagged.evidence
            elseif tagged.result.outcome == "succeeded" then
                successful[#successful + 1] = works[index]
                values[#values + 1] = tagged.result.value
            end
        end
        local base: Object = {subject_kind = "join", subject = joined_ref, cursor = "1", children = children}
        if uncertain then base.tag = "uncertain"; base.evidence = uncertain
        elseif blocked then base.tag = "blocked"; base.blocker = blocked
        elseif policy == "first_success" and #successful > 0 then
            base.tag = "ready"; base.result = {succeeded = true, winners = successful, values = values}
        elseif policy == "quorum" and #successful >= (quorum) then
            base.tag = "ready"; base.result = {succeeded = true, winners = successful, values = values}
        elseif pending then
            base.tag = "pending"; base.reason = "timeout"
        else
            local all_success = #successful == #works
            local succeeded = policy == "all_settled" or policy == "all_success" and all_success
                or policy == "first_success" and #successful > 0 or policy == "quorum" and #successful >= (quorum)
            base.tag = "ready"
            local result: Object = {succeeded = succeeded, winners = successful}
            if succeeded then result.values = values end
            base.result = result
        end
        return base
    end
    local children: {WorkAwait} = {}
    local observations, observed_now = awaited(works, 0)
    if not observations then return replies.answer(observed_now, operation_key) end
    for index, work in ipairs(works) do children[index] = observations[work] end
    local decided = decide(children)
    while decided.tag == "pending" do
        local remaining = deadline_at - now_ms()
        if remaining <= 0 then break end
        local waiting: {string} = {}
        for index, observation in ipairs(children) do
            if observation.tag == "pending" then waiting[#waiting + 1] = works[index] end
        end
        local changed, waited = awaited(waiting, remaining)
        if not changed then return replies.answer(waited, operation_key) end
        for index, work in ipairs(works) do
            local observation = changed[work]
            if observation then children[index] = observation end
        end
        decided = decide(children)
    end
    return succeed(decided)
end

function M.history(raw_request: unknown): Reply
    local input, refused = request_input(raw_request)
    if not input then return assert(refused) end
    local session = ref(input.session)
    local cursor, limit = input.cursor == nil and 0 or bounds.count(input.cursor), input.limit == nil and work_queries.MAX_HISTORY or bounds.count(input.limit)
    if not session or not cursor or not limit or limit < 1 or limit > work_queries.MAX_HISTORY or bounds.fields(input, {"session", "cursor", "limit"}) then
        return fail("INVALID", "history requires a session")
    end
    return replies.answer(replies.read(function(tx: sql.Transaction, who: Principal): Result
        local page, stopped = work_queries.history(tx, who, session, cursor, limit)
        return stopped or transaction.success(page, false)
    end))
end

return M

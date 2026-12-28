-- MIT. Session creation, attachment, observation, transitions and removal,
-- each inside the transaction of its owner operation.
local sql = require("sql")
local access = require("access")
local bounds = require("bounds")
local journal = require("journal")
local transaction = require("transaction")
local reader = require("reader")
local titles = require("titles")
local records = require("records")
local approvals = require("approvals")
local M = {}
type Result = transaction.Result
type Row = {[string]: unknown}
type Principal = access.Principal
type Session = journal.Session
type Route = journal.Route
type ActiveTurn = {turn: string, claim: string, work: string, owner_epoch: integer, phase: string, last_progress_at_ms: integer?, attempt_id: string?}
type Consumption = {provider_steps: integer, tool_calls: integer, tokens: integer, wall_time_ms: integer}
type LastResult = {work: string, outcome: string, summary: string, at: string}
type Quiet = {kind: "quiet", turn: string, last_progress_at_ms: integer, quiet_period_ms: integer, quiet_for_ms: integer}
-- Wait is what a session waits for: the person's answer to a request it asked,
-- or a bounded await or join in flight.
type Wait = "person" | "reply"
type Review = {approval_id: string, title: string}
type Description = {session: string, thread_ref: string, thread_shared: boolean, workspace: string, removal_requested: boolean,
    removal_history: boolean, active_turn: ActiveTurn?, last_result: LastResult?, title: string, name: string?, state: string, route: Route,
    revision: integer, created_at: string, updated_at: string, queued: integer, active: integer, execution_running: boolean,
    terminal_input: journal.TerminalInput?, settled: integer, uncertain: integer, recovery_blocked: integer,
    activity: "idle" | "working" | "blocked" | "stalled", activity_evidence: Quiet?, quiet: Quiet?, wait: Wait?, review: Review?, budget_consumption: Consumption, head_sequence: integer}
type Creation = {thread_id: string, title: string, route: Row, operation_key: string}
type Page = {items: {string}, next: string?}
local failure = records.failure
local storage = transaction.statement_failure
M.MAX_SCAN = 64
local QUIET_PERIOD_MS = 60000

-- UNCARRIED names the route fields a session refuses, with what each refusal says.
local UNCARRIED: {[string]: string} = {budgets = "sessions carry no budgets; remove route.budgets",
    supervision = "sessions carry no stall supervision; remove route.supervision"}

local function uncarried(route: Row): Result?
    for name, says in pairs(UNCARRIED) do
        if route[name] ~= nil then return failure("INVALID_ARGUMENT", says) end
    end
    return nil
end

-- create binds a session to an open thread of its workspace in which the
-- principal takes part. A hook-delivered session answers its CLI's hooks in
-- the shape that CLI's driver declares, so it names that driver.
function M.create(tx: sql.Transaction, who: Principal, input: Creation): Result
    local workspace = who.workspace
    local refused_route = uncarried(input.route)
    if refused_route then return refused_route end
    if input.route.delivery == "hook" and not records.text(input.route.provider, 256) then
        return failure("INVALID_ARGUMENT", "a hook-delivered session names its driver in route.provider")
    end
    local admitted_json, route_error = records.encode(input.route)
    if not admitted_json then return failure("INVALID_ARGUMENT", route_error or "session route is invalid") end
    local route_digest = records.digest(admitted_json)
    local op, stop = records.begin(tx, who, workspace, "session_create", input.operation_key,
        {title = input.title, route_digest = route_digest, thread_id = input.thread_id})
    if not op then return assert(stop) end
    local session_ref = records.qualified("bs", op.node, workspace, records.allocate_id())
    local route: Row = {}
    for name, value in pairs(input.route) do route[name] = value end
    route.session_ref, route.thread_id, route.owner_id = session_ref, input.thread_id, who.id
    route.workspace_id, route.action_id = workspace, session_ref
    local route_json, stored_error = records.encode(route)
    if not route_json then return failure("INVALID_ARGUMENT", stored_error or "session route is invalid") end
    local head, head_error = journal.interactive_thread(tx, input.thread_id)
    if head_error then return storage(head_error) end
    if not head or head.workspace_id ~= workspace then return failure("DENIED", "interactive session requires its workspace thread") end
    local member, member_error = reader.member(tx, input.thread_id, who.id)
    if not member_error and (not member or not member.active) then
        local stable, alias_error = reader.app_live_stable(tx, who.id)
        member_error = alias_error
        if stable then member, member_error = reader.app_family_member(tx, input.thread_id, stable) end
    end
    if member_error then return storage(member_error) end
    if not member or not member.active or not access.submits(member.role) then
        return failure("DENIED", "interactive session requires active participant membership in its workspace thread")
    end
    local write_error = transaction.insert_member(tx, input.thread_id, session_ref, "participant", 1)
        or journal.insert_session(tx, session_ref, input.thread_id, workspace, who.id, input.title, op.now, route_json)
    if write_error then return storage(write_error) end
    local session, session_error = journal.session(tx, session_ref, workspace)
    if not session then return records.missing(session_error, "created session") end
    local _, sequence, refused = records.append(tx, session, op, "session.created", session_ref, 1, {title = input.title, route_digest = route_digest})
    if refused then return refused end
    return records.finish(tx, op, session_ref, {session = session_ref, operation = op.ref, state = "active", revision = 1, committed_at = op.now, sequence = sequence})
end

local ATTACH_RESERVED: {[string]: boolean} = {session_ref = true, thread_id = true, owner_id = true, workspace_id = true,
    action_id = true, delivery = true, native_attempt_id = true, origin_request_id = true, operation_key = true,
    prompt_attempt_id = true, prompt_epoch = true, prompt_state = true}
-- attach gives a session its next native attempt. The attempt's admission
-- replaces the route's admitted facts; the session's own identity and delivery
-- stay as created. An attempt keeps the admission of its first attachment.
function M.attach(tx: sql.Transaction, who: Principal, session_ref: string, attempt: string, admitted: Row, key: string): Result
    local refused_route = uncarried(admitted)
    if refused_route then return refused_route end
    for name in pairs(admitted) do
        if ATTACH_RESERVED[name] then return failure("INVALID_ARGUMENT", "admission cannot replace route." .. tostring(name)) end
    end
    local session, session_error = journal.session(tx, session_ref, access.visible(who, session_ref))
    if session_error then return storage(session_error) end
    if not session or session.owner_actor ~= who.id then return failure("DENIED", "interactive attachment belongs to its admitted owner") end
    local op, stop = records.begin(tx, who, session.workspace_id, "session_attach", key, {session = session_ref, attempt_id = attempt})
    if not op then return assert(stop) end
    local route = records.object(records.decode_json(session.route_json))
    if not route then return failure("INTERNAL", "session route is corrupt") end
    if route.delivery ~= "hook" then return failure("CONFLICT", "only interactive sessions attach a native window") end
    if session.state ~= "active" and session.state ~= "suspended" then return failure("CONFLICT", "sealed sessions cannot attach a window") end
    for name, value in pairs(admitted) do route[name] = value end
    route.native_attempt_id = attempt
    local route_json, encode_error = records.encode(route)
    if not route_json then return failure("INTERNAL", encode_error or "encode attached route") end
    local _, _, refused = records.append(tx, session, op, "session.attached", session_ref, session.revision + 1, {attempt_id = attempt})
    if refused then return refused end
    local update_error = journal.attach_session(tx, route_json, op.now, session_ref)
        or journal.delete_waits(tx, session_ref)
    if update_error then return storage(update_error) end
    return records.finish(tx, op, session_ref, {session = session_ref, operation = op.ref, attempt_id = attempt})
end

-- The prompt fact of a session is what its current attempt's agent last showed
-- at its prompt: ready for a message, waiting for the person on a screen of its
-- own, busy, or typed: Bee typed a message and the agent has reported nothing
-- since.
type PromptState = "ready" | "waiting" | "busy" | "typed"

-- prompt_of is the prompt fact the attempt reported to this Sessions owner.
function M.prompt_of(tx: sql.Transaction, route: journal.Route, attempt: string): (string?, Result?)
    if route.prompt_attempt_id ~= attempt then return nil, nil end
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return nil, stopped end
    if route.prompt_epoch ~= epoch then return nil, nil end
    return route.prompt_state, nil
end

local function write_prompt(tx: sql.Transaction, session: Session, attempt: string, state: PromptState): Result
    local route = records.object(records.decode_json(session.route_json))
    if not route then return failure("INTERNAL", "session route is corrupt") end
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return assert(stopped) end
    route.prompt_attempt_id, route.prompt_epoch, route.prompt_state = attempt, epoch, state
    local route_json, encode_error = records.encode(route)
    if not route_json then return failure("INTERNAL", encode_error or "encode session route") end
    local update_error = journal.store_prompt(tx, route_json, session.session_ref)
    if update_error then return storage(update_error) end
    return transaction.success(nil, false)
end

-- prompt_typed records that Bee types a message into the attempt's terminal.
function M.prompt_typed(tx: sql.Transaction, session: Session, attempt: string): Result
    return write_prompt(tx, session, attempt, "typed")
end

-- report_prompt records what the attempt's agent reports about its prompt and
-- answers whether a waiting message may be typed. A standing report is a
-- state that holds until the next one: it writes only what changes, and a
-- ready one counts after Bee typed only once the agent reported something else,
-- as the agent still reads ready for a moment after the message is entered. A
-- session start is a new proof by itself.
function M.report_prompt(tx: sql.Transaction, session: Session, attempt: string, fact: "ready" | "waiting" | "busy", standing: boolean): (boolean?, Result?)
    local route, route_error = journal.route(session)
    if not route then return nil, failure("INTERNAL", route_error or "session route is corrupt") end
    if route.native_attempt_id ~= attempt then return nil, failure("STALE", "prompt report of an earlier native attachment") end
    local prior, stopped = M.prompt_of(tx, route, attempt)
    if stopped then return nil, stopped end
    if standing and fact == "ready" and prior == "typed" then return false, nil end
    if fact == prior or (fact == "busy" and not prior) then return fact == "ready" and not standing, nil end
    local written = write_prompt(tx, session, attempt, fact)
    if not written.ok then return nil, written end
    return fact == "ready", nil
end

function M.consumption(tx: sql.Transaction, session: string): (Consumption?, Result?)
    local row, err = journal.consumption(tx, session)
    local started, steps = records.integer(row and row.budget_started_at_ms), records.integer(row and row.provider_steps)
    local tools, tokens = records.integer(row and row.tool_calls), records.integer(row and row.tokens)
    if not started or not steps or not tools or not tokens then return nil, storage(err or "session consumption is corrupt") end
    return {provider_steps = steps, tool_calls = tools, tokens = tokens, wall_time_ms = started > 0 and math.max(0, records.now_ms() - started) or 0}, nil
end

-- shown_title is the session's explicit name, or else its automatic title:
-- the title it opened with and the first nonblank line of the first prompt its owner or its own window sent.
function M.shown_title(tx: sql.Transaction, session: Session): (string?, Result?)
    if session.name then return session.name, nil end
    local opened = titles.clean(tostring(session.title))
    local first, first_error = journal.first_work(tx, session.session_ref, session.owner_actor)
    if first_error then return nil, storage(first_error) end
    if not first then return opened, nil end
    local decoded, decode_error = records.decode_json(tostring(first.input_json or ""))
    if decode_error then return nil, failure("INTERNAL", "first session work is corrupt") end
    local input = records.object(decoded)
    local prompt = type(decoded) == "string" and decoded or input and records.text(input.text, 16384)
    local line = nil
    for candidate in (prompt or ""):gmatch("[^\r\n]+") do
        local plain = candidate:gsub("%c", " "):match("^%s*(.-)%s*$")
        if plain ~= "" then line = plain:sub(1, 160); break end
    end
    return titles.join({opened, line}), nil
end

-- linked_approvals are the requests the turn's own permission exchange asked,
-- which the turn keeps in its checkpoint.
local function linked_approvals(checkpoint: Row?): {[string]: boolean}
    local linked: {[string]: boolean} = {}
    local kept = checkpoint and bounds.object(checkpoint.permission_checkpoint)
    for _, raw in ipairs(kept and bounds.array(kept.permissions, 64) or {}) do
        local asked = bounds.object(raw)
        local id = asked and bounds.id(asked.approval_id)
        if id then linked[id] = true end
    end
    return linked
end

-- describe reads one session of a workspace, or of any when none is named.
-- With reasons it says what the session waits for, and with banner the request
-- waiting on its thread, which the caller has checked it may see. A quiet turn is stalled
-- unless a live wait of the turn or a request its own exchange asked explains
-- it; quiet carries the silence either way.
function M.describe(tx: sql.Transaction, workspace: string?, session_ref: string, reasons: boolean?, banner: boolean?): (Description?, Result?)
    local session, query_error = journal.session(tx, session_ref, workspace)
    if not session then return nil, records.missing(query_error, "session") end
    local rows, count_error = journal.work_counts(tx, session_ref)
    if not rows then return nil, storage(count_error or "count session work") end
    local counts = {queued = 0, reserved = 0, accepted = 0, settled = 0}
    local uncertain = 0
    for _, row in ipairs(rows) do
        local count = records.integer(row.count) or 0
        if row.phase == "queued" then counts.queued = count elseif row.phase == "reserved" then counts.reserved = count
        elseif row.phase == "accepted" then counts.accepted = count else counts.settled = count end
        if row.phase ~= "settled" then uncertain = uncertain + (records.integer(row.uncertain) or 0) end
    end
    local head, head_error = journal.head(tx, session.thread_id)
    local head_sequence = head and records.integer(head.head_sequence)
    if not head_sequence then return nil, storage(head_error or "session journal head is missing") end
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return nil, stopped end
    local recovery_row, recovery_error = journal.unreconciled_turns(tx, session_ref, epoch)
    local recovery_blocked = recovery_row and records.integer(recovery_row.count)
    if not recovery_blocked then return nil, storage(recovery_error or "read unreconciled turns") end
    local route, route_error = journal.route(session)
    if not route then return nil, failure("INTERNAL", route_error or "session route is corrupt") end
    local last_rows, last_error = journal.last_result(tx, session_ref)
    if not last_rows then return nil, storage(last_error or "read last session result") end
    local last_result: LastResult? = nil
    local last = last_rows[1]
    if last then
        local result = records.object(records.decode_json(tostring(last.result_json or "")))
        if not result then return nil, failure("INTERNAL", "last session result is corrupt") end
        local value, fault = records.object(result.value), records.object(result.error)
        local summary = value and records.text(value.text, 65536) or fault and records.text(fault.message, 16384) or tostring(result.state)
        last_result = {work = tostring(last.work_ref), outcome = tostring(result.state), summary = summary:sub(1, 4096), at = tostring(last.created_at)}
    end
    local title, title_failure = M.shown_title(tx, session)
    if not title then return nil, title_failure end
    local turn, turn_error = journal.active_turn(tx, session_ref)
    if turn_error then return nil, storage(turn_error) end
    local terminal_input: journal.TerminalInput? = nil
    if route.native_attempt_id then
        local proven, input_error = journal.terminal_input(tx, session_ref, route.native_attempt_id)
        if not proven then return nil, storage(input_error or "read attempt turns") end
        terminal_input = proven
    end
    local activity: "idle" | "working" | "blocked" | "stalled" = "idle"
    -- A queued message is no work of the agent until a turn takes it.
    if counts.reserved + counts.accepted > 0 then activity = "working" end
    if uncertain > 0 or recovery_blocked > 0 or (terminal_input == "held" and session.state == "active" and not turn) then activity = "blocked" end
    local checkpoint, checkpoint_error = journal.checkpoint(turn and turn.checkpoint_json)
    if checkpoint_error then return nil, failure("INTERNAL", checkpoint_error) end
    local silence: Quiet? = nil
    if activity == "working" and turn and turn.phase == "accepted" and turn.owner_epoch == epoch then
        local progress = turn.last_progress_at_ms
        local quiet_for = progress and math.max(0, records.now_ms() - progress)
        if not progress or progress < 1 or not quiet_for then activity = "blocked"
        elseif quiet_for >= QUIET_PERIOD_MS then
            silence = {kind = "quiet", turn = turn.turn_ref, last_progress_at_ms = progress, quiet_period_ms = QUIET_PERIOD_MS, quiet_for_ms = quiet_for}
        end
    end
    local wait: Wait? = nil
    local review: Review? = nil
    local explained = false
    local judged = activity ~= "blocked" and session.state ~= "closed" and (reasons or silence ~= nil)
    if judged or banner then
        -- One read of the approvals answers both the banner and the wait.
        local rows, pending_error = approvals.session_pending(tx, session_ref, session.owner_actor, banner and session.thread_id or nil, records.now_ms())
        if not rows then return nil, storage(pending_error or "read session approvals") end
        local linked = linked_approvals(checkpoint)
        for _, raw in ipairs(rows) do
            local item = bounds.object(raw)
            local id = item and bounds.id(item.approval_id)
            if item and id then
                if not review and records.integer(item.on_thread) == 1 then review = {approval_id = id, title = approvals.review_title(item)} end
                -- A request of an earlier attempt is not one the running agent waits on.
                local attempt = bounds.id(item.attempt_id)
                if judged and records.integer(item.asked) == 1
                    and (not attempt or not route.native_attempt_id or attempt == route.native_attempt_id) then
                    wait = "person"
                    if linked[id] then explained = true end
                end
            end
        end
    end
    if judged then
        -- The agent's own report of a screen only the person answers.
        if route.native_attempt_id and session.state == "active" then
            local prompt, unread = M.prompt_of(tx, route, route.native_attempt_id)
            if unread then return nil, unread end
            if prompt == "waiting" then wait, explained = "person", true end
        end
        local live, live_error = journal.live_waits(tx, session_ref, turn and turn.turn_ref, epoch, records.now_ms())
        local count = live and records.integer(live.count)
        if not count then return nil, storage(live_error or "read session waits") end
        if count > 0 then
            explained = true
            wait = wait or "reply"
        end
    end
    local evidence: Quiet? = nil
    if silence and not explained then activity, evidence = "stalled", silence end
    local used, usage_failure = M.consumption(tx, session_ref)
    if not used then return nil, usage_failure end
    local removal, removal_history, removal_error = journal.removal_requested(tx, session_ref)
    if removal == nil then return nil, storage(removal_error or "read session removal") end
    local shared, shared_error = journal.thread_shared(tx, session.thread_id, session_ref)
    if shared == nil then return nil, storage(shared_error or "read thread sharing") end
    return {session = session.session_ref, thread_ref = session.thread_id, thread_shared = shared, workspace = session.workspace_id,
        removal_requested = removal, removal_history = removal_history == true,
        active_turn = turn and {turn = turn.turn_ref, claim = turn.claim_token, work = turn.work_ref, owner_epoch = turn.owner_epoch,
            phase = turn.phase, last_progress_at_ms = turn.last_progress_at_ms, attempt_id = checkpoint and bounds.id(checkpoint.attempt_id)} or nil,
        last_result = last_result, title = title, name = session.name, state = session.state, route = route,
        revision = session.revision, created_at = session.created_at, updated_at = session.updated_at,
        queued = counts.queued, active = counts.reserved + counts.accepted, settled = counts.settled, uncertain = uncertain,
        execution_running = counts.accepted > 0 and recovery_blocked == 0, recovery_blocked = recovery_blocked, terminal_input = terminal_input,
        activity = activity, activity_evidence = evidence, quiet = silence, wait = reasons and wait or nil, review = review, budget_consumption = used, head_sequence = head_sequence}, nil
end

-- begin_wait records that the calling session is in a bounded await or join
-- until end_wait. A caller that is no session records nothing.
function M.begin_wait(tx: sql.Transaction, who: Principal, timeout_ms: integer): Result
    local session, session_error = journal.session(tx, who.id, nil)
    if session_error then return storage(session_error) end
    if not session then return transaction.success({}, false) end
    local epoch, stopped = records.current_epoch(tx)
    if not epoch then return assert(stopped) end
    local turn, turn_error = journal.active_turn(tx, session.session_ref)
    if turn_error then return storage(turn_error) end
    local wait_id = records.allocate_id()
    local now = records.now_ms()
    local write_error = journal.delete_dead_waits(tx, session.session_ref, epoch, now)
        or journal.insert_wait(tx, wait_id, session.session_ref, turn and turn.turn_ref, epoch, now + timeout_ms)
    if write_error then return storage(write_error) end
    return transaction.success({wait = wait_id}, false)
end

-- end_wait ends a recorded wait. A wait that ends is no progress of its turn,
-- and one already ended changes nothing.
function M.end_wait(tx: sql.Transaction, wait_id: string): Result
    local write_error = journal.delete_wait(tx, wait_id)
    if write_error then return storage(write_error) end
    return transaction.success({}, false)
end

-- scan pages the sessions of the principal's workspace and of those a host
-- grant lets it list, or of one of them.
function M.scan(tx: sql.Transaction, who: Principal, selected: string?, cursor: string?, limit: integer): (Page?, Result?)
    local function listed(home: string): boolean return home == who.workspace or access.may_list_workspace(home) end
    if selected and not listed(selected) then return nil, failure("DENIED", "workspace visibility requires a host grant") end
    local homes, homes_error = journal.workspaces(tx)
    if not homes then return nil, storage(homes_error or "read session workspaces") end
    local scanned: {string} = {}
    for _, row in ipairs(homes) do
        local home = tostring(row.workspace_id)
        if (selected == nil or home == selected) and listed(home) then scanned[#scanned + 1] = home end
    end
    if #scanned == 0 then return {items = {}}, nil end
    local rows, query_error = journal.scan_sessions(tx, scanned, cursor, limit + 1)
    if not rows then return nil, storage(query_error or "scan sessions") end
    local items: {string} = {}
    for index = 1, math.min(#rows, limit) do items[index] = tostring(rows[index].session_ref) end
    return {items = items, next = #rows > limit and items[#items] or nil}, nil
end

-- settle_exited settles only the turn whose checkpoint names the attempt that
-- exited: that attempt can end while a different attachment is active.
local function settle_exited(tx: sql.Transaction, session: Session, op: records.Operation, attempt: string): Result?
    local turn, turn_error = journal.active_turn(tx, session.session_ref)
    if turn_error then return storage(turn_error) end
    if not turn or turn.phase ~= "accepted" then return nil end
    local checkpoint, checkpoint_error = journal.checkpoint(turn.checkpoint_json)
    if checkpoint_error then return failure("INTERNAL", checkpoint_error) end
    if not checkpoint or checkpoint.attempt_id ~= attempt then return nil end
    local work, work_error = journal.work(tx, turn.work_ref, session.workspace_id)
    if not work then return records.missing(work_error, "accepted work") end
    local summary = "interactive process exited without a proven Work result"
    local evidence = {summary = summary, artifacts = {"placement attempt " .. attempt}}
    local evidence_json = records.encode(evidence)
    local result_json = records.encode({state = "failed", error = {code = "AGENT_EXITED", message = summary}, artifacts = evidence.artifacts})
    if not evidence_json or not result_json then return failure("INTERNAL", "encode exited turn evidence") end
    local record_id, _, refused = records.append(tx, session, op, "work.uncertain", work.work_ref, work.revision + 1, evidence)
    if not record_id then return refused end
    local update_error = journal.settle_turn(tx, record_id, turn.turn_ref, turn.owner_epoch)
        or journal.mark_uncertain(tx, evidence_json, work.work_ref)
        or journal.settle_work(tx, work.revision + 1, result_json, work.work_ref)
    return update_error and storage(update_error) or nil
end

local ALLOWED: {[string]: {[string]: boolean}} = {active = {suspended = true, closing = true, closed = true},
    suspended = {active = true, closing = true, closed = true}, closing = {closed = true}, closed = {}}
type Transition = {expected_revision: integer?, exited_attempt: string?}
-- transition moves a session through its lifecycle. An exited attempt settles
-- the turn it left and suspends the session only while it is the attached one.
function M.transition(tx: sql.Transaction, who: Principal, session_ref: string, target: string, key: string, options: Transition?): Result
    local exited = options and options.exited_attempt
    local expected = options and options.expected_revision
    local workspace = access.reach(who, session_ref, "close") or exited and access.reach(who, session_ref, "cancel") or nil
    if not workspace then return failure("DENIED", "session control requires a host workspace grant") end
    local op, stop = records.begin(tx, who, workspace, "session_transition", key,
        {session = session_ref, state = target, exited_attempt = exited, expected_revision = expected})
    if not op then return assert(stop) end
    local session, query_error = journal.session(tx, session_ref, access.visible(who, session_ref))
    if not session then return records.missing(query_error, "session") end
    if expected and expected ~= session.revision then return failure("CONFLICT", "session revision changed") end
    if exited then
        local route, route_error = journal.route(session)
        if not route then return failure("INTERNAL", route_error or "session route is corrupt") end
        if route.delivery ~= "hook" then return failure("CONFLICT", "exit requires a window session") end
        if route.native_attempt_id ~= exited or session.state == "closing" or session.state == "closed" then target = session.state end
    elseif session.state == "closed" then return failure("CONFLICT", "closed sessions cannot change lifecycle") end
    if target ~= session.state and not (ALLOWED[session.state] or {})[target] then return failure("CONFLICT", "session lifecycle transition is not allowed") end
    if target == "closed" and not exited then
        local unsettled, count_error = journal.unsettled_works(tx, session_ref)
        if not unsettled then return storage(count_error or "read unsettled work") end
        if #unsettled > 0 then return failure("BLOCKED", "session has unsettled work") end
    end
    if exited then
        local refused = settle_exited(tx, session, op, exited)
        if refused then return refused end
        local route = records.object(records.decode_json(session.route_json))
        if route and route.native_attempt_id == exited then
            local waits_error = journal.delete_waits(tx, session_ref)
            if waits_error then return storage(waits_error) end
        end
    end
    local revision, sequence = session.revision, nil
    if target ~= session.state then
        revision = revision + 1
        local update_error = journal.transition_session(tx, target, revision, op.now, session_ref, session.revision)
        if update_error then return storage(update_error) end
        local _, appended, refused = records.append(tx, session, op, "session.state_changed", session_ref, revision, {from = session.state, to = target})
        if refused then return refused end
        sequence = appended
        if target == "closed" then
            local interval_error = journal.end_intervals(tx, session_ref, appended)
                or journal.delete_waits(tx, session_ref)
            if interval_error then return storage(interval_error) end
        end
    end
    return records.finish(tx, op, session_ref, {session = session_ref, operation = op.ref, state = target, revision = revision, committed_at = op.now, sequence = sequence})
end

-- leave_thread ends a removed session's membership in the thread it keeps.
local function leave_thread(tx: sql.Transaction, thread_id: string, session_ref: string): string?
    local member, member_error = reader.member(tx, thread_id, session_ref)
    if member_error then return member_error end
    if not member or not member.active then return nil end
    local head, head_error = reader.head(tx, thread_id)
    if head_error or not head then return head_error or "session thread head is missing" end
    local revision = head.revision + 1
    return transaction.set_member(tx, thread_id, session_ref, member.role, revision, false)
        or transaction.set_revision(tx, thread_id, revision, head.state)
end

local function removable(tx: sql.Transaction, who: Principal, session_ref: string, key: string, arguments: Row): (records.Operation?, Session?, boolean, Result?)
    local workspace = access.reach(who, session_ref, "remove")
    if not workspace then return nil, nil, false, failure("DENIED", "session removal requires a host workspace grant") end
    local op, stop = records.begin(tx, who, workspace, "session_remove", key, arguments)
    if not op then return nil, nil, false, stop end
    local session, query_error = journal.session(tx, session_ref, access.visible(who, session_ref))
    if not session then return nil, nil, false, records.missing(query_error, "session") end
    local shared, shared_error = journal.thread_shared(tx, session.thread_id, session_ref)
    if shared == nil then return nil, nil, false, storage(shared_error or "read thread sharing") end
    return op, session, shared, nil
end

-- request_removal records a request to remove a session; the request stays as
-- its receipt. With history it asks to remove the session's thread too, which
-- only a thread no one else takes part in allows.
function M.request_removal(tx: sql.Transaction, who: Principal, session_ref: string, history: boolean, key: string): Result
    local op, session, shared, stop = removable(tx, who, session_ref, key, {session = session_ref, delete = false, history = history or nil})
    if not op or not session then return assert(stop) end
    if history and shared then
        return failure("CONFLICT", "the session's thread is shared with other sessions, apps or peers; its history stays, so remove the session without it")
    end
    return records.finish(tx, op, session_ref, {session = session_ref, operation = op.ref, state = "removing", committed_at = op.now, history = history or nil})
end

-- delete removes the rows the journal keeps only for a closed session whose
-- removal was requested. Its thread goes too when a request asked for the
-- history and the thread is still the session's alone; otherwise the thread
-- records that the session was removed and the session leaves it.
function M.delete(tx: sql.Transaction, who: Principal, session_ref: string, key: string): Result
    local op, session, shared, stop = removable(tx, who, session_ref, key, {session = session_ref, delete = true})
    if not op or not session then return assert(stop) end
    if session.state ~= "closed" then return failure("CONFLICT", "only a closed session is deleted") end
    local requested, history, requested_error = journal.removal_requested(tx, session_ref)
    if requested == nil then return storage(requested_error or "read session removal") end
    if not requested then return failure("CONFLICT", "session removal was not requested") end
    local receipt: Row = {session = session_ref, operation = op.ref, state = "removed", history = "removed", committed_at = op.now}
    local remove_error: string?
    if history and not shared then
        remove_error = journal.remove_session(tx, session_ref) or journal.remove_thread(tx, session.thread_id)
    else
        local _, sequence, refused = records.append(tx, session, op, "session.removed", session_ref, session.revision + 1, {})
        if refused then return refused end
        receipt.history, receipt.sequence = "kept", sequence
        remove_error = leave_thread(tx, session.thread_id, session_ref) or journal.remove_session(tx, session_ref)
    end
    if remove_error then return storage(remove_error) end
    return records.finish(tx, op, session_ref, receipt)
end

-- rename gives the session an explicit name, which its title shows from then
-- on; no name returns it to its automatic title.
function M.rename(tx: sql.Transaction, who: Principal, session_ref: string, name: string?, key: string): Result
    if name and not records.text(name, 128) then return failure("INVALID_ARGUMENT", "a name is 1 to 128 bytes of text without control characters") end
    local workspace = access.reach(who, session_ref, "rename")
    if not workspace then return failure("DENIED", "session rename requires a host workspace grant") end
    local op, stop = records.begin(tx, who, workspace, "session_rename", key, {session = session_ref, name = name})
    if not op then return assert(stop) end
    local session, query_error = journal.session(tx, session_ref, access.visible(who, session_ref))
    if not session then return records.missing(query_error, "session") end
    local revision = session.revision + 1
    local _, sequence, refused = records.append(tx, session, op, "session.renamed", session_ref, revision, {name = name})
    if refused then return refused end
    local rename_error = journal.rename_session(tx, name, revision, op.now, session_ref)
    if rename_error then return storage(rename_error) end
    session.name = name
    local title, title_failure = M.shown_title(tx, session)
    if not title then return assert(title_failure) end
    return records.finish(tx, op, session_ref, {session = session_ref, operation = op.ref, title = title, name = name, revision = revision, committed_at = op.now, sequence = sequence})
end

return M

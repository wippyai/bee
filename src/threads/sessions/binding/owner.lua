-- MIT. Sessions owns admission and the public session operations; Threads
-- remains the only durable store.
local sql = require("sql")
local bounds = require("bounds")
local ctx = require("ctx")
local access = require("access")
local transaction = require("transaction")
local journal = require("journal")
local records = require("records")
local session_store = require("session_store")
local work_store = require("work_store")
local work_queries = require("work_queries")
local catalog_service = require("catalog_service")
local hash = require("hash")
local profile_values = require("profile_values")
local security = require("security")
local funcs = require("funcs")
local cancellation = require("cancellation")
local logger = require("logger")
local listing = require("listing")
local remote = require("remote")
local system = require("system")
local observation = require("observation")
local protocol = require("protocol")
local replies = require("replies")
local delivery = require("delivery")
local resume_proposal = require("resume_proposal")
local authority = require("authority")
local M = {}
type Object = replies.Object
type Reply = replies.Reply
type Result = replies.Result
type Principal = replies.Principal
type Description = session_store.Description
local object = bounds.object
local fail, unavailable, succeed = replies.fail, replies.unavailable, replies.succeed
local request_input, key, ref = replies.request_input, replies.key, replies.ref
local describe, relay = replies.describe, replies.relay
M.get = observation.get
M.await = observation.await
M.join = observation.join
M.waits = observation.waits
M.history = observation.history

function M.source_identity(raw: unknown): Reply
    local asked = bounds.object(raw)
    if not asked or bounds.fields(asked, {}) then return fail("INVALID", "source identity takes no fields", nil) end
    local who = access.sessions_principal()
    if not who or not who.id:match("^bs:") then return succeed({}) end
    local stored = describe(who.id)
    if not stored then return fail("DENIED", "source session is unavailable", nil) end
    return succeed({session = who.id, thread_id = stored.thread_ref, workspace_id = who.workspace})
end

-- operation_of is the caller's earlier operation under a key.
local function operation_of(operation_key: string): (work_queries.Operation?, Result)
    local found: work_queries.Operation? = nil
    local read = replies.read(function(tx: sql.Transaction, who: Principal): Result
        local refused: Result? = nil
        found, refused = work_queries.operation(tx, who, "operation_key", operation_key)
        return refused or transaction.success(nil, false)
    end)
    return found, read
end

-- input_problem says why a message cannot be a work's input: it is text that
-- fits a prompt, or a typed JSON value.
local function input_problem(value: unknown): string?
    if type(value) == "string" then
        return #value > protocol.MAX_INPUT_BYTES and "input text exceeds " .. tostring(protocol.MAX_INPUT_BYTES) .. " bytes" or nil
    end
    local typed = object(value)
    if not typed or bounds.fields(typed, {"schema", "value"}) then return "input must be text or {schema, value}" end
    if not ref(typed.schema) or not protocol.json(typed.value) then return "input needs a schema ref and a JSON value within 64 KiB and depth 16" end
    return nil
end

-- output_problem says why an agent cannot reply in the output asked of it.
local function output_problem(value: unknown): string?
    return value ~= nil and value ~= work_store.OUTPUT and "an agent replies in text; output must be " .. work_store.OUTPUT or nil
end

local function normalize_spec(raw: unknown, input: unknown): (Object?, unknown, string?)
    local spec = object(raw)
    if not spec or bounds.fields(spec, {"definition", "profile", "workdir", "workspace", "overrides"}) then
        return nil, nil, "open requires a definition, optional profile/workdir/workspace, and operation_key"
    end
    local overrides, err = profile_values.overrides(spec.overrides)
    if not overrides then return nil, nil, err or "invalid spawn overrides" end
    if overrides.workdir and spec.workdir ~= nil then return nil, nil, "workdir is specified twice" end
    if overrides.workspace and spec.workspace ~= nil then return nil, nil, "workspace is specified twice" end
    if overrides.input ~= nil then
        if input ~= nil then return nil, nil, "input is specified twice" end
        input = overrides.input
    end
    local copied: Object = {}
    for name, value in pairs(spec) do copied[name] = value end
    copied.workdir = overrides.workdir or spec.workdir
    copied.workspace = overrides.workspace or spec.workspace
    if spec.overrides ~= nil then
        local normalized: Object = {}
        for name, value in pairs(overrides) do
            if name ~= "workspace" and name ~= "workdir" and name ~= "input" then normalized[name] = value end
        end
        copied.overrides = normalized
    end
    return copied, input, nil
end

-- open starts a session: the agent's own program runs in a terminal that
-- Bee keeps whether or not anyone watches it. Messages are typed into it;
-- the person opens its terminal from Agents.
function M.open(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    if not operation_key then return fail("INVALID", "open requires operation_key", nil) end
    local unknown_field = bounds.fields(request, {"spec", "approval_id", "operation_key"})
    if unknown_field then return fail("INVALID", "open: " .. unknown_field, operation_key) end
    local spec, first_input, spec_error = normalize_spec(request.spec, nil)
    if not spec then return fail("INVALID", spec_error or "invalid spawn specification", operation_key) end
    local malformed = first_input ~= nil and input_problem(first_input) or nil
    if malformed then return fail("INVALID", malformed, operation_key) end
    local definition = ref(spec.definition)
    if not definition then return fail("INVALID", "definition is not a ref", operation_key) end
    local profile = object(spec.profile)
    if spec.profile ~= nil then
        local profile_id = profile and ref(profile.id)
        local profile_revision = profile and bounds.integer(profile.revision)
        if not profile or bounds.fields(profile, {"id", "revision"}) or not profile_id or not profile_revision or profile_revision < 1 then
            return fail("INVALID", "profile is malformed", operation_key)
        end
    end
    local workdir: profile_values.Workdir? = nil
    if spec.workdir ~= nil then
        workdir = profile_values.workdir(spec.workdir)
        if not workdir then return fail("INVALID", "workdir must be {root_ref, path} with a path inside the root", operation_key) end
    end
    local who, unknown_caller = replies.principal(operation_key)
    if not who then return assert(unknown_caller) end
    local owner_id, workspace = who.id, who.workspace
    if not security.can("bee.harness.launch", definition) then
        return fail("DENIED", "opening " .. definition .. " requires a launch grant for that definition", operation_key)
    end
    local approval_id: string? = nil
    if request.approval_id ~= nil then
        approval_id = bounds.id(request.approval_id)
        if not approval_id then return fail("INVALID", "approval_id is not an identifier", operation_key) end
    end
    local overrides_obj = object(spec.overrides)
    local resume_ref = overrides_obj and bounds.id(overrides_obj.resume_ref) or nil
    local caller_actor = security.actor()
    local caller_meta = caller_actor and caller_actor:meta()
    local person_app = owner_id:match("^bee%.application:[0-9a-f]+:") ~= nil
        and type(caller_meta) == "table" and caller_meta.definition_id == "bee.harness.app:app"
    if spec.workspace ~= nil then
        local target_workspace = bounds.id(spec.workspace)
        if not target_workspace or #target_workspace ~= 32 or target_workspace:find("[^0-9a-f]") then return fail("INVALID", "workspace must be a canonical workspace ID", operation_key) end
        if target_workspace ~= workspace then
            if resume_ref and not person_app then
                return fail("DENIED", "resuming an existing conversation over MCP is limited to the caller's own workspace", operation_key)
            end
            if not security.can("bee.sessions.workspace.open", target_workspace) then return fail("DENIED", "opening in another workspace requires its host grant", operation_key) end
            local actor, actor_error = security.new_actor(owner_id, {workspace_id = target_workspace})
            if not actor then return unavailable(tostring(actor_error), operation_key) end
            local executor, executor_error = funcs.new():with_actor(actor)
            if not executor then return unavailable(tostring(executor_error), operation_key) end
            local raw, call_error = executor:call("bee.threads.sessions.binding:open", request)
            if call_error then return unavailable(tostring(call_error), operation_key) end
            local reply = object(raw)
            if not reply or type(reply.ok) ~= "boolean" then return unavailable("cross-workspace owner returned a malformed reply", operation_key) end
            return {ok = reply.ok, value = reply.value, error = object(reply.error)}
        end
    end
    local prior, prior_read = operation_of(operation_key)
    if not prior then return replies.answer(prior_read, operation_key) end
    if prior.found and prior.operation ~= "session_create" then return fail("CONFLICT", "open key belongs to another operation", operation_key) end
    if resume_ref and not person_app and not prior.found then
        local target = {
            workspace_id = workspace,
            requester = owner_id,
            definition = definition,
            resume_ref = resume_ref,
            account = overrides_obj and bounds.id(overrides_obj.account) or nil,
            profile = profile,
            workdir = workdir,
        }
        if not approval_id then
            local proposal, proposal_code, proposal_err = resume_proposal.propose(target)
            if not proposal then return relay(proposal_code, proposal_err or "resume approval request unavailable", operation_key) end
            return succeed(proposal)
        end
        local ok, consume_code, consume_err = resume_proposal.consume(target, approval_id, operation_key)
        if not ok then return relay(consume_code or "DENIED", consume_err or "conversation resume approval refused", operation_key) end
    end
    local raw, call_error = funcs.call("bee.harness.binding:present", {spec = {definition = definition, profile = profile, workdir = workdir, overrides = spec.overrides}, operation_key = operation_key})
    local reply = object(raw)
    if call_error or not reply or reply.ok ~= true then
        local fault = reply and object(reply.error)
        return relay(fault and bounds.id(fault.code), tostring(call_error or (fault and fault.message) or "the session's terminal is unavailable"), operation_key)
    end
    local receipt = object(reply.value)
    local session = receipt and ref(receipt.session)
    if not session or not receipt then return unavailable("the session's terminal omitted its session", operation_key) end
    local current, read = describe(session)
    if not current then return replies.answer(read, operation_key) end
    if first_input ~= nil then
        local sent = M.send({session = session, input = first_input, operation_key = "open-input:" .. assert(hash.sha256(operation_key))})
        if not sent.ok then return sent end
    end
    return succeed({session = session, operation = receipt.operation, snapshot = replies.snapshot(current)})
end

local function verify_window_exit(route: journal.Route, attempt: string, operation_key: string): Reply?
    local target = route.placement_methods and route.placement_methods.reconcile
    if not target then return unavailable("interactive route omits placement reconciliation", operation_key) end
    local placement_raw, call_error = funcs.call(target, {attempt_id = attempt})
    local placement = object(placement_raw)
    local value = placement and object(placement.value)
    local evidence = value and (object(value.attempt) or value)
    if call_error or not placement or placement.ok ~= true or not evidence or evidence.attempt_id ~= attempt then
        return unavailable("interactive exit cannot be reconciled", operation_key)
    end
    -- An agent that ended is detached though processes it left still run.
    if (evidence.execution_state ~= "exited" and evidence.execution_state ~= "stopping") or evidence.exit_source == nil then
        return fail("CONFLICT", "interactive attachment has no proven process exit", operation_key)
    end
    return nil
end

local function end_window_attempt(session: string, attempt: string, operation_key: string): Reply
    local ended = replies.write(function(tx: sql.Transaction, who: Principal): Result
        return session_store.transition(tx, who, session, "suspended", replies.derived("window-exit", session .. "\n" .. attempt), {exited_attempt = attempt})
    end)
    if not ended.ok then return replies.answer(ended, operation_key) end
    local close_error = observation.finish_closing(session)
    if close_error then return unavailable(close_error, operation_key) end
    return succeed({session = session, attempt_id = attempt})
end

function M.attach(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    -- The session records the admission of each attempt it attaches, as the
    -- launch resolved it; its hooks are judged under the attempt's own plan.
    local admitted = object(request.admission)
    local definition, thread = admitted and ref(admitted.definition), bounds.id(request.thread_id)
    local origin, title = bounds.id(request.origin_request_id), bounds.text(request.title, 512)
    if not operation_key or not admitted or not definition or not thread or not origin or not title or not bounds.id(admitted.plan_digest)
        or not ref(admitted.driver_binding_ref) or not ref(admitted.profile_id) or not object(admitted.placement_methods)
        or not object(admitted.authority) or (request.approval_id ~= nil and not bounds.id(request.approval_id))
        or bounds.fields(request, {"operation_key", "admission", "title", "thread_id", "attempt_id", "origin_request_id", "approval_id"}) then
        return fail("INVALID", "interactive attach identities are incomplete", operation_key)
    end
    if not security.can("bee.sessions.attach", definition) then return fail("DENIED", "interactive attach requires a host grant", operation_key) end
    local who, unknown_caller = replies.principal(operation_key)
    if not who then return assert(unknown_caller) end
    local prior, prior_read = operation_of(operation_key)
    if not prior then return replies.answer(prior_read, operation_key) end
    local created: unknown = prior.receipt
    if prior.found then
        if prior.operation ~= "session_create" then return fail("CONFLICT", "interactive key belongs to another operation", operation_key) end
    else
        local route: Object = {delivery = "hook", origin_request_id = origin, operation_key = operation_key}
        for name, field in pairs(admitted) do route[name] = field end
        local stored = replies.write(function(tx: sql.Transaction, owner: Principal): Result
            return session_store.create(tx, owner, {thread_id = thread, title = title, route = route, operation_key = operation_key})
        end)
        if not stored.ok then return replies.answer(stored, operation_key) end
        created = stored.value
    end
    local session = tostring((created :: Object).session)
    local current, read = describe(session)
    if not current then return replies.answer(read, operation_key) end
    if current.thread_ref ~= thread or current.route.definition ~= definition then
        return fail("CONFLICT", "interactive key belongs to another admitted window", operation_key)
    end
    -- Without an attempt the caller only learns which session its key names.
    local attempt = bounds.id(request.attempt_id)
    if not attempt then return succeed(created) end
    -- An opened session's agent starts later, under what holds then: the same
    -- attempt attaches again when its choices differ.
    local attach_key = "attach:" .. attempt .. ":" .. tostring(admitted.plan_digest):sub(1, 16)
    -- A turn an earlier attempt accepted, such as before the node stopped, ends
    -- with the proved exit of that attempt.
    local left = current.active_turn
    if left and left.phase == "accepted" and left.attempt_id and left.attempt_id ~= attempt then
        local before, before_read = operation_of(attach_key)
        if not before then return replies.answer(before_read, operation_key) end
        if not before.found then
            local refusal = verify_window_exit(current.route, left.attempt_id, operation_key)
            if refusal then return refusal end
            local ended = end_window_attempt(session, left.attempt_id, operation_key)
            if not ended.ok then return ended end
        end
    end
    -- A later start is resolved under today's policy, profile and driver. One
    -- that may do more than the start the session last ran under needs the
    -- person; the answer holds for this attempt alone.
    if current.route.native_attempt_id then
        local more = authority.wider(current.route.authority, admitted.authority :: authority.Authority)
        if #more > 0 then
            local target = {workspace_id = who.workspace, requester = who.id, session = session, attempt_id = attempt, title = title, more = more}
            local approval = bounds.id(request.approval_id)
            if not approval then
                local asked, code, ask_error = resume_proposal.propose_wider(target)
                if not asked then return relay(code, ask_error or "restart approval request unavailable", operation_key) end
                return succeed({session = session, approval_id = asked})
            end
            local approved, code, refusal = resume_proposal.consume_wider(target, approval, attach_key)
            if not approved then return relay(code or "DENIED", refusal or "the person did not approve this restart", operation_key) end
        end
    end
    local attached = replies.write(function(tx: sql.Transaction, owner: Principal): Result
        return session_store.attach(tx, owner, session, attempt, admitted, attach_key)
    end)
    return attached.ok and succeed(created) or replies.answer(attached, operation_key)
end

-- restore reports what reopens a window session whose terminal is gone: the
-- admitted definition, the saved profile, the request that first
-- admitted it, the operation key that created it, the principal that owns it,
-- its last native attempt and its thread. A window app resumes
-- the native conversation from these facts through admission's continuation.
function M.restore(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local session = ref(request.session)
    if not session or bounds.fields(request, {"session"}) then return fail("INVALID", "restore needs one session ref") end
    local stored, read = describe(session)
    if not stored then return replies.answer(read) end
    local route = stored.route
    if route.delivery ~= "hook" then return fail("INVALID", "only a window session has a terminal to restore") end
    if not route.definition or not security.can("bee.sessions.attach", route.definition) then return fail("DENIED", "window restore requires a host grant") end
    if not route.origin_request_id or not route.native_attempt_id or not route.operation_key then
        return unavailable("window session records no admitted continuation to restore", nil)
    end
    return succeed({trait_ceiling = route.trait_ceiling, overrides = route.overrides, session = session, definition_ref = route.definition,
        origin_request_id = route.origin_request_id, previous_attempt_id = route.native_attempt_id, thread_id = stored.thread_ref,
        operation_key = route.operation_key, owner_id = route.owner_id, saved_profile_id = route.saved_profile_id})
end

function M.detach(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local session, attempt, operation_key = ref(request.session), bounds.id(request.attempt_id), key(request.operation_key)
    local start_failure = request.start_failure ~= nil and bounds.text(request.start_failure, 4096) or nil
    if not session or not attempt or not operation_key or (request.start_failure ~= nil and not start_failure)
        or bounds.fields(request, {"session", "attempt_id", "operation_key", "start_failure"}) then
        return fail("INVALID", "interactive detach identities are incomplete", operation_key)
    end
    local stored, read = describe(session)
    if not stored then return replies.answer(read, operation_key) end
    local route = stored.route
    if not security.can("bee.sessions.attach", tostring(route.definition)) and not security.can("bee.sessions.window_exit", session) then
        return fail("DENIED", "interactive detach requires a host grant", operation_key)
    end
    -- A terminal whose agent did not start attached nothing to prove exited;
    -- what waits for it fails with the reason.
    if start_failure then
        if route.delivery ~= "hook" then return fail("STALE", "detach belongs to another attachment", operation_key) end
        return delivery.start_failed(session, attempt, start_failure)
    end
    if route.delivery ~= "hook" or route.native_attempt_id ~= attempt then return fail("STALE", "detach belongs to another attachment", operation_key) end
    local refusal = verify_window_exit(route, attempt, operation_key)
    if refusal then return refusal end
    return end_window_attempt(session, attempt, operation_key)
end

-- origin_of is the session of the authenticated peer bee a request came from;
-- the second result is whether the origin a peer names is attested.
local function origin_of(): (work_store.Origin?, boolean)
    local peer = object(ctx.get("bee.hive.caller"))
    if not peer or peer.origin == nil then return nil, true end
    local raw = object(peer.origin)
    if not raw then return nil, false end
    local session, thread = bounds.id(raw.session), bounds.id(raw.thread_id)
    if not access.forwarded(access.actor()) or not session or not thread or session:match("^bs:([^:]+):") ~= peer.node then return nil, false end
    return {session = session, thread_id = thread}, true
end

-- send queues a message for the session and types it into the agent when it
-- has no turn in flight; a stopped session resumes to take it.
function M.send(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    local session = protocol.ref("session", request.session)
    if not operation_key or not session or request.input == nil
        or bounds.fields(request, {"session", "input", "output", "expected_incarnation", "operation_key"}) then
        return fail("INVALID", "send requires session, input, and operation_key", operation_key)
    end
    if request.expected_incarnation ~= nil and request.expected_incarnation ~= 1 then
        return fail("STALE", "session incarnation changed", operation_key)
    end
    local malformed = input_problem(request.input)
    if malformed then return fail("INVALID", malformed, operation_key) end
    local unsupported = output_problem(request.output)
    if unsupported then return fail("INVALID", unsupported, operation_key) end
    local origin, attested = origin_of()
    if not attested then return fail("DENIED", "session origin requires an authenticated Hive peer", operation_key) end
    local reply, problem = delivery.send(session, operation_key, request.input, origin, catalog_service.delivery_refusal)
    -- The message is queued either way; delivery that cannot happen immediately
    -- happens when the agent next starts or ends a turn.
    if problem then logger:warn("Session message not delivered yet", {session = session, cause = problem}) end
    return reply
end

function M.catalog(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local who, unknown_caller = replies.principal()
    if not who then return assert(unknown_caller) end
    local page, catalog_error = catalog_service.list(request, who.workspace)
    if not page then return relay(catalog_error and catalog_error.code or "INVALID", catalog_error and catalog_error.message or "catalog request is invalid", nil) end
    return succeed(page)
end

function M.close(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    local session = ref(request.session)
    if not operation_key or not session
        or bounds.fields(request, {"session", "expected_incarnation", "operation_key"}) then
        return fail("INVALID", "close requires a session and operation_key", operation_key)
    end
    if request.expected_incarnation ~= nil and request.expected_incarnation ~= 1 then
        return fail("STALE", "session incarnation changed", operation_key)
    end
    local closing = replies.write(function(tx: sql.Transaction, who: Principal): Result
        return session_store.transition(tx, who, session, "closing", operation_key)
    end)
    if not closing.ok then return replies.answer(closing, operation_key) end
    local finish_error = observation.finish_closing(session)
    if finish_error then return unavailable(finish_error, operation_key) end
    return succeed({operation = (closing.value :: Object).operation, subject = session, state = "requested", effect = "close"})
end

-- remove deletes a session and what Bee keeps only for it. Its thread and
-- records stay, unless history asks to remove them too, which a thread
-- shared with other sessions, apps or peers refuses. The request is recorded
-- first. A session that is not closed closes: its agent stops, and the close
-- completes the removal once placement proves the agent exited. Until then
-- the session is removing.
function M.remove(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    local session = ref(request.session)
    if not operation_key or not session or session:sub(1, 3) ~= "bs:" or bounds.fields(request, {"session", "history", "operation_key"})
        or (request.history ~= nil and type(request.history) ~= "boolean") then
        return fail("INVALID", "remove requires a session and operation_key; history is a boolean", operation_key)
    end
    -- The request and the close it needs commit together.
    local recorded = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local requested = session_store.request_removal(tx, who, session, request.history == true, operation_key)
        if not requested.ok then return requested end
        local current, read_error = journal.session(tx, session, access.visible(who, session))
        if read_error then return transaction.statement_failure(read_error) end
        if current and current.state ~= "closing" and current.state ~= "closed" then
            local closing = session_store.transition(tx, who, session, "closing", replies.derived("remove-close", operation_key))
            if not closing.ok then return closing end
        end
        return requested
    end)
    if not recorded.ok then return replies.answer(recorded, operation_key) end
    local current = describe(session)
    local finish_error: string? = nil
    if current and current.state == "closed" then finish_error = observation.finish_removal(session)
    elseif current then finish_error = observation.finish_closing(session) end
    if finish_error then return unavailable(finish_error, operation_key) end
    local left, absent = describe(session)
    if not left and absent.code ~= "NOT_FOUND" then return replies.answer(absent, operation_key) end
    return succeed({operation = (recorded.value :: Object).operation, session = session, state = left and "removing" or "removed"})
end

-- rename gives the session an explicit name that its title shows from then
-- on; an empty name returns it to its automatic title.
function M.rename(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    local session = ref(request.session)
    local name = type(request.name) == "string" and (request.name):match("^%s*(.-)%s*$") or nil
    if not operation_key or not session or session:sub(1, 3) ~= "bs:" or not name or bounds.fields(request, {"session", "name", "operation_key"}) then
        return fail("INVALID", "rename requires a session, a name and operation_key", operation_key)
    end
    local renamed = replies.write(function(tx: sql.Transaction, who: Principal): Result
        return session_store.rename(tx, who, session, name ~= "" and name or nil, operation_key)
    end)
    if not renamed.ok then return replies.answer(renamed, operation_key) end
    local receipt = renamed.value :: Object
    return succeed({operation = receipt.operation, session = session, title = receipt.title, name = receipt.name})
end

function M.cancel(raw_request: unknown): Reply
    local request, refused = request_input(raw_request)
    if not request then return assert(refused) end
    local operation_key = key(request.operation_key)
    local work = ref(request.work)
    local reason = request.reason == nil and nil or bounds.text(request.reason, 16384)
    if not operation_key or not work or work:sub(1, 3) ~= "bw:"
        or (request.reason ~= nil and not reason)
        or bounds.fields(request, {"work", "reason", "expected_incarnation", "operation_key"}) then
        return fail("INVALID", "cancel requires a work ref, optional reason, and operation_key", operation_key)
    end
    if request.expected_incarnation ~= nil and request.expected_incarnation ~= 1 then
        return fail("STALE", "session incarnation changed", operation_key)
    end
    -- The turn an agent has is read with the request that cancels it.
    local target: {turn: string, claim: string, attempt: string, route: journal.Route}? = nil
    local cancelled = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local receipt = work_store.cancel(tx, who, work, reason, operation_key)
        if not receipt.ok then return receipt end
        local state, refused = work_queries.describe(tx, who, work)
        if not state then return assert(refused) end
        if state.phase ~= "accepted" or not state.turn or not state.claim then return receipt end
        local session, session_error = journal.session(tx, state.session, nil)
        if not session then return records.missing(session_error, "work session") end
        local route, route_error = journal.route(session)
        if not route then return transaction.failure("INTERNAL", route_error or "session route is corrupt") end
        target = {turn = state.turn, claim = state.claim, attempt = state.checkpoint and bounds.id(state.checkpoint.attempt_id) or state.turn, route = route}
        return receipt
    end)
    if not cancelled.ok then return replies.answer(cancelled, operation_key) end
    if not target then return succeed(cancelled.value) end
    local held = target
    local stopped = cancellation.stop(held.route, held.attempt)
    if stopped.state == "pending" then return succeed(cancelled.value) end
    if stopped.already_exited then
        local ended = end_window_attempt(held.route.session_ref, held.attempt, operation_key)
        return ended.ok and succeed(cancelled.value) or ended
    end
    -- The agent can end its turn while its process stops: that result stands.
    local ended = replies.write(function(tx: sql.Transaction, who: Principal): Result
        local state, refused = work_queries.describe(tx, who, work)
        if not state then return assert(refused) end
        if state.phase == "settled" then return transaction.success(nil, false) end
        local active, stale = work_store.claimed(tx, who, held.turn, held.claim)
        if not active then return assert(stale) end
        if stopped.state == "uncertain" then return work_store.doubt(tx, who, active, stopped.evidence, replies.derived("cancel-uncertain", operation_key)) end
        return work_store.settle(tx, who, active, {state = "cancelled", error = {code = "CANCELLED", message = reason or "work cancelled"},
            artifacts = stopped.evidence.artifacts}, replies.derived("cancel-settle", held.turn))
    end)
    return ended.ok and succeed(cancelled.value) or replies.answer(ended, operation_key)
end

M.LIST_PAGE_BYTES = listing.LIST_PAGE_BYTES
M.list = listing.list
M.attention_count = listing.attention_count

function M.run(raw_request: unknown): Reply
    local input, refused = request_input(raw_request)
    if not input then return assert(refused) end
    local operation_key = key(input.operation_key)
    if not operation_key then return fail("INVALID", "run requires operation_key", nil) end
    local unknown_field = bounds.fields(input, {"spec", "input", "output", "operation_key"})
    if unknown_field then return fail("INVALID", "run: " .. unknown_field, operation_key) end
    local digest, hash_error = hash.sha256("bee.sessions.run.session\n" .. operation_key)
    if not digest then return unavailable("cannot derive the run session key: " .. tostring(hash_error), operation_key) end
    local spec, first_input, spec_error = normalize_spec(input.spec, input.input)
    if not spec then return fail("INVALID", spec_error or "invalid spawn specification", operation_key) end
    local run_overrides = object(spec.overrides)
    if run_overrides and run_overrides.resume_ref ~= nil then
        return fail("INVALID", "resuming an existing conversation must use session_open (with Needs you approval) before sending work with session_send", operation_key)
    end
    local malformed = first_input == nil and "run requires input" or input_problem(first_input)
    malformed = malformed or output_problem(input.output)
    if malformed then return fail("INVALID", malformed, operation_key) end
    local opened = M.open({spec = spec, operation_key = "run-session:" .. digest})
    if not opened.ok then return opened end
    local receipt = object(opened.value)
    if not receipt then return unavailable("open returned no session receipt", operation_key) end
    return M.send({session = receipt.session, input = first_input, output = input.output,
        expected_incarnation = 1, operation_key = operation_key})
end

for _, name in ipairs({"open", "run", "send", "await", "join", "get", "list", "history", "cancel", "close", "remove", "rename", "catalog"}) do
    local local_method = M[name]
    M[name] = function(raw: unknown): Reply
        local input = object(raw)
        if not input or input.node == nil then return local_method(raw) end
        local node = bounds.id(input.node)
        if not node or node:find("[^A-Za-z0-9_.-]") then return fail("INVALID", "node is malformed", key(input.operation_key)) end
        local request: Object = {}
        for field, value in pairs(input) do if field ~= "node" then request[field] = value end end
        if node == system.node.id() then return local_method(request) end
        local function relay(): Reply
            local reply = remote.call(node, name, request)
            return {ok = reply.ok == true, value = reply.value, error = object(reply.error)}
        end
        if name == "await" or name == "join" then return observation.relayed(name, request, relay) end
        return relay()
    end
end
return M

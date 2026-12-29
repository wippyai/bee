-- MIT.
local test = require("test")
local funcs = require("funcs")
local security = require("security")
local cdc = require("cdc")
local events = require("events")
local system = require("system")
local channel = require("channel")
local time = require("time")
local bounds = require("bounds")
local harness = require("harness")
local point_count = require("point_count")
local session_store = require("session_store")

local WORKSPACE = string.rep("9", 32)
local CALLER_POLICY = "bee.tests.threads:session_wait_caller"
local OWNER = "bee.threads.sessions.binding:"
type Object = {[string]: unknown}

local function agent(session: string): funcs.Executor
    local actor = assert(security.new_actor(session, {workspace_id = WORKSPACE}))
    local policies: {security.Policy} = {}
    for _, id in ipairs({CALLER_POLICY, "bee.tests.threads:session_wait_reader", "bee.tests.threads:session_wait_seam", "bee.security.approvals:approval_request_policy",
        "bee.threads.security:observe"}) do
        policies[#policies + 1] = assert(security.policy(id))
    end
    return assert(funcs.new():with_actor(actor):with_scope(security.new_scope(policies)))
end

local function reply_of(raw: unknown, err: unknown): Object
    if err then error(tostring(err)) end
    return assert(bounds.object(raw))
end

local function value_of(reply: Object): Object
    if reply.ok ~= true then
        local fault = bounds.object(reply.error)
        error("owner refused: " .. tostring(fault and fault.message))
    end
    return assert(bounds.object(reply.value))
end

local function start(session: string, method: string, request: Object): funcs.Future
    local future, err = agent(session):async(OWNER .. method, request)
    if err or not future then error("async " .. method .. ": " .. tostring(err)) end
    return future
end

local function returned(future: funcs.Future): Object
    local _, open = future:response():receive()
    if not open then error("owner call closed without a reply") end
    local result, err = future:result()
    if err or not result then error("owner call: " .. tostring(err)) end
    return reply_of(result:data(), nil)
end

local function recorded(body: (next_change: (string) -> Object) -> ())
    local stream = assert(cdc.stream("bee:changes", {tables = {"bee_session_waits"}, ops = {"insert", "delete"}}))
    local changes = assert(stream:channel())
    local function next_change(op: string): Object
        local change, open = changes:receive()
        assert(open, "the change stream closed")
        local found = assert(bounds.object(change))
        test.eq(found.op, op)
        return found
    end
    local ok, problem = pcall(body, next_change)
    stream:close()
    if not ok then error(problem, 0) end
end

local DIRECTORY = "bee.threads.sessions.binding:peer_directory"
-- told receives this node's next session change announcement, past those of
-- the fixture's earlier writes.
local function announcements(body: (told: () -> ()) -> ())
    local subscription = assert(events.subscribe("bee.sessions.peers"))
    local announced = subscription:channel()
    local function told()
        local selected = channel.select({announced:case_receive(), time.after("5s"):case_receive()})
        assert(selected.channel == announced, "the session change was not announced")
        test.eq(assert(bounds.object(selected.value)).kind, "local")
    end
    local function drain()
        while not channel.select({announced:case_receive(), default = true}).default do end
    end
    local ok, problem = pcall(function()
        time.sleep("500ms")
        drain()
        body(told)
    end)
    subscription:close()
    if not ok then error(problem, 0) end
end
local function steps(): integer
    local found: {integer} = {}
    for _, raw in ipairs(assert(system.hosts.list())) do
        local id = assert(bounds.id(assert(bounds.object(raw)).id))
        for _, record in ipairs(assert(system.hosts.processes(id))) do
            local item = assert(bounds.object(record))
            if item.source == DIRECTORY then found[#found + 1] = assert(bounds.count(item.steps)) end
        end
    end
    test.eq(#found, 1, DIRECTORY)
    return found[1]
end

local function settled(): integer
    local before = steps()
    while true do
        time.sleep("500ms")
        local after = steps()
        if after == before then return after end
        before = after
    end
end

local function journal(): harness.Client return harness.session_owner(WORKSPACE) end

local function new_session(owner: harness.Client, route: Object?): string
    return tostring(harness.value(owner:call("session_create", {operation_key = harness.key(), route = route})).session)
end

local function send(owner: harness.Client, session: string): string
    return tostring(harness.value(owner:call("work_send", {session = session, operation_key = harness.key(), input = "work"})).work)
end

local function accept(owner: harness.Client, session: string, checkpoint: Object?): string
    send(owner, session)
    local reserved = harness.value(owner:call("turn_reserve", {session = session, operation_key = harness.key()}))
    local pulled = harness.value(owner:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
    harness.value(owner:call("turn_accept", {turn = reserved.turn, claim = reserved.claim,
        input_digest = pulled.input_digest, checkpoint = checkpoint or {}, operation_key = harness.key()}))
    return tostring(reserved.turn)
end

local function finish(owner: harness.Client, work: string)
    local session = harness.value(owner:call("work_describe", {work = work})).session
    local reserved = harness.value(owner:call("turn_reserve", {session = session, operation_key = harness.key()}))
    local pulled = harness.value(owner:call("turn_pull", {turn = reserved.turn, claim = reserved.claim}))
    harness.value(owner:call("turn_accept", {turn = reserved.turn, claim = reserved.claim,
        input_digest = pulled.input_digest, checkpoint = {}, operation_key = harness.key()}))
    harness.value(owner:call("work_settle", {turn = reserved.turn, claim = reserved.claim,
        result = {state = "succeeded", schema = "bee:Text@1", value = {text = "done"}}, operation_key = harness.key()}))
end

local function execute(statement: string, params: {unknown})
    local db = harness.open()
    harness.execute(db, statement, params)
    db:release()
end

local function quiet(turn: string)
    execute("UPDATE bee_session_turns SET last_progress_at_ms = 1 WHERE turn_ref = ?", {turn})
end

local function waits(session: string): integer
    local db = harness.open()
    local rows = harness.query(db, "SELECT COUNT(*) AS count FROM bee_session_waits WHERE session_ref = ?", {session})
    db:release()
    return assert(bounds.count(rows[1].count))
end

local function describe(owner: harness.Client, session: string): Object
    return harness.value(owner:call("session_describe", {session = session}))
end

local function shows(owner: harness.Client, session: string, activity: string, wait: string?)
    local current = describe(owner, session)
    test.eq(current.activity, activity)
    test.eq(current.wait, wait)
    if activity ~= "stalled" then test.is_nil(current.activity_evidence) end
end

local function ask(requester: string, fields: Object?): Object
    local request: Object = {workspace_id = WORKSPACE, idempotency_key = harness.key(), policy = "agent-access",
        request_kind = "permission", prompt = {text = "Allow the command?"},
        proposal = {kind = "operation", ref = "bee.tests.threads:command", revision = "r1", payload = {}}}
    for name, value in pairs(fields or {}) do request[name] = value end
    return value_of(reply_of(agent(requester):call("bee.approvals.binding:request", request)))
end

local function withdraw(session: string, asked: Object)
    value_of(reply_of(agent(session):call("bee.approvals.binding:withdraw", {approval_id = asked.approval_id,
        expected_revision = asked.revision, proposal_digest = asked.proposal_digest})))
end

local function blocked(owner: harness.Client): (string, string, string)
    local session = new_session(owner, nil)
    local turn = accept(owner, session)
    quiet(turn)
    return session, turn, send(owner, new_session(owner, nil))
end

local function define_tests()
    test.describe("Session wait reasons", function()
        test.it("shows a working turn without a reason and a quiet one as stalled", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local turn = accept(owner, session)
            shows(owner, session, "working", nil)
            quiet(turn)
            shows(owner, session, "stalled", nil)
        end)

        test.it("shows a pending approval no turn is tied to without masking a stall", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local turn = accept(owner, session)
            local asked = ask(session)
            shows(owner, session, "working", "person")
            quiet(turn)
            shows(owner, session, "stalled", "person")
            withdraw(session, asked)
            shows(owner, session, "stalled", nil)
        end)

        test.it("does not call a turn stalled while the approval its own permission exchange asked is pending", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local asked = ask(session)
            quiet(accept(owner, session, {permission_checkpoint = {plan_digest = "plan", permissions = {{approval_id = asked.approval_id}}}}))
            shows(owner, session, "working", "person")
            withdraw(session, asked)
            shows(owner, session, "stalled", nil)
        end)

        test.it("waits for the person without a turn and past neither expiry nor another session", function()
            local owner = journal()
            local session, other = new_session(owner, nil), new_session(owner, nil)
            local asked = ask(session)
            shows(owner, session, "idle", "person")
            shows(owner, other, "idle", nil)
            execute("UPDATE bee_approval_requests SET expires_ms = 1 WHERE approval_id = ?", {asked.approval_id})
            shows(owner, session, "idle", nil)
        end)

        test.it("leaves a session alone for a request of its thread that names no session", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local thread = describe(owner, session).thread_ref
            local asked = ask("sessions-owner", {thread_id = thread})
            shows(owner, session, "idle", nil)
            withdraw("sessions-owner", asked)
        end)

        test.it("takes the origin a request names only from the session's owner", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local foreign = ask("another-app", {origin = {session_id = session}})
            shows(owner, session, "idle", nil)
            local owned = ask("sessions-owner", {origin = {session_id = session}})
            shows(owner, session, "idle", "person")
            withdraw("another-app", foreign)
            withdraw("sessions-owner", owned)
        end)

        test.it("leaves the request of an earlier attempt behind", function()
            local owner = journal()
            local session = new_session(owner, {delivery = "hook", provider = "claude"})
            harness.value(owner:call("session_attach", {session = session, attempt_id = "first", operation_key = harness.key()}))
            local asked = ask(session, {origin = {attempt_id = "first"}})
            shows(owner, session, "idle", "person")
            harness.value(owner:call("session_attach", {session = session, attempt_id = "second", operation_key = harness.key()}))
            shows(owner, session, "idle", nil)
            withdraw(session, asked)
        end)

        test.it("keeps a blocked session blocked while its approval is pending", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local turn = accept(owner, session)
            local asked = ask(session)
            execute("UPDATE bee_session_turns SET last_progress_at_ms = 0 WHERE turn_ref = ?", {turn})
            shows(owner, session, "blocked", nil)
            withdraw(session, asked)
        end)

        test.it("waits for a reply past the quiet period and clears the wait when the work settles", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 20000})
                next_change("insert")
                shows(owner, session, "working", "reply")
                finish(owner, work)
                test.eq(value_of(returned(call)).tag, "ready")
                next_change("delete")
            end)
            test.eq(waits(session), 0)
            shows(owner, session, "stalled", nil)
        end)

        test.it("keeps the turn's last progress when a wait ends without news", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            local missing = "bw:" .. assert(session:match("^bs:([^:]+):")) .. ":" .. WORKSPACE .. ":missing"
            for _ = 1, 3 do
                returned(start(session, "await", {subject = missing, timeout_ms = 20000}))
                shows(owner, session, "stalled", nil)
            end
            for _ = 1, 3 do
                recorded(function(next_change)
                    local call = start(session, "await", {subject = work, timeout_ms = 300})
                    next_change("insert")
                    shows(owner, session, "working", "reply")
                    returned(call)
                    next_change("delete")
                end)
                shows(owner, session, "stalled", nil)
            end
        end)

        test.it("shows the approval over the reply when a session has both", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 2000})
                next_change("insert")
                local asked = ask(session)
                shows(owner, session, "working", "person")
                withdraw(session, asked)
                shows(owner, session, "working", "reply")
                returned(call)
                next_change("delete")
            end)
        end)

        test.it("clears the wait when the call times out", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 300})
                next_change("insert")
                test.eq(value_of(returned(call)).tag, "pending")
                next_change("delete")
            end)
            test.eq(waits(session), 0)
        end)

        test.it("clears the wait when the awaited work is cancelled", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 20000})
                next_change("insert")
                harness.value(owner:call("work_cancel", {work = work, operation_key = harness.key(), reason = "stop"}))
                test.eq(value_of(returned(call)).tag, "ready")
                next_change("delete")
            end)
            test.eq(waits(session), 0)
        end)

        test.it("bounds the wait of a killed call by the call's timeout", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 3000})
                next_change("insert")
                call:cancel()
                local db = harness.open()
                local rows = harness.query(db, "SELECT deadline_ms FROM bee_session_waits WHERE session_ref = ?", {session})
                db:release()
                test.is_true(assert(bounds.count(rows[1].deadline_ms)) <= math.floor(time.now():unix_nano() / 1000000) + 3000)
            end)
        end)

        test.it("records no wait for a call that does not block on an unfinished subject", function()
            local owner = journal()
            local session, turn, work = blocked(owner)
            local fence, _, unfinished = blocked(owner)
            local done = send(owner, new_session(owner, nil))
            finish(owner, done)
            local missing = "bw:" .. assert(session:match("^bs:([^:]+):")) .. ":" .. WORKSPACE .. ":missing"
            recorded(function(next_change)
                for _, request in ipairs({{subject = missing}, {subject = done}, {subject = work, unknown = true}, {subject = "nonsense"}}) do
                    returned(start(session, "await", request))
                end
                test.eq(value_of(returned(start(session, "join", {works = {done}, operation_key = harness.key()}))).tag, "ready")
                test.is_false(returned(start(session, "join", {works = {missing}, operation_key = harness.key()})).ok)
                returned(start(fence, "await", {subject = unfinished, timeout_ms = 1}))
                test.eq(assert(bounds.object(next_change("insert").after)).session_ref, fence)
                next_change("delete")
            end)
            test.eq(describe(owner, session).active_turn and assert(bounds.object(describe(owner, session).active_turn)).turn, turn)
        end)

        test.it("runs a blocking await once and records its wait where it blocks", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            local invoked = point_count.open("bee.test.sessions.await_invoked")
            invoked:count()
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 20000})
                next_change("insert")
                finish(owner, work)
                test.eq(value_of(returned(call)).tag, "ready")
                next_change("delete")
            end)
            test.eq(invoked:count(), 1)
            invoked:close()
        end)

        test.it("records the wait for another bee's answer on the calling session's node", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local reply = returned(start(session, "await", {node = "bee-peer-absent", subject = work, timeout_ms = 20000}))
                test.is_false(reply.ok)
                next_change("insert")
                next_change("delete")
            end)
            test.eq(waits(session), 0)
        end)

        test.it("clears the wait when the awaited call raises", function()
            local owner = journal()
            local session = blocked(owner)
            recorded(function(next_change)
                local reply = reply_of(agent(session):call("bee.tests.threads:session_wait_probe", {}))
                test.is_true(reply.raised)
                test.contains(tostring(reply.cause), "the awaited call raised")
                next_change("insert")
                next_change("delete")
            end)
            test.eq(waits(session), 0)
        end)

        test.it("ends the wait of an attempt that exits", function()
            local owner = journal()
            local session = new_session(owner, {delivery = "hook", provider = "claude"})
            harness.value(owner:call("session_attach", {session = session, attempt_id = "first", operation_key = harness.key()}))
            local work = send(owner, new_session(owner, nil))
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 2000})
                next_change("insert")
                harness.value(owner:call("session_transition", {session = session, state = "suspended", exited_attempt = "first",
                    operation_key = harness.key()}))
                next_change("delete")
                test.eq(waits(session), 0)
                shows(owner, session, "idle", nil)
                returned(call)
            end)
        end)

        test.it("ends the wait of a session that closes", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local work = send(owner, new_session(owner, nil))
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 2000})
                next_change("insert")
                shows(owner, session, "idle", "reply")
                harness.value(owner:call("session_transition", {session = session, state = "closed", operation_key = harness.key()}))
                next_change("delete")
                test.eq(waits(session), 0)
                shows(owner, session, "idle", nil)
                returned(call)
            end)
        end)

        test.it("records a join as the session's wait until it returns", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "join", {works = {work}, timeout_ms = 300, operation_key = harness.key()})
                next_change("insert")
                shows(owner, session, "working", "reply")
                test.eq(value_of(returned(call)).tag, "pending")
                next_change("delete")
            end)
            test.eq(waits(session), 0)
        end)

        test.it("ends the wait of an attempt another attempt replaces", function()
            local owner = journal()
            local session = new_session(owner, {delivery = "hook", provider = "claude"})
            harness.value(owner:call("session_attach", {session = session, attempt_id = "first", operation_key = harness.key()}))
            local work = send(owner, new_session(owner, nil))
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 2000})
                next_change("insert")
                shows(owner, session, "idle", "reply")
                harness.value(owner:call("session_attach", {session = session, attempt_id = "second", operation_key = harness.key()}))
                next_change("delete")
                shows(owner, session, "idle", nil)
                returned(call)
            end)
        end)

        test.it("ignores a wait past its deadline or from an earlier owner lifetime", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 2000})
                next_change("insert")
                execute("UPDATE bee_session_waits SET deadline_ms = 1 WHERE session_ref = ?", {session})
                shows(owner, session, "stalled", nil)
                execute("UPDATE bee_session_waits SET deadline_ms = 9007199254740991, owner_epoch = owner_epoch + 1 WHERE session_ref = ?", {session})
                shows(owner, session, "stalled", nil)
                returned(call)
                next_change("delete")
            end)
        end)

        test.it("records no wait for a read without a timeout", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                value_of(reply_of(agent(session):call(OWNER .. "await", {subject = work, timeout_ms = 0})))
                value_of(returned(start(session, "await", {subject = work, timeout_ms = 1})))
                next_change("insert")
                next_change("delete")
            end)
        end)

        test.it("tells subscribers when a wait begins and ends with no other record changing, and sleeps otherwise", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            announcements(function(told)
                recorded(function(next_change)
                    local call = start(session, "await", {subject = work, timeout_ms = 1500})
                    next_change("insert")
                    told()
                    shows(owner, session, "working", "reply")
                    next_change("delete")
                    told()
                    shows(owner, session, "stalled", nil)
                    returned(call)
                end)
                local before = settled()
                time.sleep("500ms")
                test.eq(steps(), before)
            end)
        end)

        test.it("tells subscribers when a reply or a closing session ends a wait", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            announcements(function(told)
                recorded(function(next_change)
                    local call = start(session, "await", {subject = work, timeout_ms = 20000})
                    next_change("insert")
                    told()
                    finish(owner, work)
                    test.eq(value_of(returned(call)).tag, "ready")
                    next_change("delete")
                    told()
                    shows(owner, session, "stalled", nil)
                end)
                local closing = new_session(owner, nil)
                local unanswered = send(owner, new_session(owner, nil))
                recorded(function(next_change)
                    local call = start(closing, "await", {subject = unanswered, timeout_ms = 2000})
                    next_change("insert")
                    told()
                    harness.value(owner:call("session_transition", {session = closing, state = "closed", operation_key = harness.key()}))
                    next_change("delete")
                    told()
                    shows(owner, closing, "idle", nil)
                    returned(call)
                end)
            end)
        end)

        test.it("tells subscribers when the wait of an earlier owner lifetime goes stale", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            announcements(function(told)
                recorded(function(next_change)
                    local call = start(session, "await", {subject = work, timeout_ms = 1500})
                    next_change("insert")
                    told()
                    execute("UPDATE bee_session_waits SET owner_epoch = owner_epoch + 1 WHERE session_ref = ?", {session})
                    told()
                    shows(owner, session, "stalled", nil)
                    returned(call)
                    next_change("delete")
                end)
            end)
        end)

        test.it("follows every table a session row is read from", function()
            local owner = journal()
            local session = new_session(owner, {delivery = "hook", provider = "claude"})
            harness.value(owner:call("session_attach", {session = session, attempt_id = "first", operation_key = harness.key()}))
            quiet(accept(owner, session))
            local followed: {[string]: boolean} = {}
            for _, name in ipairs(session_store.TABLES) do followed[name] = true end
            local db = harness.open()
            local tx = assert(db:begin())
            local read: {string} = {}
            local watched = {query = function(_: unknown, statement: string, parameters: {unknown}?)
                for name in statement:gmatch("bee_[%a_]+") do
                    if not followed[name] then read[#read + 1] = name end
                end
                return tx:query(statement, parameters)
            end}
            local described, refused = session_store.describe(watched :: any, nil, session, true, true)
            tx:rollback()
            db:release()
            test.not_nil(described, refused and refused.message)
            test.eq(table.concat(read, " "), "")
        end)

        test.it("refuses the wait reasons to a caller that may not read sessions", function()
            local session = new_session(journal(), nil)
            local actor = assert(security.new_actor("wildcard-caller", {workspace_id = WORKSPACE}))
            local policy = assert(security.policy("bee.tests.threads:session_wait_wildcard"))
            local reply = reply_of(assert(funcs.new():with_actor(actor):with_scope(security.new_scope({policy})))
                :call(OWNER .. "waits", {sessions = {session}}))
            test.is_false(reply.ok)
            test.eq(assert(bounds.object(reply.error)).code, "DENIED")
        end)

        test.it("reports a close held by a quiet turn as stalled, though the turn waits", function()
            local owner = journal()
            local session, _, work = blocked(owner)
            recorded(function(next_change)
                local call = start(session, "await", {subject = work, timeout_ms = 3000})
                next_change("insert")
                local closing = harness.value(owner:call("session_transition", {session = session, state = "closing",
                    operation_key = harness.key()}))
                local observed = value_of(reply_of(agent("sessions-owner"):call(OWNER .. "await", {subject = closing.operation, timeout_ms = 0})))
                test.eq(observed.tag, "blocked")
                test.eq(assert(bounds.object(observed.blocker)).kind, "stalled")
                shows(owner, session, "working", "reply")
                returned(call)
                next_change("delete")
            end)
        end)

        test.it("answers with the waits the request a conversation shows: the one waiting on its thread", function()
            local owner = journal()
            local session = new_session(owner, nil)
            local thread = describe(owner, session).thread_ref
            local function review(): (Object?, Object?)
                local value = value_of(reply_of(agent("sessions-owner"):call(OWNER .. "waits", {sessions = {session}, review = true})))
                local shown = value_of(reply_of(agent("sessions-owner"):call("bee.approvals.binding:waiting", {thread_id = thread})))
                test.is_nil(value.review_fault)
                local found = assert(bounds.object(value.reviews))[session]
                local expected = shown.request ~= false and assert(bounds.object(shown.request)) or nil
                test.eq(found and assert(bounds.object(found)).approval_id, expected and expected.approval_id)
                test.eq(found and assert(bounds.object(found)).title, expected and expected.title)
                return found and assert(bounds.object(found)) or nil, assert(bounds.object(value.waits))
            end
            test.is_nil((review()))
            local raised = ask("sessions-owner", {thread_id = thread})
            local shown, waiting = review()
            test.eq(assert(shown).approval_id, raised.approval_id)
            test.is_nil(assert(waiting)[session])
            local own = ask(session)
            shown, waiting = review()
            test.eq(assert(shown).approval_id, raised.approval_id)
            test.eq(assert(waiting)[session], "person")
            withdraw("sessions-owner", raised)
            test.is_nil((review()))
            harness.value(owner:call("session_transition", {session = session, state = "closed", operation_key = harness.key()}))
            raised = ask("sessions-owner", {thread_id = thread})
            test.eq(assert((review())).approval_id, raised.approval_id)
            local outsider = value_of(reply_of(agent("another-app"):call(OWNER .. "waits", {sessions = {session}, review = true})))
            test.is_nil(assert(bounds.object(outsider.reviews))[session])
            test.eq(outsider.review_fault, assert(bounds.object(reply_of(agent("another-app")
                :call("bee.approvals.binding:waiting", {thread_id = thread})).error)).message)
            withdraw("sessions-owner", raised)
            withdraw(session, own)
        end)

        test.it("answers the wait reasons of the sessions asked about", function()
            local owner = journal()
            local asking, idle = new_session(owner, nil), new_session(owner, nil)
            local asked = ask(asking)
            local value = value_of(reply_of(agent(idle):call(OWNER .. "waits", {sessions = {asking, idle}})))
            local found = assert(bounds.object(value.waits))
            test.eq(found[asking], "person")
            test.is_nil(found[idle])
            withdraw(asking, asked)
        end)
    end)
end

return test.run_cases(define_tests)

-- MIT. Shared approval service principals, stores and delivery fixtures.
local test = require("test")
local support = require("support")
local principals = require("principals")
local bounds = require("bounds")
local funcs = require("funcs")
local registry = require("registry")
local time = require("time")
local process = require("process")
local sql = require("sql")
local service = require("service")
local outcome = require("outcome")
local clock = require("clock")
local schema = require("schema")
local thread_harness = require("thread_harness")
local function new()
    local TEST_STORE = "bee.tests.approvals:test_db"
    local REQUESTER, OTHER_REQUESTER, ALICE, BOB, OUTSIDER, MANAGER = "bee.test.launcher", "bee.test.other_launcher", "bee.test.alice", "bee.test.bob", "bee.test.outsider", "bee.test.manager"
    local OUTBOX = "bee.test.outbox"
    local POLICY = "test-owner"
    local key, scope, caller = support.key, support.scope, support.caller
    local requester = caller(REQUESTER, {"bee.security.approvals:approval_request_policy", "bee.security.approvals:approval_consume_policy", "bee.threads.security:create", "bee.threads.security:observe", "bee.threads.security:store"})
    local launcher = thread_harness.principal(REQUESTER, thread_harness.ALL)
    local stranger = thread_harness.principal("bee.test.stranger", thread_harness.ALL)
    local other_requester = caller(OTHER_REQUESTER, {"bee.security.approvals:approval_request_policy"})
    local alice = caller(ALICE, {"bee.security.approvals:approval_decide_policy"})
    local bob = caller(BOB, {"bee.security.approvals:approval_decide_policy"})
    local carol = caller("bee.test.carol", {"bee.security.approvals:approval_decide_policy"})
    local outsider = caller(OUTSIDER, {})
    local manager = caller(MANAGER, {"bee.tests.approvals:manage_test_policy"})
    local INBOX_ACTOR = "bee.application:0123456789abcdef0123456789abcdef:inbox-instance"
    local inbox_app = caller(INBOX_ACTOR, {"bee.security.approvals:approval_decide_policy"},
        {definition_id = "bee.approvals.inbox.app:app", workspace_id = "0123456789abcdef0123456789abcdef"})
    local other_app = caller("bee.application:0123456789abcdef0123456789abcdef:other-instance",
        {"bee.security.approvals:approval_decide_policy"}, {definition_id = "bee.settings.app:app"})
    local owner = caller(OUTBOX, {"bee.security.approvals:approval_owner_policy", "bee.threads.security:store"})
    local function call(client: funcs.Executor, method: string, value: unknown): service.Reply
        local reply, err = client:call("bee.approvals.binding:" .. method, value)
        if err then error(method .. ": " .. tostring(err)) end
        return principals.replayed_reply(reply)
    end
    local function value(reply: service.Reply): {[string]: unknown}
        if not reply.ok then error(tostring(reply.error and reply.error.code) .. ": " .. tostring(reply.error and reply.error.message)) end
        return assert(bounds.object(reply.value))
    end
    local function code(reply: service.Reply): string
        if reply.ok then error("expected a failure, got success") end
        return reply.error and reply.error.code or ""
    end
    local function await(future: funcs.Future): service.Reply
        local channel = future:response()
        local payload, open = channel:receive()
        local result, err = future:result()
        if err then error("async call: " .. tostring(err)) end
        if not open or not payload then error("async call closed without a reply") end
        local data: unknown = result:data()
        if type(data) ~= "table" then error("async call returned " .. type(data)) end
        return principals.replayed_reply(data)
    end
    local function open_test_store(): sql.DB
        local db = schema.open(TEST_STORE, "bee.approvals.migrations")
        -- The agent connections a request names as its origin.
        assert(db:execute("CREATE TABLE IF NOT EXISTS bee_gateway_bindings (binding_id TEXT PRIMARY KEY, attempt_id TEXT, expires_at TEXT, revoked_at TEXT, sealed_at TEXT, placement_backed INTEGER)"))
        return db
    end
    local function executed(result: {ok: boolean, code: string?, message: string?, value: unknown, replayed: boolean}): {[string]: unknown}
        if not result.ok then error(tostring(result.code) .. ": " .. tostring(result.message)) end
        return assert(bounds.object(result.value))
    end
    local function fault_value(reply: service.Reply): {[string]: unknown}
        if reply.ok then error("expected a failure, got success") end
        return assert(bounds.object(reply.value))
    end
    local function install_policy()
        local entry = registry.get("bee.security.approvals:approver_policies")
        if not entry then error("approver policies entry") end
        local data = assert(bounds.object(entry.data))
        local policies = principals.objects(data.policies)
        data.policies = policies
        for _, policy in ipairs(policies) do
            if policy.name == POLICY then return end
        end
        policies[#policies + 1] = {name = POLICY,
            approvers = {ALICE, BOB, "bee.test.carol", {definition_id = "bee.approvals.inbox.app:app"}}, max_ttl_ms = 60000}
        local changes = registry.snapshot():changes()
        changes:update(entry)
        local applied, err = changes:apply()
        if not applied then error("install approver policy: " .. tostring(err)) end
    end
    local function replace_approvers(value: {unknown})
        local entry = assert(registry.get("bee.security.approvals:approver_policies"))
        local data = assert(bounds.object(entry.data))
        local policies = principals.objects(data.policies)
        local selected: {[string]: unknown}? = nil
        for _, policy in ipairs(policies) do
            if policy.name == POLICY then selected = policy; break end
        end
        assert(selected, "test approver policy is missing")
        selected.approvers = value
        local changes = registry.snapshot():changes()
        assert(changes:update(entry))
        local applied, apply_error = changes:apply()
        if not applied then error("replace test approvers: " .. tostring(apply_error)) end
    end
    local function proposal(payload: {[string]: unknown}?): {[string]: unknown}
        return {kind = "operation", ref = "bee.tests.harness.launch:start", revision = "r1", payload = payload or {profile = "claude", argv = {"--print"}}}
    end
    local function attempt_proposal(action_id: string?, attempt_id: string): {[string]: unknown}
        return {kind = "attempt", ref = attempt_id, revision = "r1", action_id = action_id, payload = {tool = "Bash", correlation_id = "c-1"}}
    end
    local function request_of(workspace: string, extra: {[string]: unknown}?): {[string]: unknown}
        local request: {[string]: unknown} = {workspace_id = workspace, idempotency_key = key(), request_kind = "permission", policy = POLICY, proposal = proposal(),
            prompt = {text = "Launch claude in " .. workspace .. "?"}}
        if extra then
            for name, item in pairs(extra) do request[name] = item end
        end
        return request
    end
    local function thread(): string
        local thread_id = "thread-" .. key()
        local reply, err = requester:call("bee.threads.binding:create", {thread_id = thread_id, idempotency_key = key(), title = "Approvals"})
        if err then error("create thread: " .. tostring(err)) end
        local typed = principals.replayed_reply(reply)
        if not typed.ok then error("create thread: " .. tostring(typed.error and typed.error.message)) end
        return thread_id
    end
    local function records_of(thread_id: string, kinds: {string}): {{[string]: unknown}}
        local reply, err = requester:call("bee.threads.binding:read_after", {thread_id = thread_id, cursor = 0, filter = {kinds = kinds}})
        if err then error("read thread: " .. tostring(err)) end
        local typed = principals.replayed_reply(reply)
        if not typed.ok then error("read thread: " .. tostring(typed.error and typed.error.message)) end
        local page = assert(bounds.object(typed.value))
        return principals.objects(page.records)
    end
    local function thread_records(thread_id: string): {{[string]: unknown}}
        return records_of(thread_id, {"approval.request", "approval.transition"})
    end
    local function await_records(thread_id: string, kinds: {string}, count: integer): {{[string]: unknown}}
        local guard_ms = math.floor(time.now():unix_nano() / 1000000) + 120000
        local records: {{[string]: unknown}} = {}
        local cursor = 0
        while #records < count do
            local reply, err = requester:call("bee.threads.binding:read_after", {thread_id = thread_id, cursor = cursor,
                limit = 64, filter = {kinds = kinds}})
            if err then error("read thread: " .. tostring(err)) end
            local page = value(principals.replayed_reply(reply))
            for _, item in ipairs(principals.objects(page.records)) do records[#records + 1] = item end
            cursor = math.floor(tonumber(page.scanned_through) or cursor)
            if #records >= count then break end
            if page.has_more ~= true then
                local remaining = guard_ms - math.floor(time.now():unix_nano() / 1000000)
                if remaining <= 0 then error("thread " .. thread_id .. " retained only " .. tostring(#records) .. " of " .. tostring(count) .. " records") end
                local watched, watch_error = requester:call("bee.threads.binding:watch", {thread_id = thread_id,
                    after_sequence = cursor, wait_ms = remaining})
                if watch_error then error("watch thread: " .. tostring(watch_error)) end
                value(principals.replayed_reply(watched))
            end
        end
        return records
    end
    local function until_records(thread_id: string, count: integer): {{[string]: unknown}}
        return await_records(thread_id, {"approval.request", "approval.transition"}, count)
    end
    local function until_notices(thread_id: string, count: integer): {{[string]: unknown}}
        return await_records(thread_id, {"message"}, count)
    end
    -- effect_wake runs mutate and waits until the demand supervisor wakes name.
    local function effect_wake(name: string, mutate: () -> ())
        local wakes = assert(process.listen("bee.test.effect_delivery", {message = true}))
        assert(process.registry.register("bee.test.effect_delivery"))
        local ok, problem = pcall(function()
            mutate()
            while true do
                local message = assert((wakes:receive()), "committed approval wake is not delivered")
                local delivered = assert(bounds.object(message:payload():data()))
                if delivered.name == name then return end
            end
        end)
        process.registry.unregister("bee.test.effect_delivery")
        process.unlisten(wakes)
        if not ok then error(tostring(problem)) end
    end
    -- approved_publication files a Hub publication for a session and approves
    -- it, leaving its work with the gateway.
    local function approved_publication(db: sql.DB, workspace: string, session: string, text: string): {[string]: unknown}
        assert(db:execute("CREATE TABLE IF NOT EXISTS bee_gateway_hub_changes (approval_id TEXT PRIMARY KEY, binding_id TEXT NOT NULL, kind TEXT NOT NULL)"))
        local created = executed(service.execute(db, "bee.gov.activation", "request", request_of(workspace,
            {proposal = {kind = "operation", ref = "bee.hub:publish", revision = "1", payload = {binding_id = "binding"}},
                origin = {session_id = session}, prompt = {text = text}}), 1000, nil))
        return executed(service.execute(db, ALICE, "decide", {approval_id = created.approval_id, expected_revision = 1,
            proposal_digest = created.proposal_digest, reviewed_digest = created.reviewed_digest, decision = "allow_once"}, 1001, nil))
    end
    local function report(db: sql.DB, approval_id: unknown, state: outcome.State, result: {[string]: unknown})
        local tx = assert(db:begin())
        local problem = outcome.report(tx, tostring(approval_id), state, result, clock.now())
        if problem then assert(tx:rollback()); error(problem) end
        assert(not problem, problem)
        assert(tx:commit())
    end
    local function setup(store: string)
        TEST_STORE = store
        install_policy()
    end

    return {
        REQUESTER = REQUESTER,
        OTHER_REQUESTER = OTHER_REQUESTER,
        ALICE = ALICE,
        BOB = BOB,
        OUTSIDER = OUTSIDER,
        MANAGER = MANAGER,
        OUTBOX = OUTBOX,
        POLICY = POLICY,
        key = key,
        scope = scope,
        caller = caller,
        requester = requester,
        launcher = launcher,
        stranger = stranger,
        other_requester = other_requester,
        alice = alice,
        bob = bob,
        carol = carol,
        outsider = outsider,
        manager = manager,
        INBOX_ACTOR = INBOX_ACTOR,
        inbox_app = inbox_app,
        other_app = other_app,
        owner = owner,
        call = call,
        value = value,
        code = code,
        await = await,
        open_test_store = open_test_store,
        executed = executed,
        fault_value = fault_value,
        install_policy = install_policy,
        replace_approvers = replace_approvers,
        proposal = proposal,
        attempt_proposal = attempt_proposal,
        request_of = request_of,
        thread = thread,
        records_of = records_of,
        thread_records = thread_records,
        await_records = await_records,
        until_records = until_records,
        until_notices = until_notices,
        effect_wake = effect_wake,
        approved_publication = approved_publication,
        report = report,
        setup = setup,
    }
end

return {new = new}

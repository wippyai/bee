-- MIT. A window session's hooks reach the thread through its carrier, so a
-- reopened or restored window resumes the provider conversation they name.
local test = require("test")
local host = require("host")
local harness = require("harness")
local bounds = require("bounds")
local hook_records = require("records")
local events = require("events")
local channel = require("channel")
local time = require("time")
local gateway_hooks = require("gateway_hooks")
local checkpoint = require("checkpoint")
local sql = require("sql")
local claude = require("claude")
local codex = require("codex")
local agy = require("agy")
local muse = require("muse")
-- The window argv each driver's descriptor forms to resume a conversation.
local function resume_argv(driver: string, resume_ref: string): string
    local value = {profile_id = "window", brief = "", resume_ref = resume_ref}
    local argv: {string}
    if driver == "claude" then argv = claude.specification(assert(claude.decode(value))).argv
    elseif driver == "codex" then argv = codex.specification(assert(codex.decode(value))).argv
    elseif driver == "agy" then argv = agy.specification(assert(agy.decode(value))).argv
    else argv = muse.specification(assert(muse.decode(value))).argv end
    return table.concat(argv, " ")
end
-- The provider fields each CLI reports its conversation with.
local function conversation_fields(driver: string, conversation: string): {[string]: unknown}
    if driver == "agy" then return {conversationId = conversation} end
    return {session_id = conversation, source = "startup"}
end
local function define_tests(driver: string)
    test.describe("Window resume through hook records", function()
        test.after_all(host.close_all)
        test.it(driver .. " records its window hooks on the thread and its restored window resumes that conversation", function()
            local session = host.open(nil, nil, driver, nil, nil, {"SessionStart"})
            harness.value(session.owner:call("session_attach", {session = session.session, attempt_id = session.binding.attempt_id, operation_key = harness.key()}))
            local _, endpoint, token = host.transport(session)
            local conversation = "conversation-" .. harness.key()
            local signal = assert(events.subscribe(gateway_hooks.signal(session.binding.binding_id), gateway_hooks.QUEUED))
            host.cli_hook(session, "SessionStart", conversation_fields(driver, conversation), assert(token), endpoint, driver == "codex")
            local selected = channel.select({signal:channel():case_receive(), time.after("5s"):case_receive()})
            signal:close()
            test.is_true(selected.channel ~= nil and selected.ok and selected.value.path ~= nil, "the gateway signals the carrier with the queued hook")
            local signalled = selected.value
            local claimed = host.call("bee.gateway.binding:hook_claim", {binding_id = session.binding.binding_id,
                carrier_epoch = session.binding.carrier_epoch, limit = 16})
            local claimed_hooks = assert(bounds.array(claimed.hooks, 16))
            test.eq(#claimed_hooks, 1, "the delivered hook waits for its carrier")
            test.eq(signalled.path, assert(bounds.object(claimed_hooks[1])).event_id, "the gateway signals the carrier with the queued hook")
            local batch = assert(hook_records.batch(session.binding.binding_id, nil, claimed_hooks))
            local carrier = harness.principal("sessions-owner", {"bee.threads.security:create", "bee.threads.security:observe", "bee.threads.security:lifecycle", "bee.threads.security:carrier"}, host.WORKSPACE)
            local attempt = {thread_id = session.thread, attempt_id = session.binding.attempt_id}
            local taken = harness.value(carrier:call("carrier_claim", {thread_id = attempt.thread_id, attempt_id = attempt.attempt_id, idempotency_key = harness.key()}))
            harness.value(carrier:call("carrier_commit", {thread_id = attempt.thread_id, attempt_id = attempt.attempt_id, idempotency_key = harness.key(),
                carrier_epoch = taken.carrier_epoch, expected_revision = taken.checkpoint_revision, checkpoint = checkpoint.new(session.binding.binding_id), records = batch.records}))
            local db = assert(sql.get(harness.RESOURCE))
            local rows = assert(db:query("SELECT conversation FROM bee_attempts WHERE attempt_id = ?", {session.binding.attempt_id}))
            db:release()
            local resumed = bounds.id(rows[1].conversation)
            test.eq(resumed, conversation)
            local argv = resume_argv(driver, assert(resumed))
            local flags = {claude = "-r ", codex = "resume ", agy = "--conversation ", muse = "resume "}
            test.is_true(argv:find(flags[driver] .. conversation, 1, true) ~= nil, driver .. " resume argv: " .. argv)
            host.call("bee.gateway.binding:hook_ack", {binding_id = session.binding.binding_id, carrier_epoch = session.binding.carrier_epoch,
                event_ids = batch.event_ids})
        end)
    end)
end
local methods = {}
for _, driver in ipairs({"claude", "codex", "agy", "muse"}) do
    methods[driver] = test.run_cases(function() define_tests(driver) end)
end
return methods

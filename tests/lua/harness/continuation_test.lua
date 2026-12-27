-- MIT. A session's next attempt takes over from the one before it: only after
-- its proven end, settled and cleaned, and with the conversation its row names.
local test = require("test")
local carrier_fixtures = require("carrier_fixtures")
local spec_fixture = require("spec_fixture")
local placement_fixture = require("placement_fixture")
local arrange = require("arrange")
local store = require("store")
local bounds = require("bounds")
local continuation = require("continuation")
local checkpoint = require("checkpoint")
local records = require("records")
local codex = require("codex")
local claude = require("claude")
local machine = require("machine")
local planning = require("planning")
local fixture = require("fixture")
local PLACEMENT = placement_fixture.resolve()
local PLACEMENT_METHODS = PLACEMENT.methods
local OWNER = fixture.REQUESTER
-- dispatched: the request the shared dispatch method reads, after it checks
-- that the host named the binding's descriptor.
local function dispatched(input: unknown): {[string]: unknown}
    local request: {[string]: unknown} = {}
    for key, value in pairs(assert(bounds.object(input))) do request[key] = value end
    test.eq(request.descriptor_ref, "bee.drivers.claude.descriptor:cli")
    request.descriptor_ref = nil
    return request
end
-- Previous is a window's attempt as a start records it, and what its session
-- asks with to follow it.
type Previous = {id: string, thread: string, request: continuation.Request}
local function previous(fields: {[string]: unknown}?): Previous
    local id = fixture.fresh("previous")
    local value: {[string]: unknown} = {attempt_id = id, idempotency_key = id, owner_id = OWNER, action_id = "action:" .. id, session_ref = "session:" .. id, binding_ref = "driver:binding",
        profile_id = "window", protocol = "pty", placement_binding = {binding_id = PLACEMENT.binding_id, binding_digest = PLACEMENT.binding_digest, placement_kind = "native", methods = PLACEMENT_METHODS},
        launch = {executable = "fixture", argv = {}, environment = {}, readiness = "none", home_ref = "session"}, delivery = {arguments = {}, files = {}}}
    for name, field in pairs(fields or {}) do value[name] = field end
    local spec = spec_fixture.spec(value)
    local db = assert(store.open())
    local ok, intended = pcall(arrange.intend, db, spec, string.rep("a", 64), {kind = "native", capability = "process_group", exit_observation = "independent"})
    db:release()
    assert(ok, tostring(intended))
    test.is_true(intended.ok, intended.message)
    return {id = id, thread = spec.thread_id, request = {thread_id = spec.thread_id, action_id = spec.action_id, previous_attempt_id = id, owner_id = OWNER, session_ref = assert(spec.session_ref),
        binding_ref = "driver:binding", profile_id = "window", placement_ref = PLACEMENT.binding_id}}
end
local function define_tests()
    test.describe("Native harness continuation", function()
        local workspace = fixture.prepare()
        local io = fixture.carrier_io(workspace)
        local function ask(operation: string, fields: {[string]: unknown}): {[string]: unknown}
            return fixture.value(fixture.call("bee.threads.binding:" .. operation, fields))
        end
        local function put(item: Previous, state: arrange.State)
            local db = assert(store.open())
            local put = arrange.put(db, item.id, state)
            db:release()
            test.is_true(put.ok, put.message)
        end
        local evidence = {kind = "fixture", detail = "arranged"}
        -- hooks commits what the window's carrier heard.
        local function hooks(item: Previous, events: {{event: string, session: string}}, binding: string?): integer
            local claimed = ask("claim", {thread_id = item.thread, attempt_id = item.id, idempotency_key = fixture.fresh("claim")})
            local items: {{[string]: unknown}} = {}
            for index, event in ipairs(events) do
                items[index] = {event_id = fixture.fresh("event"), event = event.event, occurrence = "occurrence:" .. tostring(index), ambiguous = true, provenance = "fixture",
                    sequence = index, fields = {event = event.event, session_id = event.session}}
            end
            local batch = assert(records.batch("binding", nil, items))
            ask("commit", {thread_id = item.thread, attempt_id = item.id, idempotency_key = fixture.fresh("commit"), carrier_epoch = claimed.carrier_epoch,
                expected_revision = claimed.checkpoint_revision, checkpoint = checkpoint.new(binding or "bind-1"), records = batch.records})
            return assert(bounds.integer(claimed.carrier_epoch))
        end
        local function settle(item: Previous, epoch: integer)
            ask("receipt", {thread_id = item.thread, action_id = item.request.action_id, attempt_id = item.id, idempotency_key = fixture.fresh("receipt"), carrier_epoch = epoch,
                receipt = {scope = "attempt", outcome = "cancelled", evidence_refs = {}, error = {code = "fixture_closed", message = "closed", retryable = false}}})
        end
        local function receipts(item: Previous): integer return fixture.count(fixture.kinds(item.thread), "receipt") end
        test.it("resumes the conversation an ended window names, whatever its turns came to", function()
            local item = previous({conversation = "given"})
            local epoch = hooks(item, {{event = "SessionStart", session = "provider-session"}, {event = "PreToolUse", session = "maintenance"}, {event = "Stop", session = "provider-session"}})
            settle(item, epoch)
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(err)
            test.eq(resume and resume.attempt_id, item.id)
            test.eq(resume and resume.conversation, "provider-session")
            test.is_true(resume and resume.private_home)
            test.eq(receipts(item), 1, "a settled attempt is settled once")
            for name, foreign in pairs({action_id = "action", owner_id = "bob", session_ref = "other", thread_id = "thread", binding_ref = "other:binding", profile_id = "other", placement_ref = "other:placement"}) do
                local asked: {[string]: unknown} = {}
                for field, value in pairs(assert(bounds.object(item.request))) do asked[field] = value end
                asked[name] = foreign
                local refused, why = continuation.resume(io, asked :: continuation.Request)
                test.is_nil(refused, name)
                test.not_nil(why, name)
            end
        end)
        test.it("resumes the conversation a window was given when its agent ended before it reported one, and none when none began", function()
            for _, given in ipairs({"given", false}) do
                local item = previous({conversation = given or nil, environment_refs = {HOME = "bee.env:machine_home"}})
                settle(item, hooks(item, {}))
                put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
                local resume = assert(continuation.resume(io, item.request))
                test.eq(resume.conversation, given or nil)
                test.is_false(resume.private_home)
            end
        end)
        test.it("refuses a window whose turns ran in another conversation than the one started", function()
            local item = previous()
            settle(item, hooks(item, {{event = "SessionStart", session = "first"}, {event = "UserPromptSubmit", session = "second"}}))
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.eq(err, "conflicting provider conversation references")
        end)
        test.it("starts afresh after a window whose agent was never needed", function()
            local item = previous()
            item.request.previous_attempt_id = "admitted-never-started"
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.is_nil(err)
        end)
        test.it("ends a recorded attempt nobody started and passes on the conversation it was given", function()
            local item = previous({conversation = "given"})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(err)
            test.eq(resume and resume.conversation, "given")
            local db = assert(store.open())
            local attempt = assert(store.attempt(db, item.id))
            db:release()
            test.eq(attempt.execution_state, "exited")
            test.is_true(attempt.start_cancelled)
            test.eq(receipts(item), 1)
            test.not_nil(continuation.resume(io, item.request))
            test.eq(receipts(item), 1)
        end)
        test.it("holds the session while an earlier agent, or what it left, may run", function()
            local item = previous()
            put(item, {execution = "uncertain", spawn = "seen", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.eq(err, continuation.MAY_RUN)
            put(item, {execution = "stopping", spawn = "seen", fields = {exit_source = "runner"}, evidence = evidence})
            resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.eq(err, continuation.LEFTOVERS)
            test.eq(receipts(item), 0)
            put(item, {execution = "exited", cleanup = "complete", evidence = evidence})
        end)
        test.it("settles a window whose owner died as uncertain, after the hooks it can still collect", function()
            local item = previous({gateway = {endpoint = "127.0.0.1:1", tools = {}, destination = "TOKEN", hooks = {"SessionStart"}}})
            hooks(item, {{event = "SessionStart", session = "provider-session"}}, "gone")
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local held, why = continuation.resume(io, item.request)
            test.is_nil(held)
            test.contains(tostring(why), "interrupted window hooks are not fully drained")
            test.eq(receipts(item), 0)
            item = previous()
            hooks(item, {{event = "SessionStart", session = "provider-session"}})
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(err)
            test.eq(resume and resume.conversation, "provider-session")
            test.eq(receipts(item), 1)
        end)
        test.it("refuses a window that ran without hooks, whose conversation Bee never learned", function()
            local item = previous()
            local claimed = ask("claim", {thread_id = item.thread, attempt_id = item.id, idempotency_key = fixture.fresh("claim")})
            ask("commit", {thread_id = item.thread, attempt_id = item.id, idempotency_key = fixture.fresh("commit"), carrier_epoch = claimed.carrier_epoch,
                expected_revision = 0, checkpoint = checkpoint.new(nil), records = {}})
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.eq(err, "previous window has no recorded hook binding")
        end)
        test.it("refuses a window that ran although nothing was stored of it", function()
            local item = previous()
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.eq(err, "previous window has no recorded hook binding")
            test.eq(receipts(item), 0)
        end)
        test.it("refuses a window whose stored checkpoint is damaged, and settles nothing on it", function()
            local item = previous()
            local claimed = ask("claim", {thread_id = item.thread, attempt_id = item.id, idempotency_key = fixture.fresh("claim")})
            ask("commit", {thread_id = item.thread, attempt_id = item.id, idempotency_key = fixture.fresh("commit"), carrier_epoch = claimed.carrier_epoch,
                expected_revision = 0, checkpoint = {schema_revision = checkpoint.REVISION, gateway_binding = "bind-1", permissions = "lost"}, records = {}})
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.contains(tostring(err), "the saved progress of this agent is damaged")
            test.eq(receipts(item), 0)
        end)
        test.it("refuses a window that ran in a home Bee does not know", function()
            local item = previous({environment_refs = {HOME = "bee.env:another_home"}})
            settle(item, hooks(item, {}))
            put(item, {execution = "exited", spawn = "seen", cleanup = "complete", evidence = evidence})
            local resume, err = continuation.resume(io, item.request)
            test.is_nil(resume)
            test.eq(err, "previous attempt ran in a home Bee does not know: bee.env:another_home")
        end)
        test.it("pins the resolved resume context in the configuration sent to placement", function()
            local io: machine.IO = {
                call = function(target: string, input: unknown): (unknown, string?)
                    if target == PLACEMENT_METHODS.measure_executable then
                        return {ok = false, error = {code = "UNAVAILABLE", message = "fixture"}}, nil
                    end
                    test.eq(target, "bee.drivers.universal:dispatch")
                    return {ok = true, launch = claude.specification(assert(claude.decode(dispatched(input))))}, nil
                end,
                send = function(_: string, _: string, _: unknown) error("unexpected send") end,
                self_pid = function(): string return "test" end,
                now_ms = function(): integer return 0 end,
                key = function(): string return "key" end,
            }
            local planned = assert(planning.plan(io, carrier_fixtures.request({thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", owner_incarnation = 1,
                binding_ref = "bee.drivers.claude.binding:binding", profile_id = "batch", brief = "Next turn", policy_ref = "bee.tests.harness:fixture_policy",
                placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                resources = {{name = "session", root_ref = "fixture:session", subpath = "", access = "write", purpose = "session"}},
                environment = {}, resume = {attempt_id = "previous", conversation = "provider-session", private_home = true}, session_ref = "session"})))
            test.eq(planned.configuration.request.context, "resume")
            test.eq(planned.configuration.target, "bee.drivers.claude.binding:configure")
        end)
        test.it("pins the executable content in the plan digest and carries the file identity only to placement", function()
            local function plan_with(identity: {[string]: unknown}?): machine.Spec
                local io: machine.IO = {
                    call = function(target: string, input: unknown): (unknown, string?)
                        if target == PLACEMENT_METHODS.measure_executable then
                            local path = tostring((assert(bounds.object(input))).path)
                            return {ok = true, value = {revision = "bee.executable-measurement@1", path = path, kind = "elf", size = 4096,
                                digest = string.rep("b", 64), identity = identity}}, nil
                        end
                        test.eq(target, "bee.drivers.universal:dispatch")
                        return {ok = true, launch = claude.specification(assert(claude.decode(dispatched(input))))}, nil
                    end,
                    send = function(_: string, _: string, _: unknown) error("unexpected send") end,
                    self_pid = function(): string return "test" end,
                    now_ms = function(): integer return 0 end,
                    key = function(): string return "key" end,
                }
                return assert(planning.plan(io, carrier_fixtures.request({thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", owner_incarnation = 1,
                    binding_ref = "bee.drivers.claude.binding:binding", profile_id = "batch", brief = "Next turn", policy_ref = "bee.tests.harness:selection_policy",
                    placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                    resources = {{name = "session", root_ref = "fixture:session", subpath = "", access = "write", purpose = "session"}},
                    environment = {}, resume = {attempt_id = "previous", conversation = "provider-session", private_home = true}, session_ref = "session"})))
            end
            local hashed = plan_with(nil)
            local identified = plan_with({dev = "2049", ino = "77", size = 4096, ctime_ns = "1700000000000000000", mtime_ns = "1700000000000000000"})
            test.eq(identified.plan_digest, hashed.plan_digest)
            test.is_nil((assert(hashed.executable)).identity)
            local carried = assert((assert(identified.executable)).identity)
            test.eq(carried.ino, "77")
            test.eq(carried.ctime_ns, "1700000000000000000")
        end)
        test.it("forms native resume argv with no prompt or stdin replay", function()
            local codex_request, codex_error = codex.decode({profile_id = "window", brief = "", resume_ref = "provider-session"})
            if not codex_request then error(tostring(codex_error)) end
            local codex_launch = codex.specification(codex_request)
            test.eq(table.concat(codex_launch.argv, " "), "--sandbox read-only resume provider-session")
            test.is_nil(codex_launch.stdin)
            local claude_request, claude_error = claude.decode({profile_id = "window", brief = "", resume_ref = "provider-session"})
            if not claude_request then error(tostring(claude_error)) end
            local claude_launch = claude.specification(claude_request)
            test.eq(table.concat(claude_launch.argv, " "), "--permission-mode manual -r provider-session")
            test.is_nil(claude_launch.stdin)
            -- A recorded reference is one argument, never an extra CLI flag.
            for _, reference in ipairs({"--dangerously-bypass-approvals-and-sandbox", "--dangerously-skip-permissions", "--", "-p"}) do
                test.is_nil(codex.decode({profile_id = "window", brief = "", resume_ref = reference}))
                test.is_nil(claude.decode({profile_id = "window", brief = "", resume_ref = reference}))
                test.is_nil(codex.decode({profile_id = "batch", brief = "next", resume_ref = reference}))
                test.is_nil(claude.decode({profile_id = "batch", brief = "next", resume_ref = reference}))
            end
        end)
        test.it("routes window plans through interactive resume and rejects brief replay before dispatch", function()
            local calls = 0
            local dispatched = 0
            local io: machine.IO = {
                call = function(target: string, input: unknown): (unknown, string?)
                    calls = calls + 1
                    test.eq(target, "bee.drivers.universal:dispatch")
                    local request = assert(bounds.object(input))
                    test.eq(request.profile_id, "window")
                    test.eq(request.resume_ref, "provider-session")
                    test.eq(request.brief, "")
                    dispatched = dispatched + 1
                    return {ok = false, error = "dispatch reached"}, nil
                end,
                send = function(target: string, topic: string, input: unknown) error("unexpected side effect") end,
                self_pid = function(): string return "test" end,
                now_ms = function(): integer return 0 end,
                key = function(): string return "key" end,
            }
            local request = carrier_fixtures.request({thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", owner_incarnation = 1,
                binding_ref = "bee.drivers.claude.binding:binding", profile_id = "window", brief = "", policy_ref = "bee.tests.harness:fixture_policy",
                placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS,
                resources = {}, environment = {}, resume = {attempt_id = "previous", conversation = "provider-session", private_home = true}, session_ref = "session"})
            local planned, err = planning.plan(io, request)
            test.is_nil(planned)
            test.is_true(err ~= nil and err:find("dispatch reached", 1, true) ~= nil)
            test.eq(dispatched, 1)
            calls = 0
            request.brief = "never replay this input"
            local denied, denied_error = planning.plan(io, request)
            test.is_nil(denied)
            test.eq(denied_error, "window continuation cannot replay a brief")
            test.eq(calls, 0)
            test.eq(dispatched, 1)
        end)
    end)
end
return test.run_cases(define_tests)

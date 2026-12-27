-- MIT. What the Sessions owner answers from the rows it keeps: a corrupt row is
-- refused, and an operation reports what it did.
local test = require("test")
local harness = require("harness")
local bounds = require("bounds")
local fixture = require("fixture")
local WORKSPACE = fixture.WORKSPACE
local owner_caller = fixture.owner_caller
local owner_call = fixture.owner_call

local function define_tests()
    test.describe("Stored sessions", function()
        test.it("refuses a session or work whose stored checkpoint or usage is corrupt", function()
            local journal = harness.session_owner(WORKSPACE)
            local open_key, attempt = harness.key(), "corrupt-checkpoint"
            local opened = harness.value(journal:call("session_create", {operation_key = open_key, route = {delivery = "hook", provider = "claude",
                definition = "interactive-fixture", placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_running"}}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = attempt, operation_key = harness.key()}))
            local work = harness.value(journal:call("work_send", {session = opened.session, input = "unfinished", operation_key = harness.key()}))
            local turn = harness.value(journal:call("turn_reserve", {session = opened.session, operation_key = harness.key()}))
            harness.value(journal:call("turn_accept", {turn = turn.turn, claim = turn.claim, checkpoint = {attempt_id = attempt}, operation_key = harness.key()}))
            local thread = harness.value(journal:call("session_describe", {session = opened.session})).thread_ref
            local function store(statement: string, value: string, ref: unknown)
                local db = harness.open()
                harness.execute(db, statement, {value, ref})
                db:release()
            end
            local function fault(method: string, request: {[string]: unknown}): {[string]: unknown}
                local raw, err = owner_caller():call("bee.threads.sessions.binding:" .. method, request)
                if err then error(tostring(err)) end
                return assert(bounds.object(assert(bounds.object(raw)).error), method .. " was accepted")
            end
            local CHECKPOINT = "UPDATE bee_session_turns SET checkpoint_json = ? WHERE turn_ref = ?"
            for _, corrupt in ipairs({"{", "[1]", "7", '{"attempt_id":7}'}) do
                store(CHECKPOINT, corrupt, turn.turn)
                for method, request in pairs({get = {session = opened.session}, await = {subject = work.work, timeout_ms = 0},
                    detach = {session = opened.session, attempt_id = attempt, operation_key = harness.key()},
                    attach = {admission = {definition = "interactive-fixture", plan_digest = "plan", driver_binding_ref = "driver", profile_id = "profile",
                        placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_running"}, authority = {}}, title = "Session",
                        thread_id = thread, attempt_id = "next-window", origin_request_id = "origin", operation_key = open_key}}) do
                    local refused = fault(method, request)
                    test.eq(refused.code, "INTERNAL", method .. " " .. corrupt)
                    test.eq(refused.retry, "never", method)
                    test.contains(tostring(refused.message), "checkpoint", method)
                end
            end
            store(CHECKPOINT, '{"attempt_id":"corrupt-checkpoint"}', turn.turn)
            test.eq(owner_call("get", {session = opened.session}).kind, "session")
            harness.value(journal:call("work_settle", {turn = turn.turn, claim = turn.claim, operation_key = harness.key(),
                result = {state = "succeeded", schema = "bee:Text@1", value = {text = "done"}}}))
            store("UPDATE bee_session_work SET result_json = json_set(result_json, '$.usage', json(?)) WHERE work_ref = ?", '{"input_tokens":-1}', work.work)
            for method, request in pairs({get = {work = work.work}, await = {subject = work.work, timeout_ms = 0}}) do
                local refused = fault(method, request)
                test.eq(refused.code, "INTERNAL", method)
                test.contains(tostring(refused.message), "usage", method)
            end
        end)
        test.it("reports only a session's close as a close", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                definition = "interactive-fixture", placement_methods = {reconcile = "bee.tests.threads.sessions:interactive_exited"}}}))
            harness.value(journal:call("session_attach", {session = opened.session, attempt_id = "suspended-operation", operation_key = harness.key()}))
            local suspended = harness.value(journal:call("session_transition", {session = opened.session, state = "suspended",
                exited_attempt = "suspended-operation", operation_key = harness.key()}))
            local state = assert(bounds.object(owner_call("get", {operation = suspended.operation}).value))
            local receipt = assert(bounds.object(state.receipt))
            test.is_nil(receipt.effect)
            test.eq(receipt.state, "suspended")
            local closing = owner_call("close", {session = opened.session, operation_key = harness.key()})
            local closed = assert(bounds.object(owner_call("get", {operation = closing.operation}).value))
            test.eq(assert(bounds.object(closed.receipt)).effect, "close")
            test.eq(assert(bounds.object(closed.observation)).tag, "ready")
        end)
        test.it("reports why a session recorded with a profile of another revision has no profile to show", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                definition = "interactive-fixture", effective_profile = {schema_revision = "bee.agent-profile@2", name = "Recorded",
                    definition_ref = "interactive-fixture", driver_binding_ref = "bee.drivers.claude.binding:binding", provider = {}, bee = {mcp = {}}}}}))
            local described = owner_call("get", {session = opened.session})
            local snapshot = assert(bounds.object(described.value))
            test.is_nil(snapshot.effective_profile)
            test.eq(snapshot.admission_refusal, "This session's profile has schema_revision bee.agent-profile@2; Bee reads bee.agent-profile@3. Start a new session.")
        end)
        test.it("keeps why the recorded profile is absent beside why the session's choices no longer stand", function()
            local journal = harness.session_owner(WORKSPACE)
            local opened = harness.value(journal:call("session_create", {operation_key = harness.key(), route = {delivery = "hook", provider = "claude",
                definition = "bee.tests.threads.sessions:removed_definition", driver_binding_ref = "bee.drivers.claude.binding:binding", profile_id = "window",
                effective_profile = {schema_revision = "bee.agent-profile@2"}}}))
            local observed = owner_call("get", {session = opened.session})
            local value = assert(bounds.object(observed.value))
            test.is_nil(value.effective_profile)
            test.eq(value.admission_refusal, "This session's launch definition bee.tests.threads.sessions:removed_definition is no longer installed; start a new session. "
                .. "This session's profile has schema_revision bee.agent-profile@2; Bee reads bee.agent-profile@3. Start a new session.")
        end)
    end)
end

return test.run_cases(define_tests)

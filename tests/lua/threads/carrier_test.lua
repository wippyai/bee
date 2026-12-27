-- MIT. Carrier operations: an epoch fences earlier carriers, a commit
-- lands records and checkpoint together or not at all, replayed records
-- deduplicate by key while the checkpoint still advances, and nothing
-- moves on an ended attempt or without carrier authority.
local test = require("test")
local bounds = require("bounds")
local harness = require("harness")
local sql = require("sql")
local json = require("json")
local CARRIER = {"bee.threads.security:create", "bee.threads.security:observe", "bee.threads.security:lifecycle", "bee.threads.security:carrier"}
local function checkpoint(consumed: integer): {[string]: unknown}
    return {schema_revision = "bee.carrier.checkpoint@1", consumed = {stdout = consumed, stderr = 0}, carry = "", envelope_index = consumed,
        normalizer_state = {answer = "partial"}}
end
local function provenance(envelope: integer, event: integer, first: integer, last: integer): {[string]: unknown}
    return {schema_revision = "bee.carrier.provenance@1", stream_id = "stdout", source_first_sequence = first, source_last_sequence = last, envelope_index = envelope, event_index = event}
end
local function text(envelope: integer, content: string, first: integer?, last: integer?): {[string]: unknown}
    return {source = "stream", provenance = provenance(envelope, 0, first or 1, last or 1), body = {type = "text", event_key = "ignored",
        data = {type = "text", segment_id = "seg", operation = "append", text = content, channel = "answer"}}}
end
local function control(write_id: string, phase: string): {[string]: unknown}
    return {source = "bee", body = {type = "extension", event_key = "write:" .. write_id .. ":" .. phase,
        data = {type = "extension", event_name = "bee.carrier.write", event_revision = "1",
            payload_json = '{"write_id":"' .. write_id .. '","phase":"' .. phase .. '","attachment_generation":1}'}}}
end
local function define_tests()
    test.describe("Thread carrier", function()
        local carrier = harness.principal("carrier", CARRIER)
        local runner = harness.principal("runner-only", harness.ALL)
        local function prepared_attempt(): string
            local thread_id = harness.thread(carrier, "Carrier")
            harness.value(carrier:call("admit_action", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", admitted = harness.admitted()}))
            harness.value(carrier:call("prepare_attempt", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), prepared = harness.prepared()}))
            return thread_id
        end
        test.it("answers for a checkpoint only to a member of its thread", function()
            local thread_id = prepared_attempt()
            local before = harness.value(carrier:call("carrier_checkpoint", {thread_id = thread_id, attempt_id = harness.attempt(thread_id, "t1")}))
            test.is_nil(before.checkpoint)
            test.eq(harness.code(runner:call("carrier_checkpoint", {thread_id = thread_id, attempt_id = harness.attempt(thread_id, "t1")})), "DENIED")
        end)
        test.it("keeps on the attempt the conversation its hooks name", function()
            local thread_id = prepared_attempt()
            local attempt_id = harness.attempt(thread_id, "t1")
            harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = attempt_id}))
            local revision = 0
            local function reported(hooks: {{event: string, session: string}}): (string?, boolean)
                local records: {{[string]: unknown}} = {}
                for index, hook in ipairs(hooks) do
                    records[index] = {source = "bee", body = {type = "extension", event_key = "hook:" .. tostring(revision) .. ":" .. tostring(index),
                        data = {type = "extension", event_name = "bee.harness.hook", event_revision = "1",
                            payload_json = assert(json.encode({event = hook.event, fields = {event = hook.event, session_id = hook.session}}))}}}
                end
                harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = attempt_id, carrier_epoch = 1,
                    expected_revision = revision, checkpoint = checkpoint(1), records = records}))
                revision = revision + 1
                local db = assert(sql.get(harness.RESOURCE))
                local rows = assert(db:query("SELECT conversation, conversation_conflict FROM bee_attempts WHERE attempt_id = ?", {attempt_id}))
                db:release()
                return bounds.id(rows[1].conversation), rows[1].conversation_conflict == 1
            end
            test.is_nil(reported({{event = "PreToolUse", session = "maintenance"}}), "a tool may run in a provider's own child session")
            test.eq(reported({{event = "UserPromptSubmit", session = "first"}}), "first")
            test.eq(reported({{event = "PostToolUse", session = "maintenance"}}), "first")
            test.eq(reported({{event = "SessionStart", session = "second"}, {event = "Stop", session = "second"}}), "second", "a resume inside the window moves it")
            local named, conflict = reported({{event = "Stop", session = "second"}})
            test.eq(named, "second")
            test.is_false(conflict)
            named, conflict = reported({{event = "UserPromptSubmit", session = "other"}})
            test.eq(named, "second")
            test.is_true(conflict, "a turn of another conversation than the one started")
        end)
        test.it("answers a carrier a busy store cannot serve as busy, and its repeat takes effect once", function()
            local thread_id = prepared_attempt()
            local attempt_id = harness.attempt(thread_id, "t1")
            local claim = {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = attempt_id}
            local commit = {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = attempt_id, carrier_epoch = 1, expected_revision = 0,
                checkpoint = checkpoint(1), records = {}}
            local function while_busy(operation: string, request: {[string]: unknown}): harness.Reply
                local db = harness.open()
                harness.query(db, "PRAGMA busy_timeout = 20")
                db:release()
                local rival = assert(sql.get("bee.tests.threads:rival_db"))
                local held = assert(rival:begin({isolation = sql.isolation.SERIALIZABLE}))
                local _, hold_error = held:execute("UPDATE bee_thread_owner SET singleton = singleton WHERE singleton = 1")
                local reply = carrier:call(operation, request)
                held:rollback()
                rival:release()
                db = harness.open()
                harness.query(db, "PRAGMA busy_timeout = 5000")
                db:release()
                test.is_nil(hold_error)
                return reply
            end
            local refused = while_busy("carrier_claim", claim)
            test.eq(harness.code(refused), "BUSY")
            test.is_true(assert(refused.error).retryable)
            test.eq(harness.value(carrier:call("carrier_claim", claim)).carrier_epoch, 1)
            test.eq(harness.code(while_busy("carrier_commit", commit)), "BUSY")
            test.eq(harness.value(carrier:call("carrier_commit", commit)).checkpoint_revision, 1)
            test.is_true(carrier:call("carrier_commit", commit).replayed)
        end)
        test.it("retains launch phase timestamps in the fenced thread checkpoint", function()
            local thread_id = prepared_attempt()
            harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")}))
            local startup = {source = "bee", body = {type = "extension", event_key = "startup:t1:1",
                data = {type = "extension", event_name = "bee.carrier.startup", event_revision = "1",
                    payload_json = '{"phase":"Preparing process","started_ms":100,"ended_ms":125}'}}}
            harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"),
                carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {startup}}))
            local page = harness.value(carrier:call("read_after", {thread_id = thread_id, cursor = 0, filter = {kinds = {"observation"}}}))
            local found = false
            for _, entry in ipairs(page.records) do
                if entry.body.type == "extension" and entry.body.data.event_name == "bee.carrier.startup" then
                    test.eq(entry.source, "bee")
                    test.eq(entry.attempt_id, harness.attempt(thread_id, "t1"))
                    test.eq(entry.body.data.payload_json, startup.body.data.payload_json)
                    found = true
                end
            end
            test.is_true(found)
        end)
        test.it("fences earlier carriers by epoch and advances revisions only from the expected one", function()
            local thread_id = prepared_attempt()
            local key = harness.key()
            local first = harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = key, attempt_id = harness.attempt(thread_id, "t1")}))
            test.eq(first.carrier_epoch, 1)
            test.eq(first.checkpoint_revision, 0)
            test.eq(first.attempt_state, "prepared")
            test.is_true(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = key, attempt_id = harness.attempt(thread_id, "t1")}).replayed)
            local second = harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")}))
            test.eq(second.carrier_epoch, 2)
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {text(1, "hello")}})), "CONFLICT")
            local commit_key = harness.key()
            local committed = harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = commit_key, attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 2, expected_revision = 0, checkpoint = checkpoint(1), records = {text(1, "hello"), control("w1", "intended")}}))
            test.eq(committed.checkpoint_revision, 1)
            test.eq(#committed.records, 2)
            test.is_false(committed.records[1].replayed)
            test.is_true(committed.records[2].sequence > committed.records[1].sequence)
            test.is_true(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = commit_key, attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 2, expected_revision = 0, checkpoint = checkpoint(1), records = {text(1, "hello"), control("w1", "intended")}}).replayed)
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 2, expected_revision = 0, checkpoint = checkpoint(2), records = {}})), "CONFLICT")
            local again = harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 2, expected_revision = 1, checkpoint = checkpoint(2), records = {text(1, "hello", 2, 2), text(2, " world")}}))
            test.eq(again.checkpoint_revision, 2)
            test.is_true(again.records[1].replayed)
            test.eq(again.records[1].record_id, committed.records[1].record_id)
            test.is_false(again.records[2].replayed)
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 2, expected_revision = 2, checkpoint = checkpoint(3), records = {text(1, "changed")}})), "CONFLICT")
            local stored = harness.value(carrier:call("carrier_checkpoint", {thread_id = thread_id, attempt_id = harness.attempt(thread_id, "t1")}))
            test.eq(stored.carrier_epoch, 2)
            test.eq(stored.checkpoint_revision, 2)
            test.eq(stored.checkpoint.consumed.stdout, 2)
            test.eq(stored.checkpoint.normalizer_state.answer, "partial")
            local page = harness.value(carrier:call("read_after", {thread_id = thread_id, cursor = 0, filter = {kinds = {"observation"}}}))
            test.eq(#page.records, 3)
            test.eq(page.records[1].source, "stream")
            test.eq(page.records[1].attempt_id, harness.attempt(thread_id, "t1"))
            test.is_nil(page.records[1].body.raw_ref)
            test.eq(page.records[1].body.event_key, "carrier:" .. harness.attempt(thread_id, "t1") .. ":stdout:1:0")
            local db = harness.open()
            local mapped = harness.query(db, "SELECT stream_id, envelope_index, event_index, source_first_sequence, source_last_sequence, record_id FROM bee_thread_carrier_events WHERE thread_id = ? ORDER BY envelope_index", {thread_id})
            db:release()
            test.eq(#mapped, 2)
            test.eq(mapped[1].record_id, committed.records[1].record_id)
            test.eq(mapped[1].source_last_sequence, 1)
            test.eq(mapped[2].envelope_index, 2)
            test.eq(page.records[2].source, "bee")
            test.eq(page.records[2].body.data.event_name, "bee.carrier.write")
        end)
        test.it("ends an attempt by its receipt independently of the provider checkpoint", function()
            for _, outcome in ipairs({"succeeded", "failed", "cancelled", "uncertain"}) do
                local thread_id = prepared_attempt()
                harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")}))
                local point = checkpoint(1)
                point.terminal = {outcome = "succeeded", resume_ref = "provider-session"}
                harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = point, records = {}}))
                local receipt: {[string]: unknown} = {scope = "attempt", outcome = outcome, evidence_refs = {}}
                if outcome ~= "succeeded" then receipt.error = {code = outcome, message = outcome, retryable = false} end
                harness.value(carrier:call("receipt", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, receipt = receipt}))
                local ended = harness.value(carrier:call("carrier_checkpoint", {thread_id = thread_id, attempt_id = harness.attempt(thread_id, "t1")}))
                test.eq(ended.attempt_state, "ended")
                test.eq(ended.checkpoint.terminal.outcome, "succeeded")
            end
        end)
        test.it("refuses malformed records, foreign turns, ended attempts and callers without carrier authority", function()
            local thread_id = prepared_attempt()
            test.eq(harness.code(runner:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")})), "DENIED")
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {}})), "CONFLICT")
            harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")}))
            local foreign = {source = "bee", body = {type = "extension", event_key = "x", data = {type = "extension", event_name = "vendor.thing", event_revision = "1", payload_json = "{}"}}}
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {foreign}})), "INVALID_ARGUMENT")
            local bad_checkpoint = checkpoint(1)
            bad_checkpoint.schema_revision = "bee.carrier.checkpoint@2"
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = bad_checkpoint, records = {}})), "INVALID_ARGUMENT")
            local vendor_control = control("w2", "intended")
            local vendor_data = assert(bounds.object((assert(bounds.object(vendor_control.body))).data))
            vendor_data.event_name = "bee.other.thing"
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {vendor_control}})), "INVALID_ARGUMENT")
            local evidenced = text(3, "x")
            local evidenced_body = assert(bounds.object(evidenced.body))
            evidenced_body.raw_ref = "artifact:1"
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {evidenced}})), "INVALID_ARGUMENT")
            local unprovenanced = text(4, "x")
            unprovenanced.provenance = nil
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {unprovenanced}})), "INVALID_ARGUMENT")
            local turned = text(9, "x")
            turned.turn_id = "u-missing"
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {turned}})), "INVALID_ARGUMENT")
            harness.value(carrier:call("request_turn", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), turn_id = "u1", turn = {input_message_ids = {}, input = {text = "go"}, delivery_ids = {}}}))
            turned.turn_id = "u1"
            local on_turn = harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 0, checkpoint = checkpoint(1), records = {turned}}))
            test.eq(on_turn.checkpoint_revision, 1)
            local page = harness.value(carrier:call("read_after", {thread_id = thread_id, cursor = 0, filter = {kinds = {"observation"}}}))
            test.eq(page.records[1].turn_id, "u1")
            test.eq(harness.code(carrier:call("end_turn", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), turn_id = "u1", carrier_epoch = 2, turn_end = {outcome = "succeeded", answer_message_ids = {}, evidence_refs = {}}})), "CONFLICT")
            harness.value(carrier:call("end_turn", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), turn_id = "u1", carrier_epoch = 1, turn_end = {outcome = "succeeded", answer_message_ids = {}, evidence_refs = {}}}))
            test.eq(harness.code(carrier:call("receipt", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 7, receipt = {scope = "attempt", outcome = "succeeded", evidence_refs = {}}})), "CONFLICT")
            harness.value(carrier:call("receipt", {thread_id = thread_id, idempotency_key = harness.key(), action_id = "a1", attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, receipt = {scope = "attempt", outcome = "succeeded", evidence_refs = {}}}))
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1, expected_revision = 1, checkpoint = checkpoint(2), records = {}})), "INVALID_STATE")
            test.eq(harness.code(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")})), "INVALID_STATE")
            local final = harness.value(carrier:call("carrier_checkpoint", {thread_id = thread_id, attempt_id = harness.attempt(thread_id, "t1")}))
            test.eq(final.attempt_state, "ended")
            test.eq(final.checkpoint_revision, 1)
        end)
        test.it("commits a hook-reported turn signal as a typed hook observation and nothing else from that source", function()
            local thread_id = prepared_attempt()
            harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")}))
            local stopped = {source = "hook", body = {type = "turn.signal", event_key = "hook:evt-1:turn", data = {type = "turn.signal", phase = "ended"}}}
            local committed = harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1,
                expected_revision = 0, checkpoint = checkpoint(1), records = {stopped}}))
            test.eq(#committed.records, 1)
            local page = harness.value(carrier:call("read_after", {thread_id = thread_id, cursor = 0, filter = {kinds = {"observation"}}}))
            local records = harness.objects(page.records, 64)
            local observed = assert(records[#records])
            test.eq(observed.source, "hook")
            test.eq(observed.action_id, "a1")
            test.eq(observed.body.data.phase, "ended")
            local raw_hook = {source = "hook", body = (assert(bounds.object(control("w9", "intended").body)))}
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1,
                expected_revision = 1, checkpoint = checkpoint(2), records = {raw_hook}})), "INVALID_ARGUMENT")
            local with_provenance = {source = "hook", provenance = provenance(1, 0, 1, 1), body = stopped.body}
            test.eq(harness.code(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1,
                expected_revision = 1, checkpoint = checkpoint(2), records = {with_provenance}})), "INVALID_ARGUMENT")
        end)
        test.it("commits memory control events under carrier epoch and survives checkpoint recovery", function()
            local thread_id = prepared_attempt()
            harness.value(carrier:call("carrier_claim", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1")}))
            local mem = {source = "bee", body = {type = "extension", event_key = "memory:mem-1",
                data = {type = "extension", event_name = "bee.carrier.memory", event_revision = "1",
                    payload_json = '{"key":"summary","value":"persisted facts"}'}}}
            local committed = harness.value(carrier:call("carrier_commit", {thread_id = thread_id, idempotency_key = harness.key(), attempt_id = harness.attempt(thread_id, "t1"), carrier_epoch = 1,
                expected_revision = 0, checkpoint = checkpoint(1), records = {mem}}))
            test.eq(committed.checkpoint_revision, 1)
            test.eq(#committed.records, 1)
            test.is_false(committed.records[1].replayed)
            local page = harness.value(carrier:call("read_after", {thread_id = thread_id, cursor = 0, filter = {kinds = {"observation"}}}))
            local records = harness.objects(page.records, 64)
            local observed = assert(records[#records])
            test.eq(observed.source, "bee")
            test.eq(observed.body.data.event_name, "bee.carrier.memory")
            test.eq(observed.body.data.payload_json, '{"key":"summary","value":"persisted facts"}')
            local recovered = harness.value(carrier:call("carrier_checkpoint", {thread_id = thread_id, attempt_id = harness.attempt(thread_id, "t1")}))
            test.eq(recovered.carrier_epoch, 1)
            test.eq(recovered.checkpoint_revision, 1)
        end)
    end)
end
return test.run_cases(define_tests)

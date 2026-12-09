-- MIT. Continuation comes from a successful owner receipt and native session.
local checkpoint_types = require("checkpoint_types")
local test = require("test")
local configuration = require("configuration")
local placement_profiles = require("placement_profiles")
local bounds = require("bounds")
local continuation = require("continuation")
local checkpoint = require("checkpoint")
local hook_records = require("hook_records")
local codex = require("codex")
local claude = require("claude")
local machine = require("machine")
local catalog = require("catalog")
local hooks = require("hooks")
local interrupted = require("interrupted")
local placement_fixture = require("placement_fixture")
local PLACEMENT = placement_fixture.resolve()
local PLACEMENT_METHODS = PLACEMENT.methods
-- dispatched: the request the shared dispatch method reads, after it checks
-- that the host named the binding's descriptor.
local function dispatched(input: unknown): {[string]: unknown}
    local request: {[string]: unknown} = {}
    for key, value in pairs(assert(bounds.object(input))) do request[key] = value end
    test.eq(request.descriptor_ref, "bee.drivers.claude.descriptor:cli")
    request.descriptor_ref = nil
    return request
end
local function observation(sequence: integer, session: string, binding: string, ambiguous: boolean, attempt: string): {[string]: unknown}
    local batch, err = hook_records.batch(binding, nil, {{event_id = "event:" .. tostring(sequence), event = "SessionStart",
        occurrence = "session:" .. session, ambiguous = ambiguous, provenance = "fixture", sequence = sequence,
        fields = {event = "SessionStart", session_id = session, source = "resume"}}})
    if not batch then error(tostring(err)) end
    return {schema_revision = "bee.thread-record@1", record_id = "record:" .. tostring(sequence), thread_id = "thread",
        sequence = sequence, recorded_at = "2026-09-12T10:00:00.000Z", kind = "observation", producer_id = "alice", source = "bee",
        action_id = "action", attempt_id = attempt, body = batch.records[1].body}
end
local function tool_observation(sequence: integer, session: string, binding: string, event: string): {[string]: unknown}
    local fields: {[string]: unknown} = {event = event, session_id = session, tool_use_id = "tool:" .. tostring(sequence), tool_name = "provider_maintenance"}
    local batch, err = hook_records.batch(binding, nil, {{event_id = "event:" .. tostring(sequence), event = event,
        occurrence = "tool:" .. tostring(sequence), ambiguous = false, provenance = "fixture", sequence = sequence, fields = fields}})
    if not batch then error(tostring(err)) end
    return {schema_revision = "bee.thread-record@1", record_id = "record:" .. tostring(sequence), thread_id = "thread",
        sequence = sequence, recorded_at = "2026-09-12T10:00:00.000Z", kind = "observation", producer_id = "alice", source = "bee",
        action_id = "action", attempt_id = "previous", body = batch.records[1].body}
end
local function turn_observation(sequence: integer, session: string, binding: string, event: string): {[string]: unknown}
    local batch, err = hook_records.batch(binding, nil, {{event_id = "event:" .. tostring(sequence), event = event,
        occurrence = "turn:" .. tostring(sequence), ambiguous = true, provenance = "fixture", sequence = sequence,
        fields = {event = event, session_id = session}}})
    if not batch then error(tostring(err)) end
    return {schema_revision = "bee.thread-record@1", record_id = "record:" .. tostring(sequence), thread_id = "thread",
        sequence = sequence, recorded_at = "2026-09-12T10:00:00.000Z", kind = "observation", producer_id = "alice", source = "bee",
        action_id = "action", attempt_id = "previous", body = batch.records[1].body}
end
local function define_tests()
    test.describe("Native harness continuation", function()
        test.it("uses the committed provider resume reference and refuses a mismatched or unfinished predecessor", function()
            local point = checkpoint.new({binding_ref = "driver:binding", binding_digest = "binding-digest", profile_id = "batch", profile_digest = "profile-digest"}, 1)
            point.retained_session_ref = "session"
            point.output = "complete"
            point.terminal = {outcome = "succeeded", resume_ref = "native-session"}
            local stored: {[string]: unknown} = {attempt_id = "previous", action_id = "action", attempt_state = "ended", attempt_outcome = "succeeded", placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}
            local attempt: {[string]: unknown} = {attempt_id = "previous", action_id = "action", owner_id = "alice", session_ref = "session", execution_state = "exited"}
            local placement_calls = 0
            local function call(target: string, input: unknown): (unknown, string?)
                if target == "bee.threads.binding:checkpoint" then return {ok = true, value = stored}, nil end
                test.eq(target, PLACEMENT_METHODS.status)
                placement_calls = placement_calls + 1
                return {ok = true, value = {attempt = attempt}}, nil
            end
            local request: continuation.Request = {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", previous_attempt_id = "previous", session_ref = "session",
                binding_ref = "driver:binding", binding_digest = "binding-digest", profile_id = "batch", profile_digest = "profile-digest",
                placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS}
            local resumed, err = continuation.resolve(call, request)
            test.is_nil(err)
            test.eq(resumed, "native-session")
            test.eq(placement_calls, 1)
            stored.placement_binding_digest = nil
            test.is_nil(continuation.resolve(call, request))
            test.eq(placement_calls, 1, "missing historical placement digest is rejected before status")
            stored.placement_binding_digest = PLACEMENT.binding_digest
            stored.placement_binding = "example.placement:binding"
            test.is_nil(continuation.resolve(call, request))
            test.eq(placement_calls, 1, "placement mismatch is rejected before status")
            stored.placement_binding = PLACEMENT.binding_id
            for _, state in ipairs({"prepared", "running"}) do
                stored.attempt_state = state
                test.is_nil(continuation.resolve(call, request))
            end
            stored.attempt_state = "ended"
            for _, outcome in ipairs({"failed", "cancelled", "uncertain"}) do
                stored.attempt_outcome = outcome
                test.is_nil(continuation.resolve(call, request))
            end
            stored.attempt_outcome = "succeeded"
            stored.action_id = "foreign"
            test.is_nil(continuation.resolve(call, request))
            stored.action_id = "action"
            point.binding_digest = "replacement-driver"
            test.is_nil(continuation.resolve(call, request))
            point.binding_digest = "binding-digest"
            point.retained_session_ref = "other-session"
            test.is_nil(continuation.resolve(call, request))
            point.retained_session_ref = "session"
            point.output = "open"
            test.eq(continuation.resolve(call, request), "native-session")
            test.eq(point.output, "open")
            point.output = "complete"
            point.terminal = {outcome = "succeeded"}
            test.is_nil(continuation.resolve(call, request))
            point.terminal = {outcome = "succeeded", resume_ref = "native-session"}
            attempt.owner_id = "bob"
            test.is_nil(continuation.resolve(call, request))
            attempt.owner_id = "alice"
            attempt.execution_state = "running"
            test.is_nil(continuation.resolve(call, request))
        end)
        test.it("resolves an ended window from committed hook pages without claiming a successful turn", function()
            local point = checkpoint.new({binding_ref = "driver:binding", binding_digest = "binding-digest", profile_id = "window",
                profile_digest = "profile-digest", gateway_binding = "old-binding"}, 1)
            point.retained_session_ref = "session"
            local stored: {[string]: unknown} = {attempt_id = "previous", action_id = "action", attempt_state = "ended", attempt_outcome = "cancelled", placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}
            local attempt: {[string]: unknown} = {attempt_id = "previous", action_id = "action", owner_id = "alice", session_ref = "session",
                execution_state = "exited", cleanup_state = "complete"}
            local rows: {unknown} = {observation(1025, "provider-session", "old-binding", false, "previous"),
                observation(1026, "unrelated-session", "other-binding", false, "other-attempt"),
                observation(1027, "provider-session", "old-binding", true, "previous")}
            local foreign = observation(1028, "forged-session", "old-binding", false, "previous")
            foreign.producer_id = "another-member"
            rows[#rows + 1] = foreign
            local scanned = 1028
            local more = false
            local denied = false
            local reads = 0
            local cleanup_calls = 0
            local cleanup_reply: unknown = {ok = false, error = {code = "CONFLICT"}}
            local function call(target: string, input: unknown): (unknown, string?)
                if target == "bee.threads.binding:checkpoint" then return {ok = true, value = stored}, nil end
                if target == PLACEMENT_METHODS.status then return {ok = true, value = {attempt = attempt, private_home = true}}, nil end
                if target == PLACEMENT_METHODS.cleanup then
                    test.eq((assert(bounds.object(input))).attempt_id, "previous")
                    cleanup_calls = cleanup_calls + 1
                    return cleanup_reply, nil
                end
                test.eq(target, "bee.threads.binding:read_after")
                reads = reads + 1
                if denied then return {ok = false, error = {code = "DENIED"}}, nil end
                local request = assert(bounds.object(input))
                test.eq(request.thread_id, "thread")
                test.eq(request.limit, 64)
                local filter = assert(bounds.object(request.filter))
                test.eq(filter.action_id, "action")
                if request.cursor == 0 then return {ok = true, value = {records = {}, scanned_through = 1024, has_more = true}}, nil end
                test.eq(request.cursor, 1024)
                return {ok = true, value = {records = rows, scanned_through = scanned, has_more = more}}, nil
            end
            local request: continuation.Request = {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice",
                previous_attempt_id = "previous", session_ref = "session", binding_ref = "driver:binding", binding_digest = "binding-digest",
                profile_id = "window", profile_digest = "profile-digest", placement_binding_ref = PLACEMENT.binding_id,
                placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS}
            stored.attempt_state = "running"
            attempt.execution_state = "running"
            local inspected = continuation.inspect_window(call, request, false)
            test.is_true(inspected ~= nil)
            test.eq(cleanup_calls, 0, "inspection never cleans a live process")
            test.eq(reads, 0, "inspection does not scan observations")
            test.is_nil(continuation.resolve_window(call, request))
            attempt.owner_id = "foreign"
            test.is_nil(continuation.inspect_window(call, request, false))
            attempt.owner_id = "alice"
            stored.open_turn_id = "live-turn"
            test.is_nil(continuation.inspect_window(call, request, false))
            stored.open_turn_id = nil
            stored.attempt_state = "ended"
            attempt.execution_state = "exited"
            local initial_resume, initial_error, initial_private_home = continuation.resolve_window(call, request)
            test.eq(initial_resume, "provider-session")
            test.is_nil(initial_error)
            test.eq(initial_private_home, true)
            test.eq(reads, 2)
            -- Reviewing a new implementation never rewrites historical pins.
            -- Automatic restore still refuses that same changed preparation.
            stored.placement_binding_digest = nil
            test.is_nil(continuation.resolve_window(call, request))
            request.reauthorize = true
            test.eq(continuation.resolve_window(call, request), "provider-session")
            test.is_nil(stored.placement_binding_digest)
            stored.placement_binding_digest = string.rep("a", 64)
            test.eq(continuation.resolve_window(call, request), "provider-session")
            stored.placement_binding = "other:placement"
            test.is_nil(continuation.resolve_window(call, request))
            stored.placement_binding = PLACEMENT.binding_id
            attempt.execution_state = "running"
            test.is_nil(continuation.resolve_window(call, request))
            attempt.execution_state = "exited"
            attempt.owner_id = "foreign"
            test.is_nil(continuation.resolve_window(call, request))
            attempt.owner_id = "alice"
            attempt.session_ref = "other-session"
            test.is_nil(continuation.resolve_window(call, request))
            attempt.session_ref = "session"
            request.profile_digest = "other-profile"
            test.eq(continuation.resolve_window(call, request), "provider-session")
            request.reauthorize = false
            test.is_nil(continuation.resolve_window(call, request))
            request.reauthorize = true
            request.profile_id = "other-window"
            test.is_nil(continuation.resolve_window(call, request))
            request.profile_id = "window"
            request.binding_digest = "other-binding-digest"
            test.eq(continuation.resolve_window(call, request), "provider-session")
            request.binding_ref = "other:binding"
            test.is_nil(continuation.resolve_window(call, request))
            request.binding_ref = "driver:binding"
            request.binding_digest = "binding-digest"
            request.profile_digest = "profile-digest"
            request.reauthorize = false
            stored.placement_binding_digest = PLACEMENT.binding_digest
            test.eq(stored.attempt_outcome, "cancelled")
            test.is_nil(point.terminal)
            test.is_nil(continuation.resolve(call, request))
            stored.attempt_outcome = "uncertain"
            test.eq(continuation.resolve_window(call, request), "provider-session")
            test.eq(stored.attempt_outcome, "uncertain")
            local saved_private_home = true
            local original_call = call
            -- A window whose previous session never began a conversation
            -- names that exact condition with the session's home, so the
            -- next window starts a new conversation in the same session.
            local saved_rows = rows
            rows = {}
            local unresumable, unresumable_error, unresumable_home = continuation.resolve_window(call, request)
            test.is_nil(unresumable)
            test.eq(unresumable_error, continuation.NO_CONVERSATION)
            test.eq(unresumable_home, true)
            -- A resumed window that ended before its agent reported a hook
            -- still continued the conversation it was started with.
            point.conversation_ref = "resumed-session"
            test.eq(continuation.resolve_window(call, request), "resumed-session")
            rows = saved_rows
            test.eq(continuation.resolve_window(call, request), "provider-session")
            point.conversation_ref = nil
            local function missing_home(target: string, input: unknown): (unknown, string?)
                if target == PLACEMENT_METHODS.status and saved_private_home then
                    return {ok = true, value = {attempt = attempt}}, nil
                end
                return original_call(target, input)
            end
            test.is_nil(continuation.resolve_window(missing_home, request))
            saved_private_home = false
            -- A resume inside the window moves it to the resumed conversation.
            rows = {observation(1025, "provider-session", "old-binding", false, "previous"),
                observation(1026, "different-session", "old-binding", true, "previous")}
            test.eq(continuation.resolve_window(call, request), "different-session")
            rows = {observation(1025, "provider-session", "old-binding", false, "previous"),
                observation(1026, "different-session", "old-binding", true, "previous"),
                turn_observation(1027, "different-session", "old-binding", "UserPromptSubmit")}
            scanned = 1027
            test.eq(continuation.resolve_window(call, request), "different-session")
            -- A turn that reports another conversation than the one started is refused.
            rows = {observation(1025, "provider-session", "old-binding", false, "previous"),
                turn_observation(1026, "different-session", "old-binding", "UserPromptSubmit")}
            test.is_nil(continuation.resolve_window(call, request))
            rows = {observation(1025, "provider-session", "old-binding", false, "previous"),
                observation(1027, "provider-session", "old-binding", true, "previous")}
            table.insert(rows, 2, tool_observation(1026, "provider-maintenance-session", "old-binding", "PreToolUse"))
            scanned = 1027
            test.eq(continuation.resolve_window(call, request), "provider-session")
            rows = {observation(1025, "provider-session", "old-binding", false, "previous"),
                observation(1027, "provider-session", "old-binding", true, "previous")}
            denied = true
            test.is_nil(continuation.resolve_window(call, request))
            denied = false
            for _, state in ipairs({"pending", "uncertain"}) do
                attempt.cleanup_state = state
                local before = cleanup_calls
                test.is_nil(continuation.resolve_window(call, request))
                test.eq(cleanup_calls, before + 1)
            end
            local cleaned: {[string]: unknown} = {attempt_id = "previous", action_id = "action", owner_id = "alice",
                session_ref = "session", execution_state = "exited", cleanup_state = "complete"}
            cleanup_reply = {ok = true, value = cleaned}
            test.eq(continuation.resolve_window(call, request), "provider-session")
            for _, field in ipairs({"attempt_id", "action_id", "owner_id", "session_ref", "execution_state", "cleanup_state"}) do
                local original = cleaned[field]
                cleaned[field] = "foreign"
                test.is_nil(continuation.resolve_window(call, request))
                cleaned[field] = original
            end
            -- A window with no conversation is cleaned up like any ended
            -- window, since the next one starts afresh in the same session.
            local before_fresh = cleanup_calls
            rows = {}
            local fresh, fresh_error = continuation.resolve_window(call, request)
            test.is_nil(fresh)
            test.eq(fresh_error, continuation.NO_CONVERSATION)
            test.eq(cleanup_calls, before_fresh + 1, "an ended window is cleaned up before a fresh conversation")
            local before_invalid = cleanup_calls
            rows = {observation(1025, "provider-session", "old-binding", false, "previous")}
            attempt.owner_id = "foreign"
            test.is_nil(continuation.resolve_window(call, request))
            test.eq(cleanup_calls, before_invalid, "no cleanup of another owner's attempt")
            attempt.owner_id = "alice"
            attempt.execution_state = "running"
            test.is_nil(continuation.resolve_window(call, request))
            test.eq(cleanup_calls, before_invalid, "no cleanup of a live attempt")
            attempt.cleanup_state = "complete"
            attempt.execution_state = "running"
            test.is_nil(continuation.resolve_window(call, request))
            attempt.execution_state = "exited"
            attempt.owner_id = "foreign"
            test.is_nil(continuation.resolve_window(call, request))
            attempt.owner_id = "alice"
            point.profile_digest = "changed"
            test.is_nil(continuation.resolve_window(call, request))
            point.profile_digest = "profile-digest"
            point.retained_session_ref = "foreign-session"
            test.is_nil(continuation.resolve_window(call, request))
            point.retained_session_ref = "session"
            stored.action_id = "foreign-action"
            test.is_nil(continuation.resolve_window(call, request))
            stored.action_id = "action"
            stored.open_turn_id = "open-turn"
            test.is_nil(continuation.resolve_window(call, request))
            stored.open_turn_id = nil
            rows = {observation(1025, "different", "old-binding", false, "previous"), observation(1026, "provider-session", "old-binding", false, "previous")}
            test.eq(continuation.resolve_window(call, request), "provider-session")
            rows = {observation(1025, "provider-session", "new-binding", false, "previous")}
            test.is_nil(continuation.resolve_window(call, request))
            rows = {observation(1025, "provider-session", "old-binding", true, "previous")}
            test.eq(continuation.resolve_window(call, request), "provider-session")
            rows = {foreign}
            test.is_nil(continuation.resolve_window(call, request))
            rows = {}
            test.is_nil(continuation.resolve_window(call, request))
            scanned, more = 1024, true
            test.is_nil(continuation.resolve_window(call, request))
            scanned, more = 1027, false
            rows = {observation(1028, "provider-session", "old-binding", false, "previous")}
            test.is_nil(continuation.resolve_window(call, request))
        end)
        test.it("starts afresh after a previous attempt the thread never recorded, with nothing to recover", function()
            local calls: {string} = {}
            local function never_recorded(target: string, input: unknown): (unknown, string?)
                calls[#calls + 1] = target
                if target == "bee.threads.binding:checkpoint" then return {ok = false, error = {code = "NOT_FOUND", message = "attempt does not exist"}}, nil end
                return nil, "unexpected target " .. target
            end
            local request: continuation.Request = {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice",
                previous_attempt_id = "admitted-never-started", session_ref = "session", binding_ref = "driver:binding", binding_digest = "binding-digest",
                profile_id = "window", profile_digest = "profile-digest", placement_binding_ref = PLACEMENT.binding_id,
                placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS}
            local resumed, resume_error = continuation.resolve_window(never_recorded, request)
            test.is_nil(resumed)
            test.eq(resume_error, continuation.NEVER_RECORDED)
            local recovered, recover_error = interrupted.recover(request, never_recorded)
            test.is_true(recovered, tostring(recover_error))
            for _, target in ipairs(calls) do test.eq(target, "bee.threads.binding:checkpoint") end
            local function denied(target: string, input: unknown): (unknown, string?)
                return {ok = false, error = {code = "DENIED", message = "caller is not a member of the thread"}}, nil
            end
            local refused, refused_error = continuation.resolve_window(denied, request)
            test.is_nil(refused)
            test.neq(refused_error, continuation.NEVER_RECORDED)
            test.is_false((interrupted.recover(request, denied)))
        end)
        test.it("opens a new conversation in the session after a previous window whose child never started", function()
            local point = checkpoint.new({binding_ref = "driver:binding", binding_digest = "binding-digest", profile_id = "window",
                profile_digest = "profile-digest", gateway_binding = "old-binding"}, 1)
            point.retained_session_ref = "session"
            local stored: {[string]: unknown} = {attempt_id = "previous", action_id = "action", attempt_state = "ended", attempt_outcome = "failed",
                placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}
            local attempt: {[string]: unknown} = {attempt_id = "previous", action_id = "action", owner_id = "alice", session_ref = "session",
                execution_state = "start_failed", cleanup_state = "pending"}
            local cleanups = 0
            local function call(target: string, input: unknown): (unknown, string?)
                if target == "bee.threads.binding:checkpoint" then return {ok = true, value = stored}, nil end
                if target == PLACEMENT_METHODS.status then return {ok = true, value = {attempt = attempt, private_home = false}}, nil end
                if target == PLACEMENT_METHODS.cleanup then
                    cleanups = cleanups + 1
                    local cleaned: {[string]: unknown} = {}
                    for name, value in pairs(attempt) do cleaned[name] = value end
                    cleaned.cleanup_state = "complete"
                    return {ok = true, value = cleaned}, nil
                end
                if target == "bee.threads.binding:read_after" then
                    return {ok = true, value = {records = {}, scanned_through = 0, has_more = false}}, nil
                end
                return nil, "unexpected target " .. target
            end
            local request: continuation.Request = {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice",
                previous_attempt_id = "previous", session_ref = "session", binding_ref = "driver:binding", binding_digest = "binding-digest",
                profile_id = "window", profile_digest = "profile-digest", placement_binding_ref = PLACEMENT.binding_id,
                placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS}
            local resumed, resume_error = continuation.resolve_window(call, request)
            test.is_nil(resumed)
            test.eq(resume_error, continuation.NO_CONVERSATION)
            test.eq(cleanups, 1, "the never-started attempt is cleaned before a replacement")
            attempt.cleanup_state = "complete"
            local again, again_error = continuation.resolve_window(call, request)
            test.is_nil(again)
            test.eq(again_error, continuation.NO_CONVERSATION)
            test.eq(cleanups, 1)
            attempt.cleanup_state = "pending"
            local function refused_cleanup(target: string, input: unknown): (unknown, string?)
                if target == PLACEMENT_METHODS.cleanup then return {ok = false, error = {code = "CONFLICT", message = "cleanup refused"}}, nil end
                return call(target, input)
            end
            local refused, refused_error = continuation.resolve_window(refused_cleanup, request)
            test.is_nil(refused)
            test.neq(refused_error, continuation.NO_CONVERSATION)
        end)
        test.it("settles a window attempt that never started and resumes the conversation of the attempt before it", function()
            local point = checkpoint.new({binding_ref = "driver:binding", binding_digest = "binding-digest", profile_id = "window",
                profile_digest = "profile-digest", gateway_binding = "old-binding"}, 1)
            point.retained_session_ref = "session"
            local earlier: {[string]: unknown} = {attempt_id = "earlier", action_id = "action", attempt_state = "ended", attempt_outcome = "cancelled",
                placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}
            local orphan: {[string]: unknown} = {attempt_id = "previous", action_id = "action", attempt_state = "prepared", carrier_epoch = 1,
                checkpoint_revision = 0, placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                placement_attempt_id = "previous"}
            local placed: {[string]: unknown}? = nil
            local receipts: {{[string]: unknown}} = {}
            local stops = 0
            local function receipt_record(sequence: integer, attempt: string): {[string]: unknown}
                return {schema_revision = "bee.thread-record@1", record_id = "receipt:" .. tostring(sequence), thread_id = "thread",
                    sequence = sequence, recorded_at = "2026-09-12T10:00:00.000Z", kind = "receipt", producer_id = "alice", source = "bee",
                    action_id = "action", attempt_id = attempt, body = {scope = "attempt", outcome = "failed", evidence_refs = {},
                        error = {code = "fixture", message = "settled", retryable = false}}}
            end
            local function call(target: string, input: unknown): (unknown, string?)
                local request = assert(bounds.object(input))
                if target == "bee.threads.binding:checkpoint" then
                    return {ok = true, value = request.attempt_id == "earlier" and earlier or orphan}, nil
                end
                if target == "bee.threads.binding:claim" then
                    test.eq(request.attempt_id, "previous")
                    return {ok = true, value = {attempt_id = "previous", action_id = "action", carrier_epoch = 2, checkpoint_revision = 0}}, nil
                end
                if target == "bee.threads.binding:receipt" then
                    receipts[#receipts + 1] = request
                    orphan.attempt_state = "ended"
                    return {ok = true, value = {}}, nil
                end
                if target == PLACEMENT_METHODS.status then
                    if request.attempt_id == "previous" then
                        if placed then return {ok = true, value = {attempt = placed, liveness = {observed = false, at = "2026-09-12T10:00:00.000Z", detail = "fixture"}}}, nil end
                        return {ok = false, error = {code = "NOT_FOUND", message = "attempt is not recorded"}}, nil
                    end
                    return {ok = true, value = {attempt = {attempt_id = "earlier", action_id = "action", owner_id = "alice", session_ref = "session",
                        execution_state = "exited", cleanup_state = "complete"}, private_home = false}}, nil
                end
                if target == PLACEMENT_METHODS.stop then stops = stops + 1; return {ok = true, value = {}}, nil end
                if target == "bee.threads.binding:read_after" then
                    local filter = assert(bounds.object(request.filter))
                    local kinds = filter.kinds
                    if type(kinds) == "table" and kinds[1] == "receipt" then
                        local rows: {unknown} = {receipt_record(5, "earlier")}
                        if orphan.attempt_state == "ended" then rows[#rows + 1] = receipt_record(9, "previous") end
                        return {ok = true, value = {records = rows, scanned_through = 9, has_more = false}}, nil
                    end
                    return {ok = true, value = {records = {observation(3, "provider-session", "old-binding", false, "earlier")},
                        scanned_through = 9, has_more = false}}, nil
                end
                return nil, "unexpected target " .. target
            end
            local request: continuation.Request = {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice",
                previous_attempt_id = "previous", session_ref = "session", binding_ref = "driver:binding", binding_digest = "binding-digest",
                profile_id = "window", profile_digest = "profile-digest", placement_binding_ref = PLACEMENT.binding_id,
                placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS}
            local recovered, recover_error = interrupted.recover(request, call)
            test.is_true(recovered, tostring(recover_error))
            test.eq(#receipts, 1)
            test.eq(receipts[1].attempt_id, "previous")
            test.eq(receipts[1].carrier_epoch, 2)
            test.eq((assert(bounds.object(receipts[1].receipt))).outcome, "failed")
            test.eq(continuation.resolve_window(call, request), "provider-session")
            test.is_true((interrupted.recover(request, call)))
            test.eq(#receipts, 1, "a settled attempt is settled once")

            orphan.attempt_state = "prepared"
            placed = {attempt_id = "previous", action_id = "action", owner_id = "alice", owner_incarnation = 1, request_digest = string.rep("b", 64),
                execution_state = "running", cleanup_state = "pending", capability = "process_group", required_cleanup = "process_group",
                exit_observation = "independent", attachment_generation = 1, evidence_count = 1, created_at = "2026-09-12T10:00:00.000Z",
                updated_at = "2026-09-12T10:00:00.000Z"}
            local running, running_error = interrupted.recover(request, call)
            test.is_false(running)
            test.eq(running_error, "its earlier agent process may still be running on this machine")
            test.eq(#receipts, 1, "a started placement is never settled as never started")
            test.eq(stops, 1, "recovery asks a started placement to stop")
        end)
        test.it("resumes interrupted hooks with historical pins after implementation review", function()
            local point = checkpoint.new({binding_ref = "driver:binding", binding_digest = "historical-binding",
                profile_id = "window", profile_digest = "historical-profile", plan_digest = "historical-plan",
                gateway_binding = "historical-gateway"}, 1)
            point.retained_session_ref = "session"
            local stored: {[string]: unknown} = {attempt_id = "previous", action_id = "action", attempt_state = "running",
                placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}
            local attempt: {[string]: unknown} = {attempt_id = "previous", action_id = "action", owner_id = "alice",
                session_ref = "session", execution_state = "exited", cleanup_state = "complete"}
            local receipt: {[string]: unknown}? = nil
            local captured: hooks.Config? = nil
            local function fake_call(target: string, input: unknown): (unknown, string?)
                if target == "bee.threads.binding:checkpoint" then return {ok = true, value = stored}, nil end
                if target == PLACEMENT_METHODS.status then return {ok = true, value = {attempt = attempt, private_home = true}}, nil end
                if target == PLACEMENT_METHODS.reconcile then return {ok = true, value = attempt}, nil end
                if target == "bee.threads.binding:claim" then
                    return {ok = true, value = {attempt_id = "previous", action_id = "action", carrier_epoch = 2,
                        checkpoint_revision = 1, checkpoint = point}}, nil
                end
                if target == "bee.threads.binding:receipt" then
                    receipt = assert(bounds.object(input))
                    return {ok = true, value = {}}, nil
                end
                return nil, "unexpected recovery target " .. target
            end
            local function fake_resume(config: hooks.Config, recovered: checkpoint_types.Checkpoint?, revision: integer): (hooks.State?, string?)
                captured = config
                local disabled: hooks.Config = {thread_id = config.thread_id, attempt_id = config.attempt_id, epoch = config.epoch,
                    binding_ref = config.binding_ref, binding_digest = config.binding_digest, profile_id = config.profile_id,
                    profile_digest = config.profile_digest, plan_digest = config.plan_digest, session_ref = config.session_ref,
                    gateway_binding = nil, hooks_enabled = false, drain_ms = config.drain_ms, decoder = config.decoder}
                local state = hooks.new(disabled)
                state.started = true
                return state, nil
            end
            local recovered, recover_error = interrupted.recover({thread_id = "thread", action_id = "action", attempt_id = "next",
                    owner_id = "alice", previous_attempt_id = "previous", session_ref = "session", binding_ref = "driver:binding",
                    binding_digest = "current-binding", profile_id = "window", profile_digest = "current-profile",
                    placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                    placement_methods = PLACEMENT_METHODS, reauthorize = true}, fake_call, fake_resume)
            if not recovered then error(tostring(recover_error)) end
            if not captured then error("hooks.resume was not called") end
            attempt.execution_state = "uncertain"
            local unproven, unproven_error = interrupted.recover({thread_id = "thread", action_id = "action", attempt_id = "next",
                    owner_id = "alice", previous_attempt_id = "previous", session_ref = "session", binding_ref = "driver:binding",
                    binding_digest = "current-binding", profile_id = "window", profile_digest = "current-profile",
                    placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                    placement_methods = PLACEMENT_METHODS, reauthorize = true}, fake_call, fake_resume)
            test.is_false(unproven)
            test.eq(unproven_error, "its earlier agent process may still be running on this machine")
            attempt.execution_state = "exited"
            test.eq(captured.binding_ref, "driver:binding")
            test.eq(captured.binding_digest, "historical-binding")
            test.eq(captured.profile_id, "window")
            test.eq(captured.profile_digest, "historical-profile")
            test.eq(captured.plan_digest, "historical-plan")
            test.eq(captured.gateway_binding, "historical-gateway")
            test.eq(receipt and (assert(bounds.object(receipt))).attempt_id, "previous")
        end)
        test.it("pins the resolved resume context in the configuration sent to placement", function()
            local snapshot = assert(catalog.snapshot())
            local binding_digest, profile_digest = "", ""
            for _, binding in ipairs(snapshot.bindings) do
                if binding.binding_id == "bee.drivers.claude.binding:binding" then
                    binding_digest, profile_digest = binding.binding_digest.entry, binding.profile_digest.entry
                end
            end
            local point = checkpoint.new({binding_ref = "bee.drivers.claude.binding:binding", binding_digest = binding_digest,
                profile_id = "batch", profile_digest = profile_digest}, 1)
            point.retained_session_ref = "session"
            point.terminal = {outcome = "succeeded", resume_ref = "provider-session"}
            local io: machine.IO = {
                call = function(target: string, input: unknown): (unknown, string?)
                    if target == "bee.threads.binding:checkpoint" then
                        return {ok = true, value = {attempt_id = "previous", action_id = "action", attempt_state = "ended", attempt_outcome = "succeeded",
                            placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}}, nil
                    elseif target == PLACEMENT_METHODS.status then
                        return {ok = true, value = {private_home = true, attempt = {attempt_id = "previous", action_id = "action", owner_id = "alice",
                            session_ref = "session", execution_state = "exited", cleanup_state = "complete"}}}, nil
                    elseif target == PLACEMENT_METHODS.measure_executable then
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
            local planned = assert(machine.plan(io, {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", owner_incarnation = 1,
                binding_ref = "bee.drivers.claude.binding:binding", profile_id = "batch", brief = "Next turn", policy_ref = "bee.tests.harness:fixture_policy",
                placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                resources = {{name = "session", grant_ref = "session", root_ref = "fixture:session", subpath = "", access = "write", purpose = "session"}},
                environment = {}, previous_attempt_id = "previous", session_ref = "session"}))
            test.eq(planned.placement_request.configuration_context, "resume")
            test.eq(planned.placement_request.configuration_digest, assert(configuration.digest(planned.binding.binding_id,
                {placement = assert(placement_profiles.placement(nil)), option_values = planned.policy.prepare_options, context = "resume", fixture = true}, assert(planned.binding.methods.configure))))
        end)
        test.it("pins the executable content in the plan digest and carries the file identity only to placement", function()
            local snapshot = assert(catalog.snapshot())
            local binding_digest, profile_digest = "", ""
            for _, binding in ipairs(snapshot.bindings) do
                if binding.binding_id == "bee.drivers.claude.binding:binding" then
                    binding_digest, profile_digest = binding.binding_digest.entry, binding.profile_digest.entry
                end
            end
            local point = checkpoint.new({binding_ref = "bee.drivers.claude.binding:binding", binding_digest = binding_digest,
                profile_id = "batch", profile_digest = profile_digest}, 1)
            point.retained_session_ref = "session"
            point.terminal = {outcome = "succeeded", resume_ref = "provider-session"}
            local function plan_with(identity: {[string]: unknown}?): machine.Plan
                local io: machine.IO = {
                    call = function(target: string, input: unknown): (unknown, string?)
                        if target == "bee.threads.binding:checkpoint" then
                            return {ok = true, value = {attempt_id = "previous", action_id = "action", attempt_state = "ended", attempt_outcome = "succeeded",
                                placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}}, nil
                        elseif target == PLACEMENT_METHODS.status then
                            return {ok = true, value = {private_home = true, attempt = {attempt_id = "previous", action_id = "action", owner_id = "alice",
                                session_ref = "session", execution_state = "exited", cleanup_state = "complete"}}}, nil
                        elseif target == PLACEMENT_METHODS.measure_executable then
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
                return assert(machine.plan(io, {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", owner_incarnation = 1,
                    binding_ref = "bee.drivers.claude.binding:binding", profile_id = "batch", brief = "Next turn", policy_ref = "bee.tests.harness:selection_policy",
                    placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest,
                    resources = {{name = "session", grant_ref = "session", root_ref = "fixture:session", subpath = "", access = "write", purpose = "session"}},
                    environment = {}, previous_attempt_id = "previous", session_ref = "session"}))
            end
            local hashed = plan_with(nil)
            local identified = plan_with({dev = "2049", ino = "77", size = 4096, ctime_ns = "1700000000000000000", mtime_ns = "1700000000000000000"})
            test.eq(identified.plan_digest, hashed.plan_digest)
            test.is_nil((assert(hashed.placement_request.executable)).identity)
            local carried = assert((assert(identified.placement_request.executable)).identity)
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
            local snapshot, snapshot_error = catalog.snapshot()
            if not snapshot then error(tostring(snapshot_error)) end
            local binding_digest, profile_digest = "", ""
            for _, binding in ipairs(snapshot.bindings) do
                if binding.binding_id == "bee.drivers.claude.binding:binding" then
                    binding_digest, profile_digest = binding.binding_digest.entry, binding.profile_digest.entry
                end
            end
            test.is_true(binding_digest ~= "")
            local point = checkpoint.new({binding_ref = "bee.drivers.claude.binding:binding", binding_digest = binding_digest,
                profile_id = "window", profile_digest = profile_digest, gateway_binding = "old-binding"}, 1)
            point.retained_session_ref = "session"
            local calls = 0
            local dispatched = 0
            local io: machine.IO = {
                call = function(target: string, input: unknown): (unknown, string?)
                    calls = calls + 1
                    if target == "bee.threads.binding:checkpoint" then
                        return {ok = true, value = {attempt_id = "previous", action_id = "action", attempt_state = "ended", attempt_outcome = "cancelled", placement_binding = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, checkpoint = point}}, nil
                    elseif target == PLACEMENT_METHODS.status then
                        return {ok = true, value = {private_home = true, attempt = {attempt_id = "previous", action_id = "action", owner_id = "alice",
                            session_ref = "session", execution_state = "exited", cleanup_state = "complete"}}}, nil
                    elseif target == "bee.threads.binding:read_after" then
                        return {ok = true, value = {records = {observation(1, "provider-session", "old-binding", false, "previous")}, scanned_through = 1, has_more = false}}, nil
                    end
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
            local request: machine.Request = {thread_id = "thread", action_id = "action", attempt_id = "next", owner_id = "alice", owner_incarnation = 1,
                binding_ref = "bee.drivers.claude.binding:binding", profile_id = "window", brief = "", policy_ref = "bee.tests.harness:fixture_policy",
                placement_binding_ref = PLACEMENT.binding_id, placement_binding_digest = PLACEMENT.binding_digest, placement_methods = PLACEMENT_METHODS,
                resources = {}, environment = {}, previous_attempt_id = "previous", session_ref = "session"}
            local planned, err = machine.plan(io, request)
            test.is_nil(planned)
            test.is_true(err ~= nil and err:find("dispatch reached", 1, true) ~= nil)
            test.eq(dispatched, 1)
            calls = 0
            request.brief = "never replay this input"
            local denied, denied_error = machine.plan(io, request)
            test.is_nil(denied)
            test.eq(denied_error, "window continuation cannot replay a brief")
            test.eq(calls, 0)
            test.eq(dispatched, 1)
        end)
    end)
end
return test.run_cases(define_tests)

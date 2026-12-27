-- MIT. Hook delivery of a carrier: one claim at a time is committed and then
-- acknowledged, a failed step leaves its hooks for the next claim, and what
-- was not collected is never called complete.
local test = require("test")
local spec_fixture = require("spec_fixture")
local bounds = require("bounds")
local checkpoint = require("checkpoint")
local stream_json = require("stream_json")
local machine = require("machine")
local part_gateway = require("part_gateway")
type Object = {[string]: unknown}
local GATEWAY = "bee.gateway.binding:"
local COMMIT = "bee.threads.binding:commit"
local function hook(event_id: string, event: string): Object
    return {event_id = event_id, event = event, occurrence = event_id, ambiguous = false, provenance = "fixture", sequence = 1, fields = {event = event, session_id = "conversation"}}
end
-- Gateway keeps its queue as the owner does: a claimed hook is offered again
-- until it is acknowledged.
type Gateway = {queue: {Object}, calls: {string}, refuse: {[string]: string}, lose: string?, sent: {Object}, committed: {string}, now: integer, tick: integer, io: machine.IO}
local function gateway(queue: {Object}): Gateway
    local state: Gateway = {queue = queue, calls = {}, refuse = {}, lose = nil, sent = {}, committed = {}, now = 0, tick = 0, io = nil :: machine.IO}
    state.io = {
        call = function(target: string, value: unknown): (unknown, string?)
            state.calls[#state.calls + 1] = target:match("[^:]+$") or target
            local code = state.refuse[target]
            if code then return {ok = false, error = {code = code, message = "refused"}}, nil end
            local request = assert(bounds.object(value))
            if target == GATEWAY .. "hook_claim" then
                local taken: {Object} = {}
                for index = 1, math.min(2, #state.queue) do taken[index] = state.queue[index] end
                return {ok = true, value = {binding_id = request.binding_id, carrier_epoch = request.carrier_epoch, hooks = taken}}, nil
            elseif target == COMMIT then
                state.sent[#state.sent + 1] = request
                if state.lose == COMMIT then state.lose = nil; return nil, "the answer was lost" end
                for _, record in ipairs(assert(bounds.array(request.records, 64))) do
                    state.committed[#state.committed + 1] = tostring(assert(bounds.object(assert(bounds.object(record)).body)).event_key)
                end
                return {ok = true, value = {attempt_id = request.attempt_id, carrier_epoch = request.carrier_epoch, checkpoint_revision = assert(bounds.integer(request.expected_revision)) + 1}}, nil
            elseif target == GATEWAY .. "hook_ack" then
                for _ in ipairs(assert(bounds.array(request.event_ids, 16))) do table.remove(state.queue, 1) end
                return {ok = true, value = {}}, nil
            end
            return {ok = true, value = {binding_id = request.binding_id, sealed = true}}, nil
        end,
        send = function(_: string, _: string, _: unknown) error("hooks send nothing") end,
        self_pid = function(): string return "carrier" end,
        now_ms = function(): integer state.now = state.now + state.tick; return state.now end,
        key = function(): string return "key" end,
    }
    return state
end
local function carried(): machine.Session
    local spec = spec_fixture.spec({idempotency_key = "key", owner_id = "actor", thread_id = "thread", action_id = "action", attempt_id = "attempt", binding_ref = "binding", profile_id = "window",
        launch = {executable = "codex", argv = {}, environment = {}, readiness = "terminal:attached"}, gateway = {endpoint = "127.0.0.1:1", tools = {}, destination = "TOKEN", hooks = {"SessionStart"}}})
    return {spec = spec, turn_id = "turn", turn_open = false, epoch = 7, revision = 0, checkpoint = checkpoint.new("bind-1"), decoder = stream_json.new(machine.MAX_FRAME_BYTES), normalizer = nil,
        terminal = nil, stream_ended = false, exit = nil, eof = {stdout = false, stderr = false}, runner = nil, settled = nil, recovered = false, output = "open", pending_hint = nil,
        stderr_sequence = 0, last_sequence = {stdout = 0, stderr = 0}, held_from = nil, dropping_stdout = false}
end
local function define_tests()
    test.describe("Hook delivery of a carrier", function()
        test.it("commits each claim before it acknowledges it, until the queue is empty", function()
            local owner, session = gateway({hook("e1", "SessionStart"), hook("e2", "UserPromptSubmit"), hook("e3", "Stop")}), carried()
            local complete, err = part_gateway.drain_hooks(owner.io, session)
            test.is_nil(err)
            test.is_true(complete)
            test.eq(table.concat(owner.calls, ","), "hook_claim,commit,hook_ack,hook_claim,commit,hook_ack,hook_claim")
            test.eq(#owner.committed, 4, "a stop is also a turn signal")
            test.eq(session.revision, 2)
            test.eq(session.activity, "Idle")
            test.is_nil(session.settled, "no hook settles an attempt")
        end)
        test.it("leaves hooks it could not commit or acknowledge to the next claim", function()
            for _, step in ipairs({COMMIT, GATEWAY .. "hook_ack"}) do
                local owner, session = gateway({hook("e1", "SessionStart")}), carried()
                owner.refuse[step] = "INTERNAL"
                local complete, err = part_gateway.drain_hooks(owner.io, session)
                test.is_false(complete)
                test.not_nil(err)
                test.eq(#owner.queue, 1)
                test.is_nil(session.activity, "the person reads only of hooks that were taken")
                owner.refuse[step] = nil
                test.is_true((part_gateway.drain_hooks(owner.io, session)))
                test.eq(#owner.queue, 0)
                test.eq(owner.committed[1], owner.committed[#owner.committed], "a hook committed twice has one key")
                test.eq(session.activity, "Session started")
            end
        end)
        test.it("sends a commit whose answer was lost again exactly as it was", function()
            local owner, session = gateway({hook("e1", "Stop")}), carried()
            owner.lose = COMMIT
            local complete, _, again = part_gateway.drain_hooks(owner.io, session)
            test.is_false(complete)
            test.is_true(again)
            test.eq(session.revision, 0)
            test.is_true((part_gateway.drain_hooks(owner.io, session)))
            test.eq(owner.sent[2], owner.sent[1])
            test.is_nil(session.unanswered)
            test.eq(#owner.queue, 0)
        end)
        test.it("asks again for the last hooks within the drain budget, and not after a lasting refusal", function()
            local owner, session = gateway({hook("e1", "Stop")}), carried()
            session.spec.timeouts.hook_drain_ms = 5000
            owner.refuse[COMMIT] = "INTERNAL"
            local pauses = 0
            owner.io.pause = function(ms: integer) pauses = pauses + 1; owner.now = owner.now + ms; owner.refuse[COMMIT] = nil end
            test.is_true((part_gateway.last_hooks(owner.io, session)))
            test.eq(pauses, 1)
            owner = gateway({hook("e2", "Stop")})
            owner.refuse[COMMIT] = "CONFLICT"
            owner.io.pause = function(_: integer) error("a lasting refusal is not asked again") end
            test.is_false((part_gateway.last_hooks(owner.io, session)))
        end)
        test.it("ends within the time its caller has, and leaves the session alone after it answered", function()
            local owner, session = gateway({hook("e1", "Stop")}), carried()
            session.spec.timeouts.hook_drain_ms = 60000
            owner.refuse[COMMIT] = "INTERNAL"
            owner.io.pause = function(ms: integer) owner.now = owner.now + ms end
            test.is_false((part_gateway.last_hooks(owner.io, session, 2500)))
            test.is_true(owner.now <= 2500, "it asked again until " .. tostring(owner.now) .. " ms")
            local calls = #owner.calls
            owner.refuse[COMMIT] = nil
            test.eq(#owner.calls, calls)
            test.eq(session.revision, 0)
        end)
        test.it("stops without an error when the gateway no longer gives this carrier its hooks", function()
            for _, code in ipairs({"DENIED", "CONFLICT"}) do
                local owner, session = gateway({hook("e1", "Stop")}), carried()
                owner.refuse[GATEWAY .. "hook_claim"] = code
                local complete, err = part_gateway.drain_hooks(owner.io, session)
                test.is_false(complete)
                test.is_nil(err)
                test.eq(#owner.calls, 1)
            end
        end)
        test.it("refuses a whole claim that holds a malformed hook", function()
            local owner, session = gateway({hook("e1", "SessionStart"), {event_id = "e2", event = "SessionStart"}}), carried()
            local complete, err = part_gateway.drain_hooks(owner.io, session)
            test.is_false(complete)
            test.contains(tostring(err), "hook batch: hook record 2")
            test.eq(#owner.committed, 0)
            test.eq(#owner.queue, 2)
        end)
        test.it("seals the intake before it collects the last hooks", function()
            local owner, session = gateway({hook("e1", "Stop")}), carried()
            test.is_true((part_gateway.last_hooks(owner.io, session)))
            test.eq(owner.calls[1], "seal")
            test.eq(#owner.queue, 0)
            owner = gateway({hook("e2", "Stop")})
            session.settled = {outcome = "cancelled", reason = "closed", exit_reconciled = true}
            test.is_true((part_gateway.last_hooks(owner.io, session)))
            test.eq(table.concat(owner.calls, ","), "seal", "a settled attempt takes no more records")
        end)
        test.it("never calls an unsealed or unfinished intake complete", function()
            local owner, session = gateway({hook("e1", "Stop")}), carried()
            owner.refuse[GATEWAY .. "seal"] = "DENIED"
            test.is_false((part_gateway.last_hooks(owner.io, session)))
            test.eq(#owner.calls, 1)
            local waiting: {Object} = {}
            for index = 1, 8 do waiting[index] = hook("w" .. tostring(index), "PreToolUse") end
            owner = gateway(waiting)
            owner.tick = session.spec.timeouts.hook_drain_ms // 2
            test.is_false((part_gateway.last_hooks(owner.io, session)), "the drain budget ran out first")
            test.is_true(#owner.queue > 0)
        end)
        test.it("asks nothing for an agent without hooks", function()
            local owner, session = gateway({}), carried()
            session.checkpoint.gateway_binding = nil
            test.is_true((part_gateway.last_hooks(owner.io, session)))
            test.is_true((part_gateway.drain_hooks(owner.io, session)))
            test.eq(#owner.calls, 0)
        end)
    end)
end
return test.run_cases(define_tests)

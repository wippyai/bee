-- MIT. The approval hints of a carrier: a subscription it can name, pages it
-- can acknowledge, and an answer that is neither is refused rather than kept.
local test = require("test")
local bounds = require("bounds")
local spec_fixture = require("spec_fixture")
local checkpoint = require("checkpoint")
local stream_json = require("stream_json")
local machine = require("machine")
local part_hints = require("part_hints")
type Object = {[string]: unknown}
local function waiting(subscription: string?): machine.Session
    local spec = spec_fixture.spec({idempotency_key = "key", owner_id = "actor", thread_id = "thread", action_id = "action", attempt_id = "attempt", binding_ref = "binding", profile_id = "session",
        launch = {executable = "codex", argv = {}, environment = {}, readiness = "none"}, exchange = {transport = "stdio"}})
    local point = checkpoint.new("bind-1")
    point.hint_subscription = subscription
    return {spec = spec, turn_id = "turn", turn_open = true, epoch = 1, revision = 0, checkpoint = point, decoder = stream_json.new(machine.MAX_FRAME_BYTES), normalizer = nil,
        terminal = nil, stream_ended = false, exit = nil, eof = {stdout = false, stderr = false}, runner = nil, settled = nil, recovered = false, output = "open", pending_hint = nil,
        stderr_sequence = 0, last_sequence = {stdout = 0, stderr = 0}, held_from = nil, dropping_stdout = false}
end
-- threads answers each subscription operation with what a case names.
local function threads(answers: {[string]: Object}): machine.IO
    return {
        call = function(target: string, value: unknown): (unknown, string?)
            local operation = target:match("[^:]+$")
            if operation == "commit" then
                local request = assert(bounds.object(value))
                return {ok = true, value = {attempt_id = request.attempt_id, carrier_epoch = request.carrier_epoch, checkpoint_revision = 1, records = {}}}, nil
            end
            return {ok = true, value = assert(answers[assert(operation)], target)}, nil
        end,
        send = function(_: string, _: string, _: unknown) error("hints send nothing") end,
        self_pid = function(): string return "carrier" end,
        now_ms = function(): integer return 0 end,
        key = function(): string return "key" end,
    }
end
local function define_tests()
    test.describe("Approval hints of a carrier", function()
        test.it("keeps a subscription it can name and refuses an answer without one", function()
            local session = waiting(nil)
            test.is_nil(part_hints.open_hints(threads({subscribe = {subscription_id = "subscription", after_sequence = 0}}), session))
            test.eq(session.checkpoint.hint_subscription, "subscription")
            for _, malformed in ipairs({{after_sequence = 0}, {subscription_id = "", after_sequence = 0}, {subscription_id = 7}}) do
                session = waiting(nil)
                local refused = part_hints.open_hints(threads({subscribe = malformed}), session)
                test.contains(tostring(refused), "subscribe answered without a subscription")
                test.is_nil(session.checkpoint.hint_subscription)
                test.eq(session.revision, 0)
            end
        end)
        test.it("takes a page it can acknowledge and refuses one it cannot", function()
            local session = waiting("subscription")
            local hinted, err = part_hints.take_hints(threads({page = {subscription_id = "subscription", page_id = "page", from_sequence = 2, scanned_through = 5, records = {{}}}}), session)
            test.is_true(hinted)
            test.is_nil(err)
            test.eq(session.pending_hint and session.pending_hint.scanned_through, 5)
            hinted, err = part_hints.take_hints(threads({page = {subscription_id = "subscription", from_sequence = 5, scanned_through = 5, records = {}}}), waiting("subscription"))
            test.is_false(hinted)
            test.is_nil(err)
            local pages: {Object} = {{page_id = "", from_sequence = 2, scanned_through = 5, records = {}}, {page_id = 7, from_sequence = 2, scanned_through = 5, records = {}},
                {page_id = "page", scanned_through = 5, records = {}}, {page_id = "page", from_sequence = 6, scanned_through = 5, records = {}},
                {page_id = "page", from_sequence = 2, scanned_through = "5", records = {}}, {page_id = "page", from_sequence = 2, scanned_through = 5},
                {from_sequence = 2, scanned_through = 5, records = {}}, {from_sequence = 2, scanned_through = 2, records = {{}}}}
            for index, page in ipairs(pages) do
                page.subscription_id = "subscription"
                session = waiting("subscription")
                hinted, err = part_hints.take_hints(threads({page = page}), session)
                test.is_false(hinted)
                test.contains(tostring(err), "delivery page is malformed", "page " .. tostring(index))
                test.is_nil(session.pending_hint)
            end
            local _, foreign = part_hints.take_hints(threads({page = {subscription_id = "other", page_id = "page", from_sequence = 2, scanned_through = 5, records = {}}}), session)
            test.contains(tostring(foreign), "page answered for another subscription")
        end)
        test.it("acknowledges exactly the page it took", function()
            for _, answered in ipairs({{after = 5, fault = nil}, {after = "5", fault = "after_sequence is not a count"}, {after = nil, fault = "after_sequence is not a count"}, {after = 4, fault = "advanced to another cursor"}}) do
                local session = waiting("subscription")
                session.pending_hint = {page_id = "page", scanned_through = 5}
                local done, err = part_hints.acknowledge_hints(threads({ack_page = {subscription_id = "subscription", after_sequence = answered.after}}), session)
                test.eq(done, answered.fault == nil)
                if answered.fault then test.contains(tostring(err), answered.fault) end
            end
        end)
    end)
end
return test.run_cases(define_tests)

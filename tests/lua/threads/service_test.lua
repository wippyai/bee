-- MIT. The Threads service: it advances the owner incarnation and announces
-- each commit on its thread.
local test = require("test")
local harness = require("harness")
local owner = require("owner")
local transaction = require("transaction")

local function define_tests()
    test.describe("Threads service", function()
        local alice = harness.principal("alice", harness.ALL)

        test.it("has advanced the owner incarnation before serving", function()
            local db = harness.open()
            local result = transaction.read(db, function(tx)
                local incarnation, err = owner.current(tx)
                if err then return transaction.failure("INTERNAL", err) end
                return transaction.success(incarnation, false)
            end)
            db:release()
            test.is_true(result.ok)
            test.is_true((tonumber(result.value) or 0) >= 1)
        end)

        test.it("announces each record on its own thread only", function()
            local first = harness.thread(alice, "First")
            local second = harness.thread(alice, "Second")
            local feed = harness.committed(first)
            harness.value(alice:call("record", {thread_id = second, idempotency_key = harness.key(), kind = "message", body = harness.message("elsewhere", "other thread")}))
            harness.value(alice:call("record", {thread_id = first, idempotency_key = harness.key(), kind = "message", body = harness.message("here", "this thread")}))
            local event = feed.subscription:channel():receive()
            test.eq(event.path, first)
            test.eq(event.data.sequence, 1)
            feed:close()
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

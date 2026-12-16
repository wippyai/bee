-- MIT. The Threads service: it advances the owner incarnation, announces each
-- commit on its thread, and serves the operations other nodes send to the
-- threads route as the calling node.
local test = require("test")
local system = require("system")
local funcs = require("funcs")
local bounds = require("bounds")
local harness = require("harness")
local sends = require("sends")
local owner = require("owner")
local transaction = require("transaction")
local protocol = require("protocol")
local peer_route = require("peer_route")

type Object = {[string]: unknown}

local PEER = "bee.threads.peer."

-- forward serves op as this node's supervisor hands it over when another
-- node's supervisor relays it; the test speaks for its own node.
local function forward(op: string, args: Object): protocol.Reply
    return peer_route.serve({op = assert(op:match("^threads%.(.+)$")), args = args, caller = "{" .. assert(system.node.id()) .. "@bee:workers|0x1}",
        reply_topic = "bee.tests.threads.relayed", expires = 0, peer = assert(system.node.id())})
end

-- The thread owner's reply the route carries back.
local function owner_reply(reply: protocol.Reply): Object
    if not reply.ok then error("route failed: " .. tostring(reply.error)) end
    return assert(bounds.object(reply.value))
end

local function define_tests()
    test.describe("Threads service", function()
        local alice = harness.principal("alice", harness.ALL)
        local node = assert(system.node.id())
        local peer = PEER .. node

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

        test.it("refuses to start when the owner configuration cannot be read", function()
            local enabled = assert(bounds.object(assert(funcs.new():call("bee.tests.threads:pump_probe"))))
            test.is_nil(enabled.error)
            test.not_nil(enabled.enabled)
            local faulted = assert(funcs.new():with_context({["bee.test.registry.fault"] = "bee.threads.owner"})
                :call("bee.tests.threads:pump_probe"))
            local reply = assert(bounds.object(faulted))
            test.is_nil(reply.enabled)
            test.eq(reply.error, "read threads owner configuration: registry unavailable")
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

        test.it("serves a forwarded inbox send as the calling node under the thread's own grants", function()
            local thread_id = harness.thread(alice, "From a peer")
            local content = {text = "hello from a peer"}
            local refused = owner_reply(forward("threads.inbox_send", {thread_id = thread_id, target_action_id = "action", sender_thread_id = "elsewhere",
                sender_action_id = "sender", node_id = node, grant_epoch = 1, idempotency_key = "peer-key", message_id = "peer-1", content = content,
                payload_digest = assert(sends.payload_digest({message_id = "peer-1", content = content}))}))
            test.is_false(refused.ok)
            test.not_nil(assert(bounds.object(refused.error)).code)
        end)

        test.it("takes the calling node from the transport, never from the payload", function()
            local reply = forward("threads.inbox_send", {thread_id = "t", idempotency_key = "k", caller_node_id = "node-elsewhere"})
            test.is_false(reply.ok)
            test.contains(tostring(reply.error), "does not match the authenticated caller node")
        end)

        test.it("serves peers nothing but the inbox send their outbox pump forwards", function()
            for _, op in ipairs({"send", "send_status", "notify", "watch", "inbox_reply", "inbox_resolve", "inbox_describe"}) do
                local reply = forward("threads." .. op, {thread_id = "t", idempotency_key = "k"})
                test.is_false(reply.ok, op)
                test.contains(tostring(reply.error), "unknown threads operation", op)
            end
        end)

        test.it("serves no caller on this node", function()
            local reply = assert(protocol.call(assert(system.node.id()), "threads.inbox_send", {thread_id = "t", idempotency_key = "k"}, "10s"))
            test.is_false(reply.ok)
            test.contains(tostring(reply.error), "peer nodes only")
        end)

        test.it("refuses operations a peer may not call", function()
            local reply = forward("threads.create", {thread_id = "t", idempotency_key = "k", title = "x"})
            test.is_false(reply.ok)
            test.contains(tostring(reply.error), "unknown threads operation")
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

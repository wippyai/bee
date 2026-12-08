-- MIT. The node's peer directory reads a peer's listing when the peer joins
-- the hive and not otherwise, and drops it when the peer leaves.
local test = require("test")
local events = require("events")
local point_count = require("point_count")
local listing = require("listing")
local harness = require("harness")
local bounds = require("bounds")

local PEER = "bee-peer-0123456789abcdef0123456789abcdef"

local function entries(): {listing.Entry}
    return assert(listing.read())
end

local function define_tests()
    test.describe("Peer directory", function()
        test.it("reads a joining peer once, answers windows from the held listing and drops a leaving peer", function()
            local reads = point_count.open("bee.test.sessions.peer_discovered")
            local changes = assert(events.subscribe(listing.EVENTS, "changed"))
            local seen = changes:channel()
            reads:count()
            assert(events.send("cluster", "node.joined", PEER, {}))
            assert(seen:receive())
            local first = entries()
            test.eq(#first, 1)
            test.eq(first[1].node, PEER)
            test.eq(first[1].scope, "list")
            for _ = 1, 3 do entries() end
            test.eq(reads:count(), 1)
            assert(events.send("cluster", "node.left", PEER, {}))
            assert(seen:receive())
            test.eq(#entries(), 0)
            assert(events.send("cluster", "node.joined", PEER, {}))
            assert(seen:receive())
            test.eq(#entries(), 1)
            test.eq(reads:count(), 1)
            assert(events.send("cluster", "node.left", PEER, {}))
            assert(seen:receive())
            changes:close()
            reads:close()
        end)
        test.it("announces a committed session change to the windows of this node", function()
            local changes = assert(events.subscribe(listing.EVENTS, "local"))
            local seen = changes:channel()
            local journal = harness.session_owner(string.rep("d", 32))
            local created = harness.value(journal:call("session_create", {operation_key = harness.key(), title = "Peer directory", route = {}}))
            test.not_nil(bounds.id(created.session))
            assert(seen:receive())
            changes:close()
        end)
    end)
end

return test.run_cases(define_tests)

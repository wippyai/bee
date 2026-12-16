-- MIT. A supervisor upgrading from code that admitted no operation keeps
-- none of the operations that code queued: each caller is refused with a
-- reply that says to retry. State saved under admission keeps its queues.
local test = require("test")
local upgrade = require("upgrade")

local function forwarded(caller: string): {[string]: unknown}
    return {op = "list", args = {}, caller = caller, reply_topic = "reply." .. caller, expires = 1}
end

local function define_tests()
    test.describe("supervisor upgrade", function()
        test.it("refuses every operation that state saved without admission queued, and keeps demand signals", function()
            local saved = {parked = {["bee.node"] = {forwarded("parked")}}, applications = {forwarded("application")},
                services = {}, names = {}, demanded = {["bee.gateway.external"] = {queue = {
                    {caller = "signal", data = {request_id = "kept"}},
                    {caller = "routed", data = {hive = forwarded("routed")}}}}}}
            local restored = upgrade.restore(saved :: upgrade.Saved)
            test.eq(next(restored.parked), nil)
            test.eq(#restored.applications, 0)
            local queue = assert(restored.demanded)["bee.gateway.external"].queue
            test.eq(#queue, 1)
            test.eq(queue[1].caller, "signal")
            local refused: {[string]: string} = {}
            for _, item in ipairs(restored.refused) do refused[item.caller] = item.reply_topic end
            test.eq(refused.parked, "reply.parked")
            test.eq(refused.application, "reply.application")
            test.eq(refused.routed, "reply.routed")
            test.contains(upgrade.RETRY, "retry")
        end)

        test.it("keeps the queues of state saved under admission", function()
            local saved = {admission = upgrade.ADMISSION, parked = {["bee.node"] = {forwarded("parked")}},
                applications = {forwarded("application")}, services = {}, names = {}, demanded = {}}
            local restored = upgrade.restore(saved :: upgrade.Saved)
            test.eq(#restored.parked["bee.node"], 1)
            test.eq(#restored.applications, 1)
            test.eq(#restored.refused, 0)
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

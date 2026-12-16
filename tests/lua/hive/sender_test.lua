-- MIT. The runtime names the sender of a message a function sends by the
-- function's registry ID and its pool generation (ID#lua.N), so a receiver
-- tells a function's messages from any process's; no process runs on a host
-- of that name.
local test = require("test")
local process = require("process")
local channel = require("channel")
local funcs = require("funcs")
local system = require("system")
local time = require("time")

local SENDER = "bee.tests.hive:sender"

local function define_tests()
    test.describe("function sender", function()
        test.it("arrives from a PID whose host is a pool of the function's registry ID, on this node", function()
            local inbox = assert(process.listen("bee.tests.hive.sender", {message = true}))
            local sent, err = funcs.call(SENDER, {to = tostring(process.pid()), topic = "bee.tests.hive.sender"})
            test.is_nil(err)
            test.is_true(sent == true)
            local selected = channel.select({inbox:case_receive(), time.after("5s"):case_receive()})
            test.is_true(selected.channel == inbox, "no message from the function")
            local from = tostring(selected.value:from())
            local node, host = from:match("^{([^@|{}]+)@([^|{}]+)|")
            test.eq(node, assert(system.node.id()))
            test.eq(host:match("^(.-)#lua%.%d+$"), SENDER)
            process.unlisten(inbox)
        end)

        test.it("refuses a process on a host named by a function's registry ID", function()
            local pid, err = process.spawn("bee.tests.hive:parked_service", SENDER)
            test.is_nil(pid)
            test.not_nil(err)
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

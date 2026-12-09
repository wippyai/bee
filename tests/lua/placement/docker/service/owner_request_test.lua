-- SPDX-License-Identifier: MIT
local test = require("test")
local process = require("process")
local channel = require("channel")
local time = require("time")
local uuid = require("uuid")
local image = require("image")
local bounds = require("bounds")
local function define_tests()
    test.describe("Docker owner requests", function()
        test.it("answers a request sent to the running owner and refuses one with no recorded request", function()
            local replies = assert(process.listen(image.REPLY, {message = true}))
            local owner = assert(process.registry.lookup(image.OWNER, process.registry.LOCAL), "the Docker owner is a permanent service")
            local id = assert(uuid.v7())
            assert(process.send(tostring(owner), image.REQUEST, {version = 1, request_id = id}))
            local answer: string? = nil
            local failure: string? = nil
            while not answer do
                local selected = channel.select({replies:case_receive(), time.after("10s"):case_receive()})
                test.eq(selected.channel, replies, "the Docker owner did not answer")
                local message = selected.value
                local value = assert(bounds.object(message:payload():data()))
                if value.request_id == id then
                    answer = tostring(message:from())
                    failure = bounds.line(value.error, 512)
                end
            end
            test.eq(answer, tostring(owner))
            test.eq(failure, "image request is not recorded")
            process.unlisten(replies)
        end)
    end)
end
return test.run_cases(define_tests)

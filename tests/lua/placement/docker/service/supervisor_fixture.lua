-- SPDX-License-Identifier: MIT
-- An attempt supervisor stand-in: it is adopted by the fixture runner service,
-- reports its cancellation to the test and exits when the test releases it.
local process = require("process")
local channel = require("channel")
local runners = require("runners")
local function main(test_pid: string, service: string)
    local adopted = assert(process.listen(runners.RUNNERS_ADOPTED, {message = true}))
    local releases = assert(process.listen("bee.test.supervisor.release", {message = true}))
    local events = assert(process.events())
    assert(process.send(service, runners.RUNNERS_ADOPT, {}))
    local answer = assert((adopted:receive()))
    local value = answer:payload():data()
    assert(process.send(test_pid, "bee.test.supervisor.adopted", {adopted = type(value) == "table" and value.adopted == true}))
    while true do
        local selected = channel.select({events:case_receive(), releases:case_receive()})
        if selected.channel == events and selected.value.kind == process.event.CANCEL then
            assert(process.send(test_pid, "bee.test.supervisor.cancelled", {}))
        elseif selected.channel == releases then break end
    end
end
return {main = main}

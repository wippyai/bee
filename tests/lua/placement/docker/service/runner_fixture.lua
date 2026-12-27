-- SPDX-License-Identifier: MIT
-- A runner stand-in: it is adopted by the fixture runner service,
-- reports its cancellation to the test and exits when the test releases it, or fails when asked to.
local process = require("process")
local channel = require("channel")
local runners = require("runners")
local function main(test_pid: string, service: string, attempt_id: string)
    local adopted = assert(process.listen(runners.RUNNERS_ADOPTED, {message = true}))
    local releases = assert(process.listen("bee.test.runner.release", {message = true}))
    local events = assert(process.events())
    assert(process.send(service, runners.RUNNERS_ADOPT, {attempt_id = attempt_id}))
    local answer = assert((adopted:receive()))
    local value = answer:payload():data()
    assert(process.send(test_pid, "bee.test.runner.adopted", {adopted = type(value) == "table" and value.adopted == true}))
    while true do
        local selected = channel.select({events:case_receive(), releases:case_receive()})
        if selected.channel == events and selected.value.kind == process.event.CANCEL then
            assert(process.send(test_pid, "bee.test.runner.cancelled", {}))
        elseif selected.channel == releases then
            local release = selected.value:payload():data()
            if type(release) == "table" and release.crash == true then error("fixture runner crashed") end
            break
        end
    end
end
return {main = main}

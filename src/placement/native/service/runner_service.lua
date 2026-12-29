-- SPDX-License-Identifier: MIT
-- Watches every runner on the node: each is adopted before claiming, and one that
-- ends unsettled is settled with its cause. Stopping cancels every runner and
-- waits; cleanup services require it, so the runtime stops it first.
local process = require("process")
local channel = require("channel")
local bounds = require("bounds")
local resources = require("resources")
local service = require("service")
local function main()
    local adoptions = assert(process.listen(resources.RUNNERS_ADOPT, {message = true}))
    local events = assert(process.events())
    -- Each runner's attempt; earlier services' runners are named on their attempts.
    local runners: {[string]: string} = {}
    for runner, attempt_id in pairs(service.runners()) do
        if process.monitor(runner) then runners[runner] = attempt_id end
    end
    assert(process.registry.register(resources.RUNNERS))
    local stopping = false
    while not stopping or next(runners) do
        local selected = channel.select({adoptions:case_receive(), events:case_receive()})
        if not selected.ok then break end
        if selected.channel == adoptions then
            local runner = tostring(selected.value:from())
            local request = bounds.object(selected.value:payload():data())
            local attempt_id = request and bounds.id(request.attempt_id)
            local admitted = not stopping and attempt_id ~= nil and process.monitor(runner) == true
            if admitted and attempt_id then runners[runner] = attempt_id end
            process.send(runner, resources.RUNNERS_ADOPTED, {adopted = admitted})
        else
            local event = selected.value
            local runner = tostring(event.from)
            local attempt_id = runners[runner]
            if event.kind == process.event.CANCEL and not stopping then
                stopping = true
                process.registry.unregister(resources.RUNNERS)
                for watched in pairs(runners) do process.cancel(watched, "runner service stopping") end
            elseif event.kind == process.event.EXIT and attempt_id then
                runners[runner] = nil
                service.runner_ended(attempt_id, runner, event.result, stopping)
            end
        end
    end
    process.registry.unregister(resources.RUNNERS)
    process.unlisten(adoptions)
end
return {main = main}

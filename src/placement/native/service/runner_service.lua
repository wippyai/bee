-- SPDX-License-Identifier: MIT
-- The runner service owns every attempt supervisor on the node. A supervisor
-- is adopted before it starts its runner; when the service stops it cancels
-- each supervisor, which stops its child, and returns only after all of them
-- have exited. Services that settle what runners leave behind are its
-- lifecycle requirements, so the runtime stops this service before them.
local process = require("process")
local channel = require("channel")
local resources = require("resources")
local function main()
    local adoptions = assert(process.listen(resources.RUNNERS_ADOPT, {message = true}))
    local events = assert(process.events())
    assert(process.registry.register(resources.RUNNERS))
    local supervisors: {[string]: boolean} = {}
    local stopping = false
    while not stopping or next(supervisors) do
        local selected = channel.select({adoptions:case_receive(), events:case_receive()})
        if not selected.ok then break end
        if selected.channel == adoptions then
            local supervisor = tostring(selected.value:from())
            local admitted = not stopping and process.monitor(supervisor) == true
            if admitted then supervisors[supervisor] = true end
            process.send(supervisor, resources.RUNNERS_ADOPTED, {adopted = admitted})
        else
            local event = selected.value
            if event.kind == process.event.CANCEL and not stopping then
                stopping = true
                process.registry.unregister(resources.RUNNERS)
                for supervisor in pairs(supervisors) do process.cancel(supervisor, "runner service stopping") end
            elseif event.kind == process.event.EXIT and supervisors[tostring(event.from)] then
                supervisors[tostring(event.from)] = nil
            end
        end
    end
    process.registry.unregister(resources.RUNNERS)
    process.unlisten(adoptions)
end
return {main = main}

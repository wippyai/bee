-- MIT. At start the node takes up the messages its sessions held when it
-- stopped: an agent that was still starting, such as one that waited for the
-- person, starts again and answers them.
local env = require("env")
local funcs = require("funcs")
local logger = require("logger")
local bounds = require("bounds")
local DELIVER = "bee.threads.sessions.binding:deliver_waiting"

local function main()
    if env.get("bee:role") == "client" then return end
    local raw, call_error = funcs.call(DELIVER)
    local reply = bounds.object(raw)
    local value = reply and reply.ok == true and bounds.object(reply.value)
    if call_error or not value then
        local fault = reply and bounds.object(reply.error)
        logger:warn("Waiting messages were not taken up", {cause = tostring(call_error or (fault and fault.message) or "malformed reply")})
        return
    end
    for _, problem in ipairs(bounds.array(value.problems, 100000) or {}) do logger:warn("Session message not delivered yet", {cause = tostring(problem)}) end
end

return {main = main}

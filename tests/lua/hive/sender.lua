-- MIT. A function that sends one message: the receiver sees the sender the
-- runtime gives the invocation.
local process = require("process")

local function send(request: {to: string, topic: string}): boolean
    return process.send(request.to, request.topic, {}) == true
end

return {send = send}

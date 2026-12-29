-- MIT.
local boundary = require("boundary")
local send = require("send")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(send.send_status, request)
end
return {handle = handle}

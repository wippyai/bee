-- MIT.
local boundary = require("boundary")
local waits = require("waits")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(waits.wait, request)
end
return {handle = handle}

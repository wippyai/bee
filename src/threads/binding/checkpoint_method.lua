-- MIT.
local boundary = require("boundary")
local carrier = require("carrier")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(carrier.checkpoint, request)
end
return {handle = handle}

-- MIT.
local boundary = require("boundary")
local status = require("status")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(status.rebuild, request)
end
return {handle = handle}

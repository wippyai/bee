-- MIT.
local boundary = require("boundary")
local lifecycle = require("lifecycle")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(lifecycle.request_turn, request)
end
return {handle = handle}

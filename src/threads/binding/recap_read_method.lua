-- MIT.
local boundary = require("boundary")
local recap = require("recap")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(recap.read, request)
end
return {handle = handle}

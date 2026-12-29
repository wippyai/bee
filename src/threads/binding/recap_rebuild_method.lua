-- MIT.
local boundary = require("boundary")
local recap = require("recap")
local types = require("types")
local function handle(request: unknown): types.Reply
    return boundary.run(recap.rebuild, request)
end
return {handle = handle}

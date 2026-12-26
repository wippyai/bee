-- MIT. Placement method prepare: the caller's actor, the linked store, one operation.
local service = require("service")
local types = require("types")
local function handle(input: types.Preparation): service.Reply
    return service.prepare(input.spec, nil)
end
return {handle = handle}

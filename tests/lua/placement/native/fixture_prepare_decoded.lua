-- MIT. Test-support entrypoint calling service.prepare_decoded under the caller's actor.
local service = require("service")
local types = require("types")

local function handle(request: types.LaunchRequest): service.Reply
    return service.prepare_decoded(request, nil)
end

return {handle = handle}

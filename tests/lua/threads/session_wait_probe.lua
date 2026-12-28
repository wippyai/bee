-- MIT. A recorded wait around a call that raises, made as the calling session.
local bounds = require("bounds")
local observation = require("observation")

local function main(request: unknown): {[string]: unknown}
    local raised, problem = pcall(observation.held, "await", request, function(_: unknown): {ok: boolean}
        error("the awaited call raised")
    end)
    local input = bounds.object(request)
    return {raised = not raised, cause = tostring(problem), subject = input and input.subject}
end

return {main = main}

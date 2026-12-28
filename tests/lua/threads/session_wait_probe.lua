-- MIT. A recorded wait whose blocking read raises, made as the calling session.
local observation = require("observation")
local commits = require("commits")

local function main(_: unknown): {[string]: unknown}
    local release, refused = observation.blocking()(20000)
    if refused then error(tostring(refused.message)) end
    local ran, problem = pcall(commits.holding, release, function(): boolean
        error("the awaited call raised")
    end)
    return {raised = not ran, cause = tostring(problem)}
end

return {main = main}

-- MIT. Before node services start, the folder's workspace takes its current path,
-- so a moved folder keeps its apps, sessions and profiles.
local system = require("system")
local workspaces = require("workspaces")

local M = {}

function M.run(): {status: string, message: string}
    local folder, cwd_error = system.process.cwd()
    if not folder then return {status = "error", message = "locate this bee's folder: " .. tostring(cwd_error)} end
    local home, follow_error = workspaces.follow(folder)
    if not home then return {status = "error", message = tostring(follow_error)} end
    return {status = "success", message = "folder workspace at " .. home.path}
end

return M

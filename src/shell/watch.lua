-- MIT. When followed processes go quiet: supervisor exit means the node stopped
-- (own display quits, others return), owner exit and monitor down reconnect.
local M = {}

type Followed = {owner: string?, supervisor: string?, target: string, origin: string}
type Action = "stop" | "home" | "reconnect" | "none"

function M.lost(kind: string, from: string, followed: Followed): Action
    if from ~= followed.owner and from ~= followed.supervisor then return "none" end
    if kind == "monitor_down" then return "reconnect" end
    if kind ~= "exit" then return "none" end
    if from == followed.supervisor then
        if followed.target ~= followed.origin then return "home" end
        return "stop"
    end
    return "reconnect"
end

return M

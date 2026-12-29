-- MIT. A pending request an instance waits on marks its window with a banner.
local bounds = require("bounds")
local principal = require("principal")
local part_handover = require("part_handover")
local M = {}
type Instance = part_handover.Instance

-- Returns ids whose mark changed.
function M.mark(instances: {[string]: Instance}, workspace_id: string, request: {[string]: unknown}, title: string?): {string}
    local changed: {string} = {}
    local approval_id = bounds.id(request.approval_id)
    if not approval_id then return changed end
    local pending = request.state == "pending"
    for id, instance in pairs(instances) do
        if title and pending and instance.workspace == workspace_id and request.requester_id == principal.actor_id(workspace_id, id) then
            instance.review = {approval_id = approval_id, title = title}
            changed[#changed + 1] = id
        elseif not pending and instance.review and instance.review.approval_id == approval_id then
            instance.review = nil
            changed[#changed + 1] = id
        end
    end
    return changed
end

return M

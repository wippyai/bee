local funcs = require("funcs")
local bounds = require("bounds")
local M = {}
type Review = {approval_id: string, title: string}
function M.read(thread_id: string): (Review?, string?)
    local raw, err = funcs.call("bee.approvals.binding:waiting", {thread_id = thread_id})
    local reply = bounds.object(raw)
    if err then return nil, tostring(err) end
    if not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, fault and bounds.text(fault.message, 512) or "waiting request unavailable"
    end
    local value = bounds.object(reply.value)
    if value and value.request == false then return nil, nil end
    local review = value and bounds.object(value.request)
    local id, title = review and bounds.id(review.approval_id), review and bounds.line(review.title, 160)
    if not id or not title then return nil, "invalid waiting request" end
    return {approval_id = id, title = title}, nil
end
-- concerns says whether an attention event announces a change to a request
-- bound to the thread.
function M.concerns(event: unknown, thread_id: string): boolean
    local announced = bounds.object(event)
    if not announced or (announced.kind ~= "approval.requested" and announced.kind ~= "approval.changed") then return false end
    local data = bounds.object(announced.data)
    local request = data and bounds.object(data.request)
    return request ~= nil and request.thread_id == thread_id
end
return M

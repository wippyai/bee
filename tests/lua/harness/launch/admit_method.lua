-- MIT. What admission obtains for one start, by itself: the caller's actor,
-- one operation.
local admission = require("admission")
local part_request = require("part_request")
local resolution = require("resolution")
local function handle(value: unknown): resolution.Reply
    local request, decode_error = part_request.decode_request(value)
    if not request then return resolution.fail("INVALID", tostring(decode_error)) end
    local plan, refused = admission.resolve(request)
    if not plan then return assert(refused) end
    local admitted, admission_refused = admission.admit(request, plan, type(request.workdir) == "string" and request.workdir or nil)
    if not admitted then return assert(admission_refused) end
    return {ok = true, error = nil, value = admitted}
end
local function open(value: unknown): resolution.Reply
    local request, decode_error = part_request.decode_request(value)
    if not request then return resolution.fail("INVALID", tostring(decode_error)) end
    local plan, refused = admission.resolve(request)
    if not plan then return assert(refused) end
    local opened, open_refused = admission.open(request, admission.opening(plan))
    if not opened then return assert(open_refused) end
    return {ok = true, error = nil, value = opened}
end
return {handle = handle, open = open}

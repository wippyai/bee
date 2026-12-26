-- MIT. Launch method admit: the caller's actor, one operation. A plan beside
-- the request is admitted as it was resolved, as a start whose setup waited.
local admission = require("admission")
local resolution = require("resolution")
local function handle(value: unknown, held: resolution.Plan?): resolution.Reply
    local request, decode_error = admission.decode_request(value)
    if not request then return resolution.fail("INVALID", tostring(decode_error)) end
    local plan, refused = held, nil
    if not plan then plan, refused = admission.resolve(request) end
    if not plan then return assert(refused) end
    local admitted, admission_refused = admission.admit(request, plan)
    if not admitted then return assert(admission_refused) end
    return {ok = true, error = nil, value = admitted}
end
return {handle = handle}

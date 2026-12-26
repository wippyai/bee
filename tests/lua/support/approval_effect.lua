local funcs = require("funcs")
local bounds = require("bounds")
local M = {}
type Object = {[string]: unknown}
local function call(person: funcs.Executor, operation: string, request: Object): Object
    local raw, err = person:call("bee.approvals.binding:" .. operation, request)
    assert(not err, tostring(err))
    local reply = assert(bounds.object(raw))
    local fault = bounds.object(reply.error)
    assert(reply.ok == true, fault and tostring(fault.message))
    return assert(bounds.object(reply.value))
end
function M.decide(person: funcs.Executor, approval_id: unknown, decision: string, response: unknown?): Object
    local question = call(person, "read", {approval_id = approval_id})
    call(person, "decide", {approval_id = approval_id, decision = decision, expected_revision = question.revision,
        proposal_digest = question.proposal_digest, reviewed_digest = question.reviewed_digest, response = response})
    return question
end
return M

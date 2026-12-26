-- MIT. What the person's answer about session access grants: to one bee's
-- agents over the sessions here, or to one agent here over another bee's.
local bounds = require("bounds")
local clock = require("clock")
local grants = require("grants")
local ended = require("ended")
local M = {}
M.INBOUND = "bee.threads.sessions:allowance"
M.OUTBOUND = "bee.threads.sessions:peer_access"
M.DOMAIN = "session_access"
type Object = {[string]: unknown}
-- access is the exact authority one bee's agents hold: over sessions here, or
-- for one agent here over sessions of another bee.
function M.access(ref: string, data: Object, scope: string, duration: integer?, now: integer): grants.Terms
    return {domain = M.DOMAIN, terms = {kind = duration and "window" or "until_revoked", time_basis = "absolute"},
        scope = {type = "exact", parameters = {kind = "operation", ref = ref, revision = "1", payload = {peer = data.peer, workspace_id = data.workspace_id,
            destination = data.destination, subject = data.subject, requester_name = data.agent, scope = scope}}},
        metadata = {ref = ref, granted_ms = now}, until_ms = duration and now + duration or nil, permanent = true}
end
-- decided grants what the person answered to an allowance question.
function M.decided(issue: grants.Issue, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local data, answer = request.payload, bounds.object(request.response)
    local scope = answer and bounds.member(answer.scope, {"list", "message", "open"}) or nil
    local duration = answer and answer.duration_ms ~= nil and bounds.integer(answer.duration_ms) or nil
    if not answer or not scope or bounds.fields(answer, {"scope", "duration_ms"})
        or (answer.duration_ms ~= nil and (not duration or duration < 1 or duration > 2592000000)) then
        return "INVALID_ARGUMENT: invalid allowance answer: expected a scope of list, message or open and an optional duration"
    end
    if not bounds.id(data.peer) or data.workspace_id ~= request.workspace_id
        or (request.operation == M.OUTBOUND and (not bounds.id(data.destination) or not bounds.id(data.subject))) then
        return "INVALID_STATE: the allowance request is malformed"
    end
    return issue(M.access(request.operation, data, scope, duration, clock.milliseconds()))
end
return M

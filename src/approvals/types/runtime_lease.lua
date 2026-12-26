-- SPDX-License-Identifier: MIT
local bounds = require("bounds")
local ended = require("ended")
local grants = require("grants")
local M = {}
M.REF = "bee.approvals:runtime-lease"
type Ceiling = {subject: string, workspace_id: string, tool: string, input_digest: string, expires_ms: integer, max_uses: integer}
function M.decode(raw: unknown): (Ceiling?, string?)
    local value = bounds.object(raw)
    if not value or bounds.fields(value, {"subject", "workspace_id", "tool", "input_digest", "expires_ms", "max_uses"}) then return nil, "runtime lease ceiling has unknown fields" end
    local subject, workspace, tool = bounds.id(value.subject), bounds.id(value.workspace_id), bounds.id(value.tool)
    local digest = bounds.line(value.input_digest, 64)
    local expires, uses = bounds.count(value.expires_ms), bounds.count(value.max_uses)
    if not subject or not workspace or not tool or not digest or #digest ~= 64 or not digest:match("^[0-9a-f]+$")
        or not expires or expires == 0 or not uses or uses == 0 or uses > 10000 then return nil, "runtime lease needs an exact subject, workspace, tool/input digest, expiry and 1..10000 uses" end
    return {subject = subject, workspace_id = workspace, tool = tool, input_digest = digest, expires_ms = expires, max_uses = uses}, nil
end
-- decided grants the approved ceiling to its subject.
function M.decided(issue: grants.Issue, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local ceiling, err = M.decode(request.payload)
    if not ceiling or ceiling.subject ~= request.requester_id or ceiling.workspace_id ~= request.workspace_id then
        return "INVALID_STATE: " .. (err or "the runtime lease belongs to another requester")
    end
    return issue({domain = "runtime_lease", terms = {kind = "bounded", time_basis = "absolute"},
        scope = {type = "exact", parameters = {tool = ceiling.tool, input_digest = ceiling.input_digest}},
        metadata = {lease_ref = request.approval_id, ceiling = ceiling}, until_ms = ceiling.expires_ms, max_uses = ceiling.max_uses})
end
return M

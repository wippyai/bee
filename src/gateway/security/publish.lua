-- SPDX-License-Identifier: MIT
-- Agent-requested Hub publication. The agent names a package version and
-- source; the worker seals the source tree into one .wapp file and files one
-- approval showing module, version, pack digest, visibility, organization and
-- source. The agent never writes the registry or touches the publishing
-- credential: once the person approves, the owner worker uploads the sealed
-- file through the Hub facade under the publication apply policy.
local bounds = require("bounds")
local publishing = require("publishing")
local hub_change = require("hub_change")
local subject_call = require("subject_call")
local M = {}
type Object = {[string]: unknown}
type Binding = hub_change.Binding
type Reply = hub_change.Reply
type Port = hub_change.Port
local fail = subject_call.fail
local context = subject_call.context
local KIND: hub_change.Kind = {
    name = "publication", noun = "Hub publication", ref = publishing.REF, configuration = "bee.gateway.env:publish_configuration_ref",
    override = "bee.gateway.security.publish_hub", tool = "hub_publish",
    call_policy = "bee.gateway.security:publication_policy", read_policy = "bee.gateway.security:publication_read_policy",
    apply_policy = "bee.gateway.security:publication_apply_policy",
    verify = publishing.verify, decision = publishing.decision, status = publishing.status, result = publishing.effect_result,
    -- The digest comes from the recorded proposal, never from the agent.
    apply = function(port: Port, _binding: Binding, raw: unknown, _proposal: Object): Object
        local verified = raw :: publishing.Verified
        return port.hub({operation = "publish_apply", request = {component = verified.request.component}, expected_digest = verified.digest}, true)
    end,
}
M.CONFIGURATION_REF = KIND.configuration
function M.approval_policy(): (string?, Reply?) return hub_change.policy(KIND) end
function M.port(binding: Binding): Port return hub_change.port(KIND, binding, nil) end

-- request: seal the source tree into one pack file, then file one approval
-- for that file's digest. Filing changes nothing on the Hub.
function M.request(port: Port, binding: Binding, policy: string, raw: unknown): Reply
    if not binding.workspace_id then return fail("DENIED", "this binding names no workspace to publish from") end
    local decoded, decode_error = publishing.decode(raw)
    if not decoded then return fail("INVALID", decode_error or "invalid publication request") end
    local planned, plan_error = subject_call.hub_value(port.hub, {operation = "publish_request",
        request = {component = decoded.component, version = decoded.version,
            visibility = decoded.visibility, source = decoded.source}})
    if plan_error then return plan_error end
    local staged = bounds.object(planned)
    if not staged then return fail("INCOMPLETE", "publication plan is malformed") end
    local clean = {component = staged.component, version = staged.version, digest = staged.digest,
        visibility = staged.visibility, organization = staged.organization, source = staged.source}
    if tostring(staged.plan_digest) ~= publishing.plan_digest(clean) then
        return fail("INCOMPLETE", "publication plan digest does not measure its pack")
    end
    local proposal, prompt, proposal_error = publishing.proposal(clean, context(binding))
    if not proposal or not prompt then return fail("INCOMPLETE", proposal_error or "publication cannot be approved") end
    local key = publishing.idempotency_key(context(binding), tostring(staged.plan_digest))
    if not key then return fail("INVALID", "cannot measure the publication request") end
    return hub_change.file(port, binding, policy, key, proposal, prompt)
end

function M.apply_approved(port: Port, binding: Binding, policy: string, raw: unknown): Reply return hub_change.apply(KIND, port, binding, policy, raw) end
function M.status(port: Port, binding: Binding, policy: string, raw: unknown): Reply return hub_change.status(KIND, port, binding, policy, raw) end
function M.drain_approved(): (integer, string?) return hub_change.drain(KIND, M.port) end

return M

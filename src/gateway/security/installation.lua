-- SPDX-License-Identifier: MIT
-- Bound Hub changes use person-approved plans; applications use Library governance.
local bounds = require("bounds")
local installation = require("installation")
local library = require("library")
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
    name = "installation", noun = "module installation", ref = installation.REF, configuration = "bee.gateway.env:install_configuration_ref",
    override = "bee.gateway.security.installation_hub", tool = "hub_install",
    call_policy = "bee.gateway.security:installation_policy", read_policy = "bee.gateway.security:installation_read_policy",
    apply_policy = "bee.gateway.security:installation_apply_policy",
    verify = installation.verify, decision = installation.decision, status = installation.status, result = installation.effect_result,
    apply = function(port: Port, binding: Binding, raw: unknown, proposal: Object): Object
        local payload = bounds.object(proposal.payload)
        if payload and payload.route == "governed" then
            if not port.governed then return {ok = false, code = "UNAVAILABLE", message = "Library destination is unavailable"} end
            return library.remove(port.governed, binding, proposal)
        end
        local verified = raw :: installation.Verified
        return port.hub({operation = "apply", request = installation.apply_request(verified), expected_digest = verified.digest}, true)
    end,
}
M.CONFIGURATION_REF = KIND.configuration
function M.approval_policy(): (string?, Reply?) return hub_change.policy(KIND) end
function M.port(binding: Binding): Port
    return hub_change.port(KIND, binding, function(value: Object): Reply
        return subject_call.call(binding, {"bee.gateway.security:installation_library_policy"}, "bee.gov:destination_call", value)
    end)
end

-- request: resolve the plan and file one approval. kind is install or
-- uninstall; an install of a component this installer already holds is an
-- update, and an install without a version selects the newest release.
function M.request(port: Port, binding: Binding, policy: string, kind: "install" | "uninstall", raw: unknown): Reply
    if not binding.workspace_id then return fail("DENIED", "this binding names no workspace to install into") end
    local decoded, decode_error = installation.decode(kind, raw)
    if not decoded then return fail("INVALID", decode_error or "invalid installation request") end
    local removal: Object? = nil
    local removal_prompt: string? = nil
    if kind == "uninstall" and port.governed then
        local current, problem = library.installed(port.governed, binding, decoded.component)
        if problem then return problem end
        if current then
            local invalid: string? = nil
            removal, removal_prompt, invalid = library.removal(binding, decoded.component, current)
            if not removal then return fail("INCOMPLETE", invalid or "application removal is malformed") end
        end
    end
    local action = "uninstall"
    local version = decoded.version
    if kind == "install" then
        local installed, installed_error = subject_call.hub_value(port.hub, {operation = "installed"})
        if installed_error then return installed_error end
        local selected, action_error = installation.action(decoded, installed)
        if not selected then return fail("UNAVAILABLE", action_error or "installed inventory is unavailable") end
        action = selected
        if not version then
            local details, details_error = subject_call.hub_value(port.hub, {operation = "details", request = {component = decoded.component}})
            if details_error then return details_error end
            local latest, latest_error = installation.latest(details)
            if not latest then return fail("NOT_FOUND", latest_error or "package has no installable version") end
            version = latest
        end
    end
    local proposal, prompt = removal, removal_prompt
    local proposal_error: string? = nil
    if not proposal then
        local planned, plan_error = subject_call.hub_value(port.hub, {operation = "plan",
            request = installation.request(action, decoded.component, version, decoded.parameters)})
        if plan_error then return plan_error end
        local application = bounds.object(planned)
        if application and application.route == "governed" then
            if not port.governed then return fail("UNAVAILABLE", "Library destination is unavailable") end
            return library.request(port.governed, binding, application, decoded.parameters)
        end
        proposal, prompt, proposal_error = installation.proposal(planned, context(binding))
    end
    if not proposal or not prompt then return fail("INCOMPLETE", proposal_error or "plan cannot be approved") end
    local payload = assert(bounds.object(proposal.payload))
    local key = installation.idempotency_key(context(binding), tostring(payload.plan_digest))
    if not key then return fail("INVALID", "cannot measure the installation request") end
    return hub_change.file(port, binding, policy, key, proposal, prompt)
end

function M.apply_approved(port: Port, binding: Binding, policy: string, raw: unknown): Reply return hub_change.apply(KIND, port, binding, policy, raw) end
function M.status(port: Port, binding: Binding, policy: string, raw: unknown): Reply
    local value = bounds.object(raw)
    local request_id = value and bounds.id(value.request_id) or nil
    if request_id and request_id:sub(1, 4) == "gov:" then
        if not port.governed then return fail("UNAVAILABLE", "Library destination is unavailable") end
        return library.status(port.governed, binding, request_id)
    end
    return hub_change.status(KIND, port, binding, policy, raw)
end
function M.drain_approved(): (integer, string?) return hub_change.drain(KIND, M.port) end

return M

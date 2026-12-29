-- MIT. Application callers retain their identity across the host execution boundary.
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local M = {}
local function execution_scope(): security.Scope
    return assert(security.named_scope("bee.harness.security:presentation_execution_scope"))
end
-- The person's consent authority scope; an app scope selects a named scope.
local function consent_scope(): security.Scope
    return assert(security.named_scope("bee.harness.security:presentation_consent_scope"))
end
local function execute(target: string, value: unknown, scope: security.Scope): {[string]: unknown}
    local executor = assert(funcs.new():with_scope(scope))
    local reply, err = executor:call(target, value)
    local result = bounds.object(reply)
    if err or not result then return {ok = false, error = {code = "UNAVAILABLE", message = tostring(err or "presentation reply unavailable")}} end
    return result
end
-- Opening asks the person to trust a folder, so a caller who decides approvals of
-- its workspace keeps that authority across the boundary.
function M.open(value: unknown): {[string]: unknown}
    local scope = execution_scope()
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta())
    local workspace = meta and bounds.id(meta.workspace_id)
    if workspace and security.can("bee.approvals.request", workspace) and security.can("bee.approvals.decide", workspace) then
        scope = consent_scope()
    end
    return execute("bee.harness.service:open", value, scope)
end
function M.restore(value: unknown): {[string]: unknown}
    return execute("bee.harness.service:restore", value, execution_scope())
end
function M.type(value: unknown): {[string]: unknown}
    return execute("bee.harness.service:type", value, execution_scope())
end
function M.activity(value: unknown): {[string]: unknown}
    return execute("bee.harness.service:activity", value, execution_scope())
end
return M

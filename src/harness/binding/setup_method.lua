-- MIT. First-use resource setup authenticates the caller before entering the
-- fixed host setup scope; metadata never grants workspace management.
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local resolution = require("resolution")
local setup = require("setup")
local SCOPE = "bee.harness.launch:harness_setup_execution_scope"
local function digest(value: unknown): string?
    local candidate = bounds.text(value, 64)
    if not candidate or #candidate ~= 64 or not candidate:match("^[0-9a-f]+$") then return nil end
    return candidate
end
-- handle resolves what a caller starts, sets the host up for it and answers
-- with the plan it set up, so the caller admits that same plan.
local function handle(raw: unknown): {[string]: unknown}
    local request = bounds.object(raw)
    if not request then return {ok = false, error = "request must be an object"} end
    if bounds.fields(request, {"workspace_id", "definition_ref", "expected_plan_digest", "saved_profile_id", "saved_profile_revision", "workdir", "overrides", "mode"}) then return {ok = false, error = "unknown field"} end
    local workspace, definition_ref = bounds.id(request.workspace_id), bounds.id(request.definition_ref)
    if not workspace then return {ok = false, error = "workspace_id is not an identifier"} end
    if not definition_ref then return {ok = false, error = "definition_ref is not an identifier"} end
    if request.expected_plan_digest ~= nil and not digest(request.expected_plan_digest) then return {ok = false, error = "expected_plan_digest must be a lowercase SHA-256 hex digest"} end
    if not security.can("bee.harness.setup", workspace) then return {ok = false, error = "setup is not authorized"} end
    local saved_id, saved_revision = bounds.id(request.saved_profile_id), bounds.count(request.saved_profile_revision)
    if (request.saved_profile_id ~= nil and not saved_id) or (request.saved_profile_revision ~= nil and (not saved_id or not saved_revision)) then return {ok = false, error = "saved profile needs identity and positive revision"} end
    local plan, plan_error = resolution.resolve(definition_ref, bounds.id(request.mode), workspace, saved_id, saved_revision, request.overrides)
    if not plan then
        local fault = plan_error and plan_error.error
        return {ok = false, error = fault and fault.message or "launch plan unavailable", code = fault and fault.code}
    end
    if request.expected_plan_digest and plan.plan_digest ~= request.expected_plan_digest then return {ok = false, error = "selected launch plan changed"} end
    local prepared = setup.run(plan, workspace, request.workdir)
    if prepared.ok == true then prepared.plan = plan end
    return prepared
end

local function set_credential(raw: unknown): {[string]: unknown}
    local request = bounds.object(raw)
    if not request or bounds.fields(request, {"workspace_id", "definition_ref", "expected_definition_digest", "name", "value"}) then return {ok = false, error = {code = "INVALID", message = "credential request is malformed"}} end
    local workspace = bounds.id(request.workspace_id)
    if not workspace or not security.can("bee.harness.setup", workspace) then return {ok = false, error = {code = "DENIED", message = "setup is not authorized"}} end
    if not digest(request.expected_definition_digest) then return {ok = false, error = {code = "INVALID", message = "definition digest is invalid"}} end
    local scope = security.named_scope(SCOPE)
    if not scope then return {ok = false, error = {code = "UNAVAILABLE", message = "setup scope unavailable"}} end
    local executor = funcs.new():with_scope(scope)
    if not executor then return {ok = false, error = {code = "DENIED", message = "setup scope denied"}} end
    local result, call_error = executor:call("bee.harness.binding:set_credential_backend", request)
    local reply = bounds.object(result)
    if call_error or not reply or reply.ok ~= true then return {ok = false, error = {code = "UNAVAILABLE", message = "credential could not be stored"}} end
    return reply
end
return {handle = handle, set_credential = set_credential}

-- MIT. Storing a person's key authenticates the caller before entering the
-- fixed host setup scope.
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local SCOPE = "bee.harness.launch:harness_setup_execution_scope"
local function digest(value: unknown): string?
    local candidate = bounds.text(value, 64)
    if not candidate or #candidate ~= 64 or not candidate:match("^[0-9a-f]+$") then return nil end
    return candidate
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
return {set_credential = set_credential}

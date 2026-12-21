-- MIT
local capabilities = require("capabilities")
local outbound = require("outbound")
local protocol = require("protocol")
local application = require("application")
local bounds = require("bounds")
local security = require("security")
local registry = require("registry")
local schemas = require("schemas")
local operations = require("operations")
local funcs = require("funcs")
type Object = {[string]: unknown}
type Reply = {ok: boolean, value: unknown, error: {code: string, message: string}?}
local function fail(code: string, message: string): Reply
    return {ok = false, value = nil, error = {code = code, message = message}}
end
local function call(raw: unknown): Reply
    local raw_asked = bounds.object(raw)
    local raw_app: unknown = raw_asked and raw_asked.application
    if raw_asked and type(raw_app) == "string" then
        local host, host_error = operations.host(application.host_entries("bee.hive.host_exposure"), raw_app)
        if host_error then return fail("INVALID", host_error) end
        if host then
            local node, action = bounds.id(raw_asked.node), bounds.id(host.outbound_action)
            if not node or not action or not security.can(action, node) then return fail("DENIED", "peer host call requires the caller's outbound permission") end
            local asked, parse_error = outbound.parse(raw_asked)
            if not asked then return fail("INVALID", tostring(parse_error)) end
            local entries: {Object} = {}
            for _, ref in ipairs(bounds.ids(host.operations, true) or {}) do
                local entry = registry.get(ref)
                if entry then entries[#entries + 1] = entry end
            end
            local selected, select_error = operations.select(entries, raw_app, asked.service, asked.operation, true)
            if select_error then return fail("INVALID", select_error) end
            if not selected then return fail("INVALID", "unknown host operation") end
            local input_error = schemas.validate(selected.input, asked.arguments)
            if input_error then return fail("INVALID", input_error) end
            if selected.effect == "mutation" and (not asked.idempotency_key or asked.idempotency_key ~= asked.arguments.operation_key) then
                return fail("INVALID", "mutation idempotency_key must equal operation_key")
            end
            local uncertain = selected.effect == "mutation" and "UNKNOWN_OUTCOME" or "UNAVAILABLE"
            local origin: Object? = nil
            if host.origin_provider ~= nil then
                local provider = bounds.id(host.origin_provider)
                if not provider then return fail("INVALID", "host origin provider is malformed") end
                local supplied, supply_error = funcs.call(provider, {})
                local envelope = bounds.object(supplied)
                if supply_error or not envelope or envelope.ok ~= true then return fail("DENIED", "source identity is unavailable") end
                local identity = bounds.object(envelope.value)
                if not identity then return fail("DENIED", "source identity is unavailable") end
                if next(identity) ~= nil then origin = identity end
            end
            local reply, err = protocol.call(asked.node, "application.call", {application = asked.application, workspace_id = asked.workspace_id,
                service = asked.service, operation = asked.operation, arguments = asked.arguments, idempotency_key = asked.idempotency_key, origin = origin}, asked.timeout, true)
            if not reply then return fail(uncertain, tostring(err)) end
            if not reply.ok then
                local message = tostring(reply.error)
                return fail(message:find("outcome unknown", 1, true) and uncertain or "DENIED", message)
            end
            local result, result_error = outbound.result(reply, true)
            if result_error then return fail(uncertain, result_error) end
            return {ok = true, value = result}
        end
    end
    local caller, record, live, refusal = capabilities.access_granted()
    if refusal then return refusal end
    local identity = bounds.object(caller)
    if not identity or not record then return fail("DENIED", "application identity is unavailable") end
    local binding, admitted, admission_error = application.admission(tostring(identity.definition_id), tostring(identity.workspace_id))
    if not binding then return fail("DENIED", "source application admission is absent or revoked: " .. tostring(admission_error)) end
    if admitted and admitted.overlay_owner ~= record.overlay_owner then return fail("DENIED", "source admission and grant ownership differ") end
    local request, err = outbound.authorize(raw, record, caller, live)
    if not request then return fail("DENIED", tostring(err)) end
    local reply, call_error = protocol.call(request.node, "application.call", request.args, request.timeout, true)
    if not reply then return fail("UNAVAILABLE", tostring(call_error)) end
    local value, result_error = outbound.result(reply, true)
    if result_error then return fail("FAILED", result_error) end
    return {ok = true, value = value, error = nil}
end
return {call = call}

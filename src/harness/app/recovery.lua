-- MIT. Durable identity for an interactive Agent continuation.
--
-- This value is application data. It contains no grant, process, mount or
-- provider secret; the launch owner validates it again through admission.
local profiles = require("profiles")
local bounds = require("bounds")
local json = require("json")
local M = {}
M.SCHEMA = "bee.agent.window@2"
type Saved = {overrides: profiles.Overrides?,definition_ref: string, origin_request_id: string, previous_attempt_id: string, thread_id: string, saved_profile_id: string?}
type Launch = {broker_pid: string}

function M.decode(value: unknown): (Saved?, string?)
    local object = bounds.object(value)
    if not object then return nil, "Agent checkpoint must be an object" end
    local unknown = bounds.fields(object, {"definition_ref", "origin_request_id", "previous_attempt_id", "thread_id", "saved_profile_id", "overrides"})
    if unknown then return nil, "Agent checkpoint: " .. unknown end
    local overrides, override_error = profiles.overrides(object.overrides)
    if not overrides then return nil, override_error end
    local saved_id = object.saved_profile_id ~= nil and bounds.id(object.saved_profile_id) or nil
    local definition_ref, origin = bounds.id(object.definition_ref), bounds.id(object.origin_request_id)
    local previous, thread = bounds.id(object.previous_attempt_id), bounds.id(object.thread_id)
    if not definition_ref or not origin or not previous or not thread or (object.saved_profile_id ~= nil and not saved_id) then return nil, "Agent checkpoint has invalid identity fields" end
    return {overrides = object.overrides ~= nil and overrides or nil, definition_ref = definition_ref, origin_request_id = origin,
        previous_attempt_id = previous, thread_id = thread, saved_profile_id = saved_id}, nil
end

function M.encode(saved: Saved): (string?, string?)
    local encoded, encode_error = json.encode(saved)
    if not encoded then return nil, tostring(encode_error or "encode checkpoint") end
    return encoded, nil
end

-- Only the broker's authenticated, correlated success is an application
-- checkpoint acknowledgement. Everything else is ignored by the caller.
function M.acknowledged(launch: Launch, sender: string, value: unknown, request_id: string): (boolean, string?)
    if sender ~= launch.broker_pid or type(value) ~= "table" then return false, nil end
    local result = value
    if result.version ~= 1 or result.request_id ~= request_id then return false, nil end
    local code = result.error_code
    local message = result.error
    if type(code) ~= "string" or type(message) ~= "string" then return false, "Invalid Agent checkpoint result" end
    if code ~= "" or message ~= "" then return false, message ~= "" and message or code end
    return true, nil
end

return M

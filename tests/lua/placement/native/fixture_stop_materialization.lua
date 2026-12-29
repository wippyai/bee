-- MIT.
local bounds = require("bounds")
local fs = require("fs")
local funcs = require("funcs")

type Request = {source_ref: string, attempt_id: string, content: string}
type Reply = {ok: boolean, stopped: unknown?, written: boolean?, error: string?}

local function handle(value: unknown): Reply
    if type(value) ~= "table" then return {ok = false, error = "fixture request is not an object"} end
    local request = value
    if type(request.source_ref) ~= "string" or type(request.attempt_id) ~= "string" or type(request.content) ~= "string" then
        return {ok = false, error = "fixture request is incomplete"}
    end
    local volume, volume_error = fs.get(request.source_ref)
    if not volume then return {ok = false, error = tostring(volume_error or "fixture source unavailable")} end
    -- Opening the FIFO writer blocks until the broker opens the reader, so the stop lands inside the credential call.
    local file, open_error = volume:open("/auth.json", "w")
    if not file then return {ok = false, error = tostring(open_error or "open fixture fifo")} end
    local stopped, stop_error = funcs.call("bee.placement.native.binding:stop", {attempt_id = request.attempt_id, mode = "cooperative"})
    if stop_error or type(stopped) ~= "table" or (assert(bounds.object(stopped))).ok ~= true then
        file:close()
        local failure = type(stopped) == "table" and (assert(bounds.object(stopped))).error
        local code = type(failure) == "table" and (assert(bounds.object(failure))).code or nil
        local message = type(failure) == "table" and (assert(bounds.object(failure))).message or nil
        return {ok = false, error = tostring(stop_error or code or "stop was refused") .. (message and (": " .. tostring(message)) or "")}
    end
    local stop_object = assert(bounds.object(stopped))
    local stop_value = stop_object.value
    local stop_state = stop_object.execution_state
    if type(stop_value) == "table" then stop_state = (assert(bounds.object(stop_value))).execution_state end
    local written, write_error = file:write(request.content)
    file:close()
    if not written then return {ok = false, error = tostring(write_error or "write fixture fifo")} end
    return {ok = true, stopped = stopped, stop_state = stop_state, written = true}
end

return {handle = handle}

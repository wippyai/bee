-- SPDX-License-Identifier: MIT
-- How a window starts its agent: the one start entry records it and answers
-- with ids.
local part_request = require("part_request")
local resolution = require("resolution")
local funcs = require("funcs")
local bounds = require("bounds")
local M = {}
type Call = (string, unknown) -> (unknown, string?)
M.START = "bee.harness.launch:start"
type Started = {thread_id: string, action_id: string, attempt_id: string, session_ref: string?, carrier: string?}
local function call_function(target: string, input: unknown): (unknown, string?)
    local raw, err = funcs.call(target, input)
    if err then return nil, tostring(err) end
    return raw, nil
end
function M.start(request: part_request.Request, call: Call?): (Started?, resolution.Reply?)
    local raw, call_error = (call or call_function)(M.START, request)
    local reply = bounds.object(raw)
    if call_error or not reply then return nil, resolution.fail("UNAVAILABLE", "the agent start did not answer: " .. tostring(call_error)) end
    if reply.ok ~= true then
        local fault = bounds.object(reply.error)
        return nil, resolution.fail(fault and bounds.id(fault.code) or "UNAVAILABLE", fault and tostring(fault.message) or "the agent start was refused")
    end
    local value = bounds.object(reply.value)
    local thread, action, attempt = value and bounds.id(value.thread_id), value and bounds.id(value.action_id), value and bounds.id(value.attempt_id)
    if not value or not thread or not action or not attempt then return nil, resolution.fail("UNAVAILABLE", "the agent start returned no attempt") end
    return {thread_id = thread, action_id = action, attempt_id = attempt, session_ref = bounds.id(value.session_ref), carrier = bounds.id(value.carrier)}, nil
end
return M

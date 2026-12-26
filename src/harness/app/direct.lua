-- SPDX-License-Identifier: MIT
-- How a window starts its agent: the host is set up for the request, then the
-- one start entry records it and answers with ids.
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
-- setup: host-selected roots are associated, and a root whose location
-- changed is associated again, before the start obtains grants from them.
-- It names the working folder the agent gets.
function M.setup(call: Call, request: part_request.Request): resolution.Reply?
    local raw, setup_error = call("bee.harness.binding:setup", {workspace_id = request.workspace_id, definition_ref = request.definition_ref, mode = request.mode,
        saved_profile_id = request.saved_profile_id, saved_profile_revision = request.saved_profile_revision, overrides = request.overrides})
    local prepared = bounds.object(raw)
    if setup_error or not prepared or prepared.ok ~= true then
        local message = setup_error or (prepared and bounds.text(prepared.error, 4096)) or "Agent resource setup failed"
        return resolution.fail(prepared and bounds.id(prepared.code) or "UNAVAILABLE", tostring(message))
    end
    if request.workdir or prepared.workdir == nil then return nil end
    local workdir = bounds.id(prepared.workdir)
    if not workdir or workdir:find("[/\\]") or workdir == "." or workdir == ".." then return resolution.fail("UNAVAILABLE", "Agent resource setup returned an invalid workdir") end
    request.workdir = workdir
    return nil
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
-- run sets up and starts what a window was asked to run.
function M.run(request: part_request.Request, phase: ((string) -> ())?, call: Call?): (Started?, resolution.Reply?)
    if phase then phase("Preparing agent resources") end
    local refused = M.setup(call or call_function, request)
    if refused then return nil, refused end
    if phase then phase("Creating session and thread") end
    return M.start(request, call)
end
return M

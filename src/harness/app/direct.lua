-- SPDX-License-Identifier: MIT
local admission = require("admission")
local resolution = require("resolution")
local funcs = require("funcs")
local bounds = require("bounds")
local uuid = require("uuid")
local M = {}
type Call = (string, unknown) -> (unknown, string?)
type Admit = (admission.Request, string?) -> (admission.Admitted?, resolution.Reply?)
local function fault(reply: resolution.Reply?): string
    local value = reply and reply.error
    if not value then return "Agent launch was not admitted" end
    return value.code .. ": " .. value.message
end
local function call_function(target: string, input: unknown): (unknown, string?)
    local raw, err = funcs.call(target, input)
    if err then return nil, tostring(err) end
    return raw, nil
end
-- The host setup a launch of the definition needs: host-selected roots are
-- associated, and a root whose location changed is associated again, before
-- admission grants from them.
local function setup(call: Call, request: {[string]: unknown}): ({[string]: unknown}?, string?)
    local raw, setup_error = call("bee.harness.binding:setup", request)
    local prepared = bounds.object(raw)
    if setup_error or not prepared or prepared.ok ~= true then
        return nil, setup_error and tostring(setup_error) or
            (prepared and type(prepared.error) == "string" and prepared.error or "Agent resource setup failed")
    end
    return prepared, nil
end

function M.run(workspace_id: string, definition_ref: string, thread_id: string?,
    origin_view: {view_id: string, instance_id: string}?, phase: ((string) -> ())?, brief: string?, resume_ref: string?, account: string?): (admission.Admitted?, string?)
    if phase then phase("Checking installed driver") end
    local overrides: {[string]: unknown}? = nil
    if resume_ref or account then
        overrides = {}
        if resume_ref then overrides.resume_ref = resume_ref end
        if account then overrides.account = account end
    end
    local plan, refused = resolution.resolve(definition_ref, nil, workspace_id, nil, nil, nil, nil, nil, nil, overrides)
    if not plan then return nil, fault(refused) end
    if phase then phase("Preparing agent resources") end
    local prepared, setup_error = setup(call_function, {workspace_id = workspace_id, definition_ref = definition_ref,
        expected_plan_digest = plan.plan_digest, overrides = overrides})
    if not prepared then return nil, setup_error end
    local request_id, request_error = uuid.v7()
    if not request_id then return nil, "Agent request identity: " .. tostring(request_error) end
    if phase then phase("Creating session and thread") end
    local admitted, admission_error = admission.admit_request({request_id = request_id,
        definition_ref = definition_ref, expected_plan_digest = plan.plan_digest,
        workspace_id = workspace_id, thread_id = thread_id, brief = brief or "", mode = plan.mode, workdir = prepared.workdir,
        overrides = overrides, origin_view = origin_view})
    if not admitted then return nil, fault(admission_error) end
    return admitted, nil
end

-- restore admits a saved window's continuation after the same host setup a
-- new launch of its definition runs.
function M.restore(request: admission.Request, operation_key: string?, call: Call?, admit: Admit?): (admission.Admitted?, resolution.Reply?)
    local prepared, setup_error = setup(call or call_function, {workspace_id = request.workspace_id, definition_ref = request.definition_ref,
        expected_plan_digest = request.expected_plan_digest, saved_profile_id = request.saved_profile_id,
        saved_profile_revision = request.saved_profile_revision, overrides = request.overrides})
    if not prepared then return nil, {ok = false, error = {code = "UNAVAILABLE", message = tostring(setup_error)}, value = nil} end
    local admitted_request = request
    if prepared.workdir ~= nil and request.workdir == nil then
        local workdir = bounds.id(prepared.workdir)
        if not workdir or workdir:find("[/\\]") or workdir == "." or workdir == ".." then
            return nil, {ok = false, error = {code = "UNAVAILABLE", message = "Agent resource setup returned an invalid workdir"}, value = nil}
        end
        admitted_request = {request_id = request.request_id, definition_ref = request.definition_ref, workspace_id = request.workspace_id,
            brief = request.brief, mode = request.mode, workdir = workdir, thread_id = request.thread_id, thread_title = request.thread_title,
            placement = request.placement, placement_override = request.placement_override, expected_plan_digest = request.expected_plan_digest,
            continuation = request.continuation, saved_profile_id = request.saved_profile_id, saved_profile_revision = request.saved_profile_revision,
            parent_action_id = request.parent_action_id, origin_view = request.origin_view, agent_ref = request.agent_ref,
            owner_component_revision = request.owner_component_revision, spec_digest = request.spec_digest, overrides = request.overrides}
    end
    return (admit or admission.admit_request)(admitted_request, operation_key)
end

return M

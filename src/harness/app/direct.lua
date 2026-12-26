-- SPDX-License-Identifier: MIT
local admission = require("admission")
local resolution = require("resolution")
local funcs = require("funcs")
local bounds = require("bounds")
local uuid = require("uuid")
local M = {}
type Object = {[string]: unknown}
type Call = (string, unknown) -> (unknown, string?)
type Admit = (admission.Request, resolution.Plan, string?) -> (admission.Admitted?, resolution.Reply?)
local function call_function(target: string, input: unknown): (unknown, string?)
    local raw, err = funcs.call(target, input)
    if err then return nil, tostring(err) end
    return raw, nil
end
-- The plan and working folder of a start, resolved and set up by the host:
-- host-selected roots are associated, and a root whose location changed is
-- associated again, before admission grants from them.
local function setup(call: Call, request: Object): (resolution.Plan?, string?, resolution.Reply?)
    local raw, setup_error = call("bee.harness.binding:setup", request)
    local prepared = bounds.object(raw)
    if setup_error or not prepared or prepared.ok ~= true or not bounds.object(prepared.plan) then
        local message = setup_error or (prepared and bounds.text(prepared.error, 4096)) or "Agent resource setup failed"
        return nil, nil, resolution.fail(prepared and bounds.id(prepared.code) or "UNAVAILABLE", tostring(message))
    end
    local workdir: string? = nil
    if prepared.workdir ~= nil then
        workdir = bounds.id(prepared.workdir)
        if not workdir or workdir:find("[/\\]") or workdir == "." or workdir == ".." then return nil, nil, resolution.fail("UNAVAILABLE", "Agent resource setup returned an invalid workdir") end
    end
    return prepared.plan :: resolution.Plan, workdir, nil
end

function M.run(workspace_id: string, definition_ref: string, thread_id: string?,
    origin_view: {view_id: string, instance_id: string}?, phase: ((string) -> ())?, brief: string?, overrides: Object?): (admission.Admitted?, resolution.Reply?)
    if phase then phase("Preparing agent resources") end
    local plan, workdir, refused = setup(call_function, {workspace_id = workspace_id, definition_ref = definition_ref, overrides = overrides})
    if not plan then return nil, refused end
    local request_id, request_error = uuid.v7()
    if not request_id then return nil, resolution.fail("UNAVAILABLE", "Agent request identity: " .. tostring(request_error)) end
    if phase then phase("Creating session and thread") end
    return admission.admit({request_id = request_id, definition_ref = definition_ref, workspace_id = workspace_id, thread_id = thread_id,
        brief = brief or "", mode = plan.mode, workdir = workdir, overrides = plan.spawn_overrides, origin_view = origin_view}, plan)
end

-- restore admits a saved window's continuation under today's plan of its
-- definition and saved profile, after the same host setup a new launch runs.
function M.restore(request: admission.Request, operation_key: string?, call: Call?, admit: Admit?): (admission.Admitted?, resolution.Reply?)
    local plan, workdir, refused = setup(call or call_function, {workspace_id = request.workspace_id, definition_ref = request.definition_ref,
        mode = "window", saved_profile_id = request.saved_profile_id, overrides = request.overrides})
    if not plan then return nil, refused end
    request.workdir = request.workdir or workdir
    return (admit or admission.admit)(request, plan, operation_key)
end

return M

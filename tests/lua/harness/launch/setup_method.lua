-- MIT. The host setup of one start, by itself.
local bounds = require("bounds")
local resolution = require("resolution")
local setup = require("setup")
local part_request = require("part_request")
local function handle(value: unknown): {[string]: unknown}
    local asked = assert(bounds.object(value))
    local expected = asked.expected_plan_digest
    asked.expected_plan_digest = nil
    asked.request_id, asked.brief = "setup", ""
    local request, invalid = part_request.decode_request(asked)
    if not request then return {ok = false, error = invalid} end
    local plan, refused = resolution.resolve(request.definition_ref, request.mode, request.workspace_id, request.saved_profile_id, request.saved_profile_revision, request.overrides)
    if plan and expected ~= nil and plan.plan_digest ~= expected then return {ok = false, error = "selected launch plan changed"} end
    local workdir: string? = nil
    if plan then workdir, refused = setup.run(plan, request.workspace_id, request.workdir) end
    if refused then return {ok = false, error = refused.error and refused.error.message} end
    return {ok = true, workdir = workdir}
end
return {handle = handle}

local funcs = require("funcs")
local security = require("security")
local ctx = require("ctx")
local uuid = require("uuid")
local bounds = require("bounds")
local resolution = require("resolution")
local profile_values = require("profile_values")
local profiles = require("profiles")
local definitions = require("definitions")
local resources = require("resources")
local trust = require("trust")
local database = require("database")
local ask = require("ask")
local grants = require("grants")
local profile_grants = require("profile_grants")
local M = {}
type Object = {[string]: unknown}
local function invoke(target: string, request: Object): (unknown, unknown) return funcs.call(target, request) end
-- The Needs you question names the saved profile the approval stays with.
function M.prompt(driver: string, profile: string, folder: string): string
    return "Trust this folder for " .. driver .. " · " .. profile .. "?\n" .. folder .. "\nBee remembers your approval for this profile and folder until you revoke it."
end
function M.run(plan: resolution.Plan, workspace: string, workdir: string?, executor: funcs.Executor): string?
    local profile = plan.effective_profile
    local placement = profile and profile.placement
    if plan.mode ~= "window" or not plan.saved_profile_id or not placement or placement.kind ~= "native" or placement.home ~= "private" then return nil end
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta())
    if not meta or meta.definition_id ~= "bee.harness.app:app" or ctx.get("bee.gateway.binding") ~= nil
        or not security.can("bee.approvals.decide", workspace) then return nil end
    local descriptor, _, schema_error = profile_values.schema(plan.binding_ref)
    if schema_error then return schema_error end
    local fields = descriptor and bounds.object(descriptor.options.fields)
    local field = fields and bounds.object(fields.folder_trust)
    local mapping = field and bounds.object(field.trust)
    if not mapping or mapping.unsupported == true then return nil end
    local launch, launch_error = definitions.load(plan.definition_ref)
    if not launch then return launch_error end
    local name = workdir or (launch.workdir_policy.kind == "declared_resource" and launch.workdir_policy.resource_ref or nil)
    if not name then return nil end
    local raw, list_error = executor:call("bee.resources.binding:list", {workspace_id = workspace})
    local listed = bounds.object(raw)
    local value = listed and bounds.object(listed.value)
    local associations = value and bounds.array(value.associations, 128)
    if list_error or not listed or listed.ok ~= true or not associations then return "Folder consent resources are unavailable" end
    local root: string? = nil
    local path: string? = nil
    for _, item in ipairs(associations) do
        local association = bounds.object(item)
        local ref = association and bounds.id(association.root_ref)
        if association and association.name == name and ref then
            root = resources.directory(ref)
            path = bounds.subpath(association.subpath)
        end
    end
    if not root or not path then return "Folder consent requires an admitted working folder" end
    local native_executor, executor_error = resources.executor()
    if not native_executor then return executor_error end
    local physical, physical_error = trust.admit(root .. (path ~= "" and ("/" .. path) or ""), {root}, native_executor,
        mapping.repository_root == true, bounds.ids(mapping.project_config, true))
    if not physical then return physical_error end
    local reply, save_error = funcs.call("bee.harness.binding:call", {operation = "get", workspace_id = workspace, profile_id = plan.saved_profile_id})
    local answer = bounds.object(reply)
    local saved = answer and answer.ok == true and bounds.object(answer.value) or nil
    local parent_id = saved and bounds.id(saved.grant_id)
    local saved_profile = saved and bounds.object(saved.profile)
    local saved_name = saved_profile and bounds.line(saved_profile.name, profiles.MAX_NAME_BYTES)
    if not saved or not parent_id or not saved_name or saved.revision ~= plan.saved_profile_revision then return save_error and tostring(save_error) or "Selected profile changed" end
    local db, open_error = database.open()
    if not db then return open_error end
    local parent, parent_error = grants.read(db, parent_id)
    if not parent or parent_error then db:release(); return parent_error or "Profile consent is unavailable" end
    local active_error = profile_grants.live(db, parent)
    if active_error then db:release(); return active_error end
    local existing, existing_error = profile_grants.folder(db, parent, physical, plan.binding_ref)
    db:release()
    if existing_error then return existing_error end
    if existing then return nil end
    local target: Object = {parent_grant_id = parent_id, canonical_workdir = physical, driver_binding_ref = plan.binding_ref, folder_trust = "approved-workdir"}
    local view, wait_error = ask.person(invoke, ask.changes, {contract_version = 2, workspace_id = workspace,
        idempotency_key = "folder-consent:" .. assert(uuid.v7()), request_kind = "permission", policy = "configuration-setup",
        presentation = "inbox", proposal = {kind = "operation", ref = profile_grants.FOLDER_TRUST, revision = "1", payload = target},
        prompt = {text = M.prompt(plan.driver_id, saved_name, physical)}})
    if not view then return wait_error end
    return view.decision ~= "approved" and "Folder trust was not approved" or nil
end
return M

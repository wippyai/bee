local funcs = require("funcs")
local security = require("security")
local ctx = require("ctx")
local uuid = require("uuid")
local bounds = require("bounds")
local resolution = require("resolution")
local profiles = require("profiles")
local resources = require("resources")
local folders = require("folders")
local trust = require("trust")
local database = require("database")
local ask = require("ask")
local grants = require("grants")
local profile_grants = require("profile_grants")
local M = {}
type Object = {[string]: unknown}
local function invoke(target: string, request: Object): (unknown, unknown) return funcs.call(target, request) end
function M.prompt(driver: string, profile: string, folder: string): string
    return "Trust " .. folder .. " for " .. driver .. " · " .. profile .. "?"
end
-- Returns why the start is refused. An opening by the person asks or says why it
-- cannot; later starts ask where they can.
function M.run(plan: resolution.Plan, workspace: string, root_ref: string, subpath: string, opening: boolean): string?
    local placement = plan.effective_profile.placement
    local provider = plan.effective_profile.provider
    local options = provider and provider.options
    if not options or options.folder_trust ~= "approved-workdir" then return nil end
    if plan.mode ~= "window" or not plan.saved_profile_id or not placement or placement.kind ~= "native" or placement.home ~= "private" then return nil end
    -- Only the person's window start asks; a gateway start needs a live grant.
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta())
    if not meta or meta.definition_id ~= "bee.harness.app:app" or ctx.get("bee.gateway.binding") ~= nil then return nil end
    local asks = security.can("bee.approvals.decide", workspace)
    if not asks and not opening then return nil end
    local descriptor = plan.choice.descriptor
    local fields = descriptor and bounds.object(descriptor.options.fields)
    local field = fields and bounds.object(fields.folder_trust)
    local mapping = field and bounds.object(field.trust)
    if not mapping or mapping.unsupported == true then return nil end
    local root = folders.directory(root_ref)
    if not root then return "Folder consent requires an admitted working folder" end
    local native_executor, executor_error = resources.executor()
    if not native_executor then return executor_error end
    local project_config = bounds.ids(mapping.project_config, true)
    local physical, physical_error = trust.admit(root .. (subpath ~= "" and ("/" .. subpath) or ""), {root}, native_executor,
        mapping.repository_root == true)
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
    local existing, existing_error = profile_grants.folder(db, parent, physical, plan.choice.binding.binding_id)
    db:release()
    if existing_error then return existing_error end
    local config, config_error = trust.project_config(native_executor, physical, project_config, nil, profile_grants.approved_config(existing))
    if not config then return config_error end
    if existing and #config.changes == 0 then return nil end
    if not asks then
        if existing then return trust.refusal(config.changes[1]) end
        return "Folder trust needs your approval, which this start cannot ask for. Start it from Agents to review it, or set the profile's folder trust to ask"
    end
    local target: Object = {parent_grant_id = parent_id, canonical_workdir = physical, driver_binding_ref = plan.choice.binding.binding_id, folder_trust = "approved-workdir",
        access_summary = "Start the agent in this folder without its trust question"}
    -- The card shows this content, and the approval grants exactly it.
    local files: {Object} = {}
    for _, file in ipairs(config.files) do files[#files + 1] = {path = file.path, content = file.content} end
    -- A request holding file content is read and decided on this node alone:
    -- hive peers reach the requests their policy admits them to.
    local policy = "configuration-setup"
    if #files > 0 then target.project_config, policy = files, "folder-configuration" end
    if existing then
        local differences: {Object} = {}
        for _, change in ipairs(config.changes) do differences[#differences + 1] = {path = change.path, change = change.change} end
        target.project_config_changes = differences
    end
    local view, wait_error = ask.person(invoke, ask.changes, {contract_version = 2, workspace_id = workspace,
        idempotency_key = "folder-consent:" .. assert(uuid.v7()), request_kind = "permission", policy = policy,
        presentation = "inbox", proposal = {kind = "operation", ref = profile_grants.FOLDER_TRUST, revision = "1", payload = target},
        prompt = {text = M.prompt(plan.choice.binding.driver_id, saved_name, physical)}})
    if not view then return wait_error end
    return view.decision ~= "approved" and "Folder trust was not approved. Start it again to be asked, or set the profile's folder trust to ask" or nil
end
return M

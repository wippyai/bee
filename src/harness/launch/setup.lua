-- MIT. What a start needs of its host before it is admitted: the workspace's
-- folder names and the credentials its definition declares. The host selects
-- every root; a caller chooses only a folder under an admitted one, where the
-- definition and its launch policy both allow that.
local funcs = require("funcs")
local hash = require("hash")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local definition = require("definition")
local folders = require("folders")
local database = require("database")
local resolution = require("resolution")
local folder_consent = require("folder_consent")
local part_request = require("part_request")
local M = {}
type Object = {[string]: unknown}
type Place = {name: string, root_ref: string, subpath: string}
local SETUP = "bee.harness.launch:harness_setup"
local STANDARD_PROJECT_ROOT = "bee.env:workspace_root"
local PROVISIONED_PROJECT_ROOT = "bee.env:project_root"
local fail = resolution.fail
local function read_workspace(workspace_id: string): (unknown, string?)
    local reply, err = funcs.call("bee.node.binding:read", {workspace_id = workspace_id})
    if err then return nil, tostring(err) end
    return reply, nil
end
function M.workspace_folder(workspace: string): (string?, string?)
    return definition.workspace_folder(workspace, read_workspace, folders.directory)
end
-- project_root places the workspace's own folder under the configured root,
-- or under the folder the node was given when the standard root lies elsewhere.
local function project_root(workspace_dir: string, configured: string): (string?, string?, string?)
    local subpath, refused = definition.workspace_subpath(workspace_dir, configured, folders.directory)
    if subpath then return configured, subpath, nil end
    local base = folders.directory(configured)
    if configured ~= STANDARD_PROJECT_ROOT or not base or base:sub(1, 1) ~= "/" or definition.contains_path(base, workspace_dir) then
        return nil, nil, refused or "workspace folder is outside host project root"
    end
    local provisioned, provisioned_error = definition.workspace_subpath(workspace_dir, PROVISIONED_PROJECT_ROOT, folders.directory)
    if not provisioned then return nil, nil, provisioned_error or refused end
    return PROVISIONED_PROJECT_ROOT, provisioned, nil
end
local function host_roots(): (Object?, string?)
    local entry = registry.get(SETUP)
    local data = entry and bounds.object(entry.data)
    local roots = data and bounds.object(data.roots)
    if not roots then return nil, "host setup roots unavailable" end
    return roots, nil
end
local function host_place(workspace: string, name: string, project: boolean): (Place?, string?)
    local roots, roots_error = host_roots()
    if not roots then return nil, roots_error end
    local root = bounds.id(roots[name])
    if not root then return nil, "host setup has no root for " .. name end
    if not project then return {name = name, root_ref = root, subpath = ""}, nil end
    local workspace_dir, folder_error = M.workspace_folder(workspace)
    if not workspace_dir then return nil, folder_error end
    local root_ref, subpath, refused = project_root(workspace_dir, root)
    if not root_ref or not subpath then return nil, refused end
    return {name = name, root_ref = root_ref, subpath = subpath}, nil
end
-- chosen_place is the folder a caller or its saved profile names, where the
-- host admits it. The name is derived from that folder, so one folder is one
-- name however often and however it is chosen.
local function chosen_place(folder: part_request.Folder): (Place?, resolution.Reply?)
    local placed, code, refused = folders.place(folder.root_ref, folder.path, "workdir", "write")
    if not placed then return nil, fail(code or "DENIED", refused or "the working folder is unavailable") end
    local digest = hash.sha256(placed.root_ref .. "\n" .. placed.subpath)
    if not digest then return nil, fail("UNAVAILABLE", "the working folder could not be named") end
    return {name = "folder-" .. digest:sub(1, 32), root_ref = placed.root_ref, subpath = placed.subpath}, nil
end
-- work_place is where an agent of this plan works, before it has a name. The
-- session's open and every start of its agent ask it, so a folder the host
-- refuses is refused at open.
function M.work_place(plan: resolution.Plan, workspace: string, workdir: part_request.Workdir?): (Place?, resolution.Reply?)
    local folder: part_request.Workdir? = workdir or plan.effective_profile.workdir
    if type(folder) == "table" then
        if not resolution.overrides(plan, "workdir") then return nil, fail("FORBIDDEN", "the launch does not allow a workdir override") end
        return chosen_place(folder)
    end
    if folder then
        local db, open_error = database.open()
        if not db then return nil, fail("STORAGE", open_error or "open node store") end
        local named, code, refused = folders.find(db, workspace, folder, "write", nil)
        db:release()
        if not named then return nil, fail(code or "DENIED", refused or "folder " .. folder .. " is unavailable") end
        return {name = folder, root_ref = named.root_ref, subpath = named.subpath}, nil
    end
    if plan.definition.workdir_policy.kind ~= "declared_resource" then return nil, nil end
    local place, refused = host_place(workspace, tostring(plan.definition.workdir_policy.resource_ref), true)
    if not place then return nil, fail("UNAVAILABLE", refused or "workspace folder unavailable") end
    return place, nil
end
-- consent asks the person to trust the working folder where the driver wants
-- its folder trusted and the person is the one who starts. opening is the
-- person's own opening of the session.
function M.consent(plan: resolution.Plan, workspace: string, place: Place?, opening: boolean): resolution.Reply?
    local refused = place and folder_consent.run(plan, workspace, place.root_ref, place.subpath, opening) or nil
    return refused and fail("DENIED", refused) or nil
end
-- run readies the host for one start and names its working folder. A caller
-- without the right to set the host up starts with what is there.
function M.run(plan: resolution.Plan, workspace: string, workdir: part_request.Workdir?): (string?, resolution.Reply?)
    if not security.can("bee.harness.setup", workspace) then
        if type(workdir) == "table" then return nil, fail("FORBIDDEN", "setup is not authorized") end
        return workdir, nil
    end
    local launch = plan.definition
    local work, work_refused = M.work_place(plan, workspace, workdir)
    if work_refused then return nil, work_refused end
    local places: {Place} = {}
    if work then places[1] = work end
    if launch.session_resource then
        local session, session_error = host_place(workspace, launch.session_resource, false)
        if not session then return nil, fail("UNAVAILABLE", session_error or "session folder unavailable") end
        places[#places + 1] = session
    end
    local placement = plan.effective_profile.placement
    local scope, scope_error = security.named_scope("bee.harness.launch:harness_setup_execution_scope")
    local executor = scope and funcs.new():with_scope(scope)
    if not executor then return nil, fail("UNAVAILABLE", tostring(scope_error or "setup scope unavailable")) end
    local raw, call_error = executor:call("bee.harness.binding:setup_backend", {workspace_id = workspace, definition_ref = plan.definition_ref,
        expected_definition_digest = launch.digest, placement_kind = plan.choice.placement_binding.placement_kind, private_home = placement ~= nil and placement.kind == "native" and placement.home == "private"})
    local reply = bounds.object(raw)
    if call_error or not reply or reply.ok ~= true then return nil, fail("UNAVAILABLE", tostring(call_error or (reply and reply.error) or "setup reply")) end
    local db, open_error = database.open()
    if not db then return nil, fail("STORAGE", open_error or "open node store") end
    for _, place in ipairs(places) do
        local code, refused = folders.define(db, {workspace_id = workspace, name = place.name, root_ref = place.root_ref, subpath = place.subpath, access = "write"})
        if code then db:release(); return nil, fail(code, refused or "name folder " .. place.name) end
    end
    db:release()
    local untrusted = M.consent(plan, workspace, work, false)
    if untrusted then return nil, untrusted end
    return work and work.name or nil, nil
end
return M

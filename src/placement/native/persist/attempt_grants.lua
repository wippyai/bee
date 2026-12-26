-- MIT. The folders an attempt holds, as rows of the one grants table. They are
-- written with the attempt, name the folder itself, belong to that attempt
-- alone and end with it. Every use of one of them checks it here.
local sql = require("sql")
local bounds = require("bounds")
local clock = require("clock")
local grants = require("grants")
local folders = require("folders")
local identity = require("identity")
local types = require("types")
local M = {}
type Held = {grant_id: string, workspace_id: string, name: string, root_ref: string, subpath: string, access: types.Access, directory: string}
-- workspace is where a grant is listed; an attempt outside every workspace is
-- the node's own.
local function workspace_of(spec: types.Spec): string return spec.workspace_id or "node" end
-- write gives the attempt every folder its spec names, in the transaction
-- that records it. A file scope of a saved profile rests on that profile's
-- own grant and ends with it.
function M.write(tx: sql.Transaction, spec: types.Spec): (string?, string?)
    local node, node_error = identity.node()
    if not node then return "UNAVAILABLE", node_error or "node identity is unavailable" end
    local now = clock.milliseconds()
    local parent: grants.Grant? = nil
    if spec.authority_grant_id then
        local read_error: string? = nil
        parent, read_error = grants.read(tx, spec.authority_grant_id)
        if not parent then return "DENIED", read_error or "the saved profile's approval is missing" end
    end
    local function give(id: string, workspace: string, name: string, root_ref: string, subpath: string, access: types.Access, under: grants.Grant?): (string?, string?)
        local directory, code, refused = folders.admit(root_ref, access)
        if not directory then return code or "DENIED", refused end
        local grant, grant_error = grants.consent(tx, {grant_id = id, domain = grants.ATTEMPT, owner_node = node, workspace_id = workspace, holder = spec.attempt_id,
            actor = spec.owner_id, subject = {principal_id = spec.owner_id, audience = spec.attempt_id},
            scope = {type = "folder", parameters = {name = name, root_ref = root_ref, subpath = subpath, access = access, directory = directory}},
            terms = {kind = "attempt"}, metadata = {attempt_id = spec.attempt_id, title = spec.title}, kind = "host_policy", source = "start", parent = under, now = now})
        if not grant then return "DENIED", grant_error or "folder " .. name .. " was not granted" end
        return nil, nil
    end
    for _, folder in ipairs(spec.resources) do
        local code, refused = give(folder.grant_ref, workspace_of(spec), folder.name, folder.root_ref, folder.subpath, folder.access, nil)
        if code then return code, refused end
    end
    for _, file in ipairs(spec.profile_grants) do
        if not parent then return "DENIED", "a file scope needs its saved profile's approval" end
        local code, refused = give(file.grant_ref, file.workspace_id, file.name, file.root_ref, file.subpath, file.access, parent)
        if code then return code, refused end
    end
    return nil, nil
end
-- check reads one folder of an attempt as it stands: still granted to that
-- attempt, and still the directory the host admits.
function M.check(db: sql.DB | sql.Transaction, attempt_id: string, grant_id: string): (Held?, string?)
    local grant, read_error = grants.read(db, grant_id)
    if not grant then return nil, read_error or "the folder grant is missing" end
    if grant.domain ~= grants.ATTEMPT then return nil, "the grant gives no folder" end
    local refused = grants.allowed(grant, attempt_id, grant.workspace_id, clock.milliseconds())
    if refused then return nil, refused end
    local scope = bounds.object(grant.scope.parameters)
    local name, root_ref, subpath = scope and bounds.id(scope.name), scope and bounds.id(scope.root_ref), scope and bounds.subpath(scope.subpath)
    local access: types.Access? = nil
    if scope and scope.access == "read" then access = "read" elseif scope and scope.access == "write" then access = "write" end
    if not scope or not name or not root_ref or not subpath or not access then return nil, "the folder grant is corrupt" end
    local directory, _, admit_error = folders.admit(root_ref, access)
    if not directory then return nil, admit_error end
    if directory ~= scope.directory then return nil, "folder root " .. root_ref .. " now names another directory" end
    return {grant_id = grant.grant_id, workspace_id = grant.workspace_id, name = name, root_ref = root_ref, subpath = subpath, access = access, directory = directory}, nil
end
return M

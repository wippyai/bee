local grants = require("grants")
local bounds = require("bounds")
local clock = require("clock")
local ended = require("ended")
local M = {}
M.FOLDER_TRUST = "bee.harness.profiles:folder_trust"
function M.live(tx: sql.Transaction | sql.DB, record: grants.Grant): string?
    local seen: {[string]: boolean} = {}
    local current = record
    for _ = 1, 16 do
        if grants.state(current, clock.milliseconds()) ~= "active" then return "profile consent is no longer active" end
        local parameters = bounds.object(current.scope.parameters)
        local parent = parameters and bounds.id(parameters.parent_grant_id)
        if current.provenance.kind ~= "delegated" and not parent then return nil end
        local id = parent or bounds.id(current.provenance.approving_grant_id)
        if not id or seen[id] then return "invalid delegated profile provenance" end
        seen[id] = true
        local parent, err = grants.read(tx, id)
        if not parent then return err or "approving profile grant is missing" end
        current = parent
    end
    return "delegated profile provenance exceeds its bound"
end
function M.folder(tx: sql.Transaction | sql.DB, parent: grants.Grant, workdir: string, binding: string): (grants.Grant?, string?)
    if parent.domain ~= "profile_choices" or M.live(tx, parent) then return nil, nil end
    local records, err = grants.find(tx, {domain = "profile_choices", owner_node = parent.owner_node,
        workspace_id = parent.workspace_id, metadata_key = "folder_profile_grant", metadata_value = parent.grant_id, active = true})
    if not records then return nil, err end
    for _, record in ipairs(records) do
        local parameters = bounds.object(record.scope.parameters)
        local configuration = parameters and bounds.object(parameters.configuration)
        local provider = configuration and bounds.object(configuration.provider)
        local options = provider and bounds.object(provider.options)
        if record.provenance.kind == "decision" and parameters and parameters.parent_grant_id == parent.grant_id
            and parameters.canonical_workdir == workdir and configuration and configuration.driver_binding_ref == binding
            and options and options.folder_trust == "approved-workdir" and not M.live(tx, record) then return record, nil end
    end
    return nil, nil
end
-- folder_decided keeps the person's trust of one folder with the saved
-- profile consent it was asked under. Only the person's own Agents app asks.
type FolderRows = {consent: (string) -> (grants.Grant?, string?)}
function M.folder_rows(tx: sql.Transaction): FolderRows
    return {consent = function(id: string): (grants.Grant?, string?)
        local grant, err = grants.read(tx, id)
        if not grant or grant.domain ~= "profile_choices" or M.live(tx, grant) then return nil, err or "Profile consent is no longer active" end
        return grant, nil
    end}
end
function M.folder_decided(rows: FolderRows, issue: grants.Issue, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    if request.requester_definition ~= "bee.harness.app:app" then return "DENIED: folder trust is asked by the Agents app" end
    local target = request.payload
    local workdir, binding, id = bounds.text(target.canonical_workdir, 4096), bounds.id(target.driver_binding_ref), bounds.id(target.parent_grant_id)
    if not workdir or not binding or not id or target.folder_trust ~= "approved-workdir" then return "INVALID_STATE: the folder trust request is malformed" end
    local parent, err = rows.consent(id)
    if not parent or parent.workspace_id ~= request.workspace_id then return "DENIED: " .. (err or "Profile consent belongs to another workspace") end
    local parameters = bounds.object(parent.scope.parameters)
    local configuration = parameters and bounds.object(parameters.configuration)
    local profile = bounds.id(parent.metadata.profile_id)
    if not configuration or configuration.driver_binding_ref ~= binding or not profile then return "DENIED: Folder trust selects a different profile driver" end
    return issue({domain = "profile_choices", subject = bounds.id(parent.subject.principal_id), audience = bounds.id(parent.subject.audience),
        scope = {type = "exact", parameters = {profile_id = profile, parent_grant_id = id, canonical_workdir = workdir,
            configuration = {driver_binding_ref = binding, provider = {options = {folder_trust = "approved-workdir"}}}}},
        terms = {kind = "until_revoked", time_basis = "absolute"},
        metadata = {profile_id = profile, folder_profile_grant = id, canonical_workdir = workdir}})
end
return M

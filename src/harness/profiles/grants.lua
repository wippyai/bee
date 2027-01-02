local grants = require("grants")
local bounds = require("bounds")
local clock = require("clock")
local ended = require("ended")
local canonical = require("canonical")
local hash = require("hash")
local M = {}
type Approved = {path: string, sha256: string}
-- Files a person can be asked about at once.
local MAX_CONFIG_FILES = 64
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
-- The project configuration a folder grant approves; one recording none
-- approves none.
function M.approved_config(record: grants.Grant?): {Approved}
    local parameters = record and bounds.object(record.scope.parameters)
    local result: {Approved} = {}
    for _, raw in ipairs(parameters and bounds.dense_list(parameters.project_config, MAX_CONFIG_FILES, "project configuration") or {}) do
        local item = bounds.object(raw)
        local path, digest = item and bounds.text(item.path, 512), item and bounds.id(item.sha256)
        if path and digest then result[#result + 1] = {path = path, sha256 = digest} end
    end
    return result
end
-- Only the person's Agents app asks.
type FolderRows = {consent: (string) -> (grants.Grant?, string?),
    replace: (grants.Grant, string, string, {Approved}, string) -> (boolean?, string?)}
function M.folder_rows(tx: sql.Transaction): FolderRows
    return {consent = function(id: string): (grants.Grant?, string?)
        local grant, err = grants.read(tx, id)
        if not grant or grant.domain ~= "profile_choices" or M.live(tx, grant) then return nil, err or "Profile consent is no longer active" end
        return grant, nil
    end,
    -- Ends the folder's approval of another configuration; true when the live
    -- one approves this one.
    replace = function(parent: grants.Grant, workdir: string, binding: string, config: {Approved}, actor: string): (boolean?, string?)
        while true do
            local record, err = M.folder(tx, parent, workdir, binding)
            if err then return nil, err end
            if not record then return false, nil end
            if canonical.encode(M.approved_config(record)) == canonical.encode(config) then return true, nil end
            local refused = grants.revoke(tx, record, record.revision, actor, clock.milliseconds())
            if refused then return nil, refused end
        end
    end}
end
-- The digests of the content the person was shown.
local function approved(shown: unknown): ({Approved}?, string?)
    local result: {Approved} = {}
    if shown == nil then return result, nil end
    local rows = bounds.dense_list(shown, MAX_CONFIG_FILES, "project configuration")
    if not rows then return nil, "INVALID_STATE: the folder trust request is malformed" end
    for _, raw in ipairs(rows) do
        local item = bounds.object(raw)
        local path, content = item and bounds.text(item.path, 512), item and item.content
        local digest = type(content) == "string" and hash.sha256(content) or nil
        if not path or not digest then return nil, "INVALID_STATE: the folder trust request is malformed" end
        result[#result + 1] = {path = path, sha256 = digest}
    end
    return result, nil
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
    local config, invalid = approved(target.project_config)
    if not config then return invalid end
    local decider = request.decider_id
    if not decider then return "FORBIDDEN: only an approved request grants" end
    local held, replace_error = rows.replace(parent, workdir, binding, config, decider)
    if held == nil then return replace_error end
    if held then return nil end
    return issue({domain = "profile_choices", subject = bounds.id(parent.subject.principal_id), audience = bounds.id(parent.subject.audience),
        scope = {type = "exact", parameters = {profile_id = profile, parent_grant_id = id, canonical_workdir = workdir, project_config = config,
            configuration = {driver_binding_ref = binding, provider = {options = {folder_trust = "approved-workdir"}}}}},
        terms = {kind = "until_revoked", time_basis = "absolute"},
        metadata = {profile_id = profile, folder_profile_grant = id, canonical_workdir = workdir}})
end
return M

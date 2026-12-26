-- MIT. Authority for the approvals authority.
local security = require("security")
local bounds = require("bounds")
local resources = require("resources")
local part_model = require("part_model")
local part_values = require("part_values")
local M = {}
type Row = part_model.Row
local node = part_values.node
local text = part_values.text
local function authenticated_definition(actor: string): string?
    local definition: string? = nil
    local current = security.actor()
    if current and current:id() == actor then
        local metadata = current:meta()
        if type(metadata) == "table" then definition = bounds.id(metadata.definition_id) end
    end
    return definition
end
local function eligible(actor: string, row: Row): (boolean, string?)
    local workspace_id = text(row.workspace_id) or ""
    if not security.can(part_model.DECIDE, workspace_id) then return false, nil end
    local policies, policies_error = resources.policies()
    if not policies then return false, policies_error end
    local policy = policies[text(row.policy) or ""]
    if not policy then return false, nil end
    local definition = authenticated_definition(actor)
    for _, approver in ipairs(policy.approvers) do
        if type(approver) == "string" and approver == actor then return true, nil end
        if type(approver) == "table" and definition and approver.definition_id == definition then return true, nil end
        if type(approver) == "table" and approver.hive_peers == true and part_model.hive_peer(actor) then return true, nil end
    end
    return false, nil
end
function M.node(): (string?, string?)
    return node()
end
M.authenticated_definition = authenticated_definition
M.eligible = eligible
return M

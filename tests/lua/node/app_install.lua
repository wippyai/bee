-- MIT. Composes what activation installs for a test application that offers
-- agent tools: its generated policies, database, grant record and the
-- admission that binds the generated policies to the application.
local registry = require("registry")
local bounds = require("bounds")
local model = require("capability_model")
local grants = require("capability_grants")
local M = {}
type Object = {[string]: unknown}
type Installed = {ids: {string}, tools_policy: string}

local function vocabulary(): model.Vocabulary
    return assert(model.decode(assert(registry.get("bee.capability:catalog"))))
end

local function request(app: string, capability: string, parameters: Object): Object
    return {application = app, package = "test", capability = capability, parameters = parameters, template_revision = 1,
            catalog_revision = model.revisions(vocabulary(), capability), reason = "test"}
end

function M.install(workspace: string, app: string, tools: {string}): Installed
    local owner = "bee.gov.apps:" .. workspace .. "." .. app:gsub("[^%w]", "_")
    local proposal = assert(grants.propose(vocabulary(), owner, app, {
        request(app, "agent.tools", {tools = tools}),
        request(app, "app.database", {name = "notes"})}))
    local record = assert(grants.record(owner, workspace, app, proposal, "approval-" .. app, 1))
    local entries: {Object} = {record}
    local policy_ids: {string} = {}
    local tools_policy = ""
    for index, policy in ipairs(proposal.policies) do
        entries[#entries + 1] = policy
        policy_ids[#policy_ids + 1] = tostring(policy.id)
        local grant = proposal.capabilities[index]
        if grant and grant.capability == "agent.tools" then tools_policy = tostring(policy.id) end
    end
    for _, database in ipairs(proposal.databases) do entries[#entries + 1] = database end
    entries[#entries + 1] = {id = app .. "_admission", kind = "registry.entry",
        meta = {type = "bee.node.application_admission"},
        data = {bindings = {{definition_id = app, policies = policy_ids}}}}
    local changes = assert(registry.snapshot()):changes()
    local ids: {string} = {}
    for _, entry in ipairs(entries) do
        local id = assert(bounds.id(entry.id))
        changes:create({id = id, kind = assert(bounds.text(entry.kind, 160)), meta = bounds.object(entry.meta) or {}, data = entry.data})
        ids[#ids + 1] = id
    end
    assert(changes:apply())
    return {ids = ids, tools_policy = tools_policy}
end

function M.remove(ids: {string})
    local changes = assert(registry.snapshot()):changes()
    for _, id in ipairs(ids) do if registry.get(id) then changes:delete(id) end end
    assert(changes:apply())
end
return M

-- MIT. Preflight measurement of one registry entry for the Hub and private
-- overlay resolvers. A definition's authority lives in its data: modules,
-- security policies, actor, groups, the groups a policy joins, the contracts
-- a binding implements and lifecycle.
local artifact = require("artifact")
local canonical = require("canonical")
local hash = require("hash")
local bounds = require("bounds")
local lists = require("lists")
local requirement = require("requirement")
local source_check = require("source_check")
local preflight = require("preflight")
local policy_groups = require("policy_groups")
local M = {}
type Entry = {[string]: unknown}

-- snapshot marks an entry read from the registry: its loaded source is not
-- rechecked and its default metadata is the empty object the registry
-- materializes. An incoming entry is measured over its exact bytes, so its
-- digest matches the artifact's.
function M.entry(entry: Entry, package: string, snapshot: boolean?, snapshot_entries: {Entry}?): (preflight.Entry?, string?)
    local clean: Entry = {}
    -- `registry` is runtime provenance, never part of a definition.
    for field, value in pairs(entry) do if field ~= "registry" then clean[field] = value end end
    if snapshot and (clean.meta == nil or (type(clean.meta) == "table" and next(clean.meta) == nil)) then
        clean.meta = table.create(0, 1)
    end
    local id, kind = bounds.id(clean.id), bounds.id(clean.kind)
    if not id or not kind then return nil, "registry entry identity is invalid" end
    local encoded, encode_error = canonical.encode(clean, artifact.MAX_BYTES)
    if not encoded then return nil, "encode registry entry: " .. tostring(encode_error or "unknown error") end
    local digest, digest_error = hash.sha256(encoded)
    if not digest then return nil, tostring(digest_error or "measure registry entry") end
    local refs, refs_error = requirement.references(clean, snapshot_entries)
    if not refs then return nil, id .. ": " .. tostring(refs_error) end
    local data = bounds.object(clean.data)
    if not data then return nil, id .. ": registry entry configuration data is missing" end
    local modules, modules_error = lists.strings(data.modules, "entry modules", 32)
    if not modules then return nil, modules_error end
    local config_objects, config_lists, config_empty, shapes_error = artifact.config_shapes(data)
    if not config_objects or not config_lists or not config_empty then return nil, tostring(shapes_error or "measure entry configuration shapes") end
    local security = bounds.object(data.security)
    local grants, grants_error = lists.strings(security and security.policies or nil, "entry policies", 32)
    if not grants then return nil, grants_error end
    local lifecycle = bounds.object(data.lifecycle)
    local application_problem = artifact.application_problem(clean)
    local groups = policy_groups.KINDS[kind] and policy_groups.groups(id, data) or nil
    -- A binding's methods are "<contract> <function>" pairs.
    local binding_default, binding_methods = false, {} :: {string}
    if kind == "contract.binding" then
        for _, raw in ipairs(bounds.array(data.contracts, 64) or {}) do
            local bound = bounds.object(raw)
            local contract = bound and bounds.id(bound.contract) or nil
            if bound and bound.default == true then binding_default = true end
            for _, target in pairs(bound and bounds.object(bound.methods) or {}) do
                local method = bounds.id(target)
                if contract and method then binding_methods[#binding_methods + 1] = contract .. " " .. method end
            end
        end
        table.sort(binding_methods)
    end
    return {id = id, kind = kind, package = package, digest = digest,
        load_error = not snapshot and source_check.check(clean) or nil,
        references = refs, auto_start = lifecycle ~= nil and lifecycle.auto_start == true,
        application_checkpoint_invalid = application_problem ~= nil,
        application_problem = application_problem,
        application_unplaced = artifact.application_unplaced(clean),
        security_actor = security ~= nil and security.actor ~= nil,
        security_groups = security ~= nil and security.groups ~= nil,
        grants = grants, modules = modules, config_objects = config_objects, config_lists = config_lists,
        config_empty = config_empty, groups = groups and #groups > 0 and groups or nil,
        binding_default = binding_default or nil, binding_methods = #binding_methods > 0 and binding_methods or nil}, nil
end

return M

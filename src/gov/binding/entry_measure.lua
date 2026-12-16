-- MIT. Preflight measurement of one registry entry for the Hub and private
-- overlay resolvers. A definition's authority lives in its data: modules,
-- security policies, actor, groups, the groups a policy joins, the contracts
-- a binding implements and lifecycle; its meta.type and application role are
-- vocabulary the host admits.
local artifact = require("artifact")
local canonical = require("canonical")
local hash = require("hash")
local bounds = require("bounds")
local lists = require("lists")
local requirement = require("requirement")
local source_check = require("source_check")
local preflight = require("preflight")
local policy_groups = require("policy_groups")
local incoming = require("incoming")
local M = {}
type Entry = {[string]: unknown}

-- claims are the identities Bee looks a driver up by, which an entry takes:
-- the driver a descriptor or binding names, the descriptor a binding
-- names, a codec and a driver's hook declaration.
function M.claims(entry: Entry): {string}
    local meta = bounds.object(entry.meta)
    local data = bounds.object(entry.data)
    local result: {string} = {}
    local function claim(label: string, value: unknown)
        local id = bounds.id(value)
        if id then result[#result + 1] = label .. " " .. id end
    end
    local declared = meta and meta.type
    if declared == "bee.driver.cli_descriptor" then claim("driver", data and data.provider)
    elseif declared == "harness.driver" then claim("driver", meta and meta.driver_id); claim("descriptor", meta and meta.descriptor_ref)
    elseif declared == "bee.driver.codec" then claim("codec", meta and meta.codec)
    elseif declared == "bee.driver_hooks" then claim("hooks", meta and meta.driver_id)
    end
    table.sort(result)
    return result
end

-- A launch policy field that reaches beyond the driver: the host home, host
-- environment values, a hook program, a permission exchange or gateway tools
-- and traits.
M.LAUNCH_AUTHORITY = {"allow_host_home", "executable_env", "environment_refs", "hook_command_ref",
    "permission_exchange", "gateway_surface", "gateway_tools"}

-- held maps each identity the registry's entries take to the package that
-- holds it.
function M.held(entries: {Entry}, packages: {[string]: {package: string}}): {[string]: string}
    local result: {[string]: string} = {}
    for _, entry in ipairs(entries) do
        local state = packages[tostring(entry.id)]
        if state then for _, item in ipairs(M.claims(entry)) do result[item] = state.package end end
    end
    return result
end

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
    local meta = bounds.object(clean.meta)
    local facts = incoming.facts(clean)
    local claims = M.claims(clean)
    local authority: {string} = {}
    -- A launch definition runs under the policy it names, so that policy is
    -- its package's own.
    local policy_ref = meta and meta.type == "bee.launch_definition" and bounds.id(data.policy_ref) or nil
    if meta and meta.type == "bee.launch_policy" then
        for _, field in ipairs(M.LAUNCH_AUTHORITY) do
            if data[field] ~= nil and data[field] ~= false then authority[#authority + 1] = field end
        end
    end
    -- A binding's methods are "<contract> <function>" pairs.
    local binding_methods = {} :: {string}
    if kind == "contract.binding" then
        for _, raw in ipairs(bounds.array(data.contracts, 64) or {}) do
            local bound = bounds.object(raw)
            local contract = bound and bounds.id(bound.contract) or nil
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
        binding_default = facts.binding_default or nil, binding_methods = #binding_methods > 0 and binding_methods or nil,
        meta_type = facts.meta_type, application_role = facts.role or nil, meta_command = facts.command or nil,
        application_ref = facts.application_ref,
        claims = #claims > 0 and claims or nil, launch_authority = #authority > 0 and authority or nil,
        policy_ref = policy_ref}, nil
end

return M

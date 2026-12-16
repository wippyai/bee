-- SPDX-License-Identifier: MIT
local registry = require("registry")
local bounds = require("bounds")
local descriptors = require("descriptors")
local driver_resolver = require("driver_resolver")
local agent_trait = require("agent_trait")
local protocol = require("protocol")
local preferences = require("preferences")
local placement_profiles = require("placement_profiles")
local trait_access = require("trait_access")
local app_traits = require("app_traits")
local gateway_surface = require("gateway_surface")
local M = {}
-- policy returns the launch policy a profile's definition names, with the
-- tools and host surface it offers.
local function policy_of(pinned: registry.Snapshot, profile: protocol.Profile): ({[string]: unknown}?, gateway_surface.Host?, string?)
    local definition = pinned:get(profile.definition_ref)
    local definition_data = definition and bounds.object(definition.data)
    local ref = definition_data and bounds.id(definition_data.policy_ref)
    local entry = ref and pinned:get(ref)
    local declared = entry and bounds.object(entry.data)
    if not declared then return nil, nil, "Driver launch ceiling is unavailable" end
    return gateway_surface.expand(pinned, declared, true)
end
function M.check(pinned: registry.Snapshot, profile: protocol.Profile, decoded: descriptors.Descriptor?): string?
    local requested: {string} = {}
    for _, ref in ipairs(profile.active_traits or {}) do requested[#requested + 1] = ref end
    for _, ref in ipairs(profile.requestable or {}) do requested[#requested + 1] = ref end
    local chosen: {string} = {}
    for _, item in ipairs(profile.bee.mcp or {}) do chosen[#chosen + 1] = item.tool end
    local policy, host = policy_of(pinned, profile)
    local hosts, hosts_error = trait_access.hosts(pinned)
    if not hosts then return hosts_error end
    local surface = policy and host == nil and bounds.object(policy.gateway_surface) or {}
    local access = host and host.access or bounds.object(surface.access) or {}
    local consent: {[string]: string} = {}
    for name, trait in pairs(gateway_surface.gated(hosts, bounds.ids(access.traits, true) or {})) do
        if not trait_access.expands(hosts, trait) then consent[name] = trait end
    end
    local unbacked = gateway_surface.unbacked(consent, requested, chosen)
    if unbacked then return unbacked end
    for _, ref in ipairs(requested) do
        local entry = pinned:get(ref)
        local trait, err = nil, nil
        if entry then trait, err = agent_trait.registry(ref, entry)
        else trait, err = app_traits.load(ref) end
        if not trait then return err end
    end
    local definition = pinned:get(profile.definition_ref)
    local definition_data = definition and bounds.object(definition.data)
    if not definition_data or definition_data.binding_ref ~= profile.driver_binding_ref then return "Definition has no matching admitted driver binding" end
    local binding = driver_resolver.binding(pinned, profile.driver_binding_ref)
    local meta = binding and bounds.object(binding.meta)
    local ref = meta and bounds.id(meta.descriptor_ref)
    if not ref then return "Driver has no CLI descriptor" end
    local descriptor, err = decoded, nil
    if not descriptor then descriptor, err = descriptors.load_from(pinned, ref) end
    if not descriptor then return err or "CLI descriptor is unavailable" end
    local selected, selection_error = protocol.preferences(profile)
    if not selected then return selection_error end
    local values = selected.options
    if selected.instructions ~= "" then values.system_prompt_append = selected.instructions end
    local option_placement, placement_error = placement_profiles.placement(profile.placement and profile.placement.kind == "docker" and profile.placement.profile_ref or nil)
    if not option_placement then return placement_error or "placement profile unavailable" end
    local _, invalid = preferences.compile(descriptor, nil, nil, values, nil, nil, nil, option_placement)
    if invalid then return invalid end
    return nil
end
function M.ceiling(pinned: registry.Snapshot, profile: protocol.Profile, parent: {string}?, person: boolean?): string?
    local policy, host, policy_error = policy_of(pinned, profile)
    if not policy then return policy_error end
    if profile.placement and profile.placement.kind == "docker" and not bounds.member(profile.placement.profile_ref, bounds.ids(policy.placement_profiles, true) or {}) then
        return "Driver launch ceiling does not admit this placement profile"
    end
    local selected, selection_error = protocol.preferences(profile)
    if not selected then return selection_error end
    local binding = driver_resolver.binding(pinned, profile.driver_binding_ref)
    local meta = binding and bounds.object(binding.meta)
    local schema_ref = meta and bounds.id(meta.descriptor_ref)
    local descriptor = schema_ref and descriptors.load_from(pinned, schema_ref)
    if not descriptor then return "Driver option schema is unavailable" end
    local option_placement, placement_error = placement_profiles.placement(profile.placement and profile.placement.kind == "docker" and profile.placement.profile_ref or nil)
    if not option_placement then return placement_error or "placement profile unavailable" end
    local _, err = preferences.apply(policy, selected, descriptor, option_placement)
    if err then return err end
    if person then return nil end
    local surface = host == nil and bounds.object(policy.gateway_surface) or {}
    local access = host and host.access or bounds.object(surface.access) or {}
    local hosts, hosts_error = trait_access.hosts(pinned)
    if not hosts then return hosts_error end
    local allowed: {[string]: boolean} = {}
    local applications = false
    for _, id in ipairs(bounds.ids(access.traits, true) or {}) do
        allowed[id] = true
        if trait_access.expands(hosts, id) then applications = true end
    end
    for _, raw in ipairs(bounds.array(surface.traits, 64) or {}) do
        local trait = bounds.object(raw)
        if trait and type(trait.id) == "string" then allowed[trait.id] = true end
    end
    for _, list in ipairs({profile.active_traits or {}, profile.requestable or {}}) do
        for _, id in ipairs(list) do
            if not allowed[id] and applications and app_traits.load(id) then allowed[id] = true end
            if not allowed[id] then return "trait outside launch ceiling: " .. id end
            if parent and not bounds.member(id, parent) then return "trait outside parent ceiling: " .. id end
        end
    end
    return nil
end
return M

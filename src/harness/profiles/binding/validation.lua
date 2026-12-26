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
local definition = require("definition")
local M = {}
-- Terms are what the registry says about a profile: its agent definition, the
-- launch policy that definition names, its driver's CLI descriptor and the
-- limits of where it runs.
type Terms = {definition: definition.Definition, policy: {[string]: unknown}, descriptor: descriptors.Descriptor, driver_name: string?, placement: {[string]: unknown}}
function M.driver(pinned: registry.Snapshot, binding_ref: string): (descriptors.Descriptor?, string?, string?)
    local binding = driver_resolver.binding(pinned, binding_ref)
    local meta = binding and bounds.object(binding.meta)
    local ref = meta and bounds.id(meta.descriptor_ref)
    if not meta or not ref then return nil, "Driver descriptor is missing", nil end
    local descriptor, err = descriptors.load_from(pinned, ref)
    return descriptor, err or "Driver descriptor is unavailable", bounds.id(meta.driver_id)
end
function M.terms(pinned: registry.Snapshot, definition_ref: string, binding_ref: string?, placement_ref: string?): (Terms?, string?)
    local entry = pinned:get(definition_ref)
    if not entry then return nil, "Agent definition is no longer available" end
    local decoded, decode_error = definition.decode(definition_ref, entry)
    if not decoded then return nil, decode_error end
    if binding_ref and binding_ref ~= decoded.binding_ref then return nil, "Saved driver differs from the current definition" end
    local policy_entry = pinned:get(decoded.policy_ref)
    local policy = policy_entry and bounds.object(policy_entry.data)
    if not policy then return nil, "Agent policy could not be read" end
    local descriptor, descriptor_error, driver_name = M.driver(pinned, decoded.binding_ref)
    if not descriptor then return nil, descriptor_error end
    local placement, placement_error = placement_profiles.placement(placement_ref)
    if not placement then return nil, placement_error or "placement profile unavailable" end
    return {definition = decoded, policy = policy, descriptor = descriptor, driver_name = driver_name, placement = placement}, nil
end
-- Offer is the traits a launch policy lets its agent hold, and the tools it
-- offers only through one of them.
type Offer = {policy: {[string]: unknown}, traits: {[string]: boolean}, applications: boolean, consent: {[string]: string}}
local function offer(pinned: registry.Snapshot, declared: {[string]: unknown}): (Offer?, string?)
    local policy, host, policy_error = gateway_surface.expand(pinned, declared, true)
    if not policy then return nil, policy_error end
    local hosts, hosts_error = trait_access.hosts(pinned)
    if not hosts then return nil, hosts_error end
    local surface = host == nil and bounds.object(policy.gateway_surface) or {}
    local access = host and host.access or bounds.object(surface.access) or {}
    local requestable = bounds.ids(access.traits, true) or {}
    local result: Offer = {policy = policy, traits = {}, applications = false, consent = {}}
    for _, id in ipairs(requestable) do
        result.traits[id] = true
        if trait_access.expands(hosts, id) then result.applications = true end
    end
    for _, raw in ipairs(bounds.array(surface.traits, 64) or {}) do
        local trait = bounds.object(raw)
        if trait and type(trait.id) == "string" then result.traits[trait.id] = true end
    end
    for name, trait in pairs(gateway_surface.gated(hosts, requestable)) do
        if not trait_access.expands(hosts, trait) then result.consent[name] = trait end
    end
    return result, nil
end
local function held(profile: protocol.Profile): {string}
    local traits: {string} = {}
    for _, list in ipairs({profile.active_traits or {}, profile.requestable or {}}) do for _, id in ipairs(list) do traits[#traits + 1] = id end end
    return traits
end
local function placement_ref(profile: protocol.Profile): string?
    return profile.placement and profile.placement.kind == "docker" and profile.placement.profile_ref or nil
end
-- check reports why a profile is not whole: its definition and driver, the
-- traits it holds and the options its driver declares.
function M.check(pinned: registry.Snapshot, profile: protocol.Profile): string?
    local terms, terms_error = M.terms(pinned, profile.definition_ref, profile.driver_binding_ref, placement_ref(profile))
    if not terms then return terms_error end
    local offered, offer_error = offer(pinned, terms.policy)
    if not offered then return offer_error end
    local selected, selection_error = protocol.preferences(profile)
    if not selected then return selection_error end
    local unbacked = gateway_surface.unbacked(offered.consent, held(profile), selected.mcp_tools)
    if unbacked then return unbacked end
    for _, ref in ipairs(held(profile)) do
        local entry = pinned:get(ref)
        local trait, err = nil, nil
        if entry then trait, err = agent_trait.registry(ref, entry) else trait, err = app_traits.load(ref) end
        if not trait then return err end
    end
    if selected.instructions ~= "" then selected.options.system_prompt_append = selected.instructions end
    local _, invalid = preferences.compile(terms.descriptor, nil, nil, selected.options, nil, nil, nil, terms.placement)
    return invalid
end
-- ceiling reports what a profile asks beyond its launch policy; an agent also
-- stays inside the traits the policy offers and its own parent holds.
function M.ceiling(pinned: registry.Snapshot, profile: protocol.Profile, parent: {string}?, person: boolean?): string?
    local terms, terms_error = M.terms(pinned, profile.definition_ref, nil, placement_ref(profile))
    if not terms then return terms_error end
    local offered, offer_error = offer(pinned, terms.policy)
    if not offered then return offer_error end
    local docker = placement_ref(profile)
    if docker and not bounds.member(docker, bounds.ids(offered.policy.placement_profiles, true) or {}) then
        return "Driver launch ceiling does not admit this placement profile"
    end
    local selected, selection_error = protocol.preferences(profile)
    if not selected then return selection_error end
    local _, err = preferences.apply(offered.policy, selected, terms.descriptor, terms.placement)
    if err or person then return err end
    for _, id in ipairs(held(profile)) do
        if not offered.traits[id] and not (offered.applications and app_traits.load(id)) then return "trait outside launch ceiling: " .. id end
        if parent and not bounds.member(id, parent) then return "trait outside parent ceiling: " .. id end
    end
    return nil
end
return M

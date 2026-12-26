-- MIT. What one start may do, as a set of plain statements a person can read.
-- A later start of the same session that may do more than the last approved
-- one needs the person again; doing less, or the same under changed
-- measurements, does not. Pure.
local bounds = require("bounds")
local canonical = require("canonical")
local profiles = require("profiles")
local harness_types = require("harness_types")
local M = {}
type Authority = {[string]: string}
local function text(value: unknown): string
    if type(value) == "string" then return value end
    return tostring(canonical.encode(value))
end
-- of names every power of a start and its value; a power without one is held
-- or not.
function M.of(binding_ref: string, choice: harness_types.Choice, profile: profiles.Profile, credentials: {string}): Authority
    local policy = choice.policy
    local held: Authority = {["use the driver"] = binding_ref, ["answer permission questions by"] = policy.permission_answers}
    for name, path in pairs(policy.executables) do held["run " .. name] = path end
    for name, value in pairs(policy.environment) do held["set the variable " .. name] = value end
    for _, name in ipairs(policy.gateway_tools) do held["use the Bee tool " .. name] = "" end
    for _, id in ipairs(profile.active_traits or {}) do held["use the trait " .. id] = "" end
    for _, id in ipairs(profile.requestable or {}) do held["ask for the trait " .. id] = "" end
    for _, name in ipairs(credentials) do held["sign in with " .. name] = "" end
    for _, file in ipairs(profile.bee.files or {}) do held["read the folder " .. text({file.workspace_id, file.resource, file.subpath})] = "" end
    for _, file in ipairs(profile.bee.files or {}) do
        if file.access == "write" then held["write the folder " .. text({file.workspace_id, file.resource, file.subpath})] = "" end
    end
    for _, place in ipairs(profile.bee.workspaces or {}) do
        for _, operation in ipairs(place.operations) do held["use " .. operation .. " in workspace " .. place.workspace_id] = "" end
    end
    if policy.provider_ref then held["use the provider"] = policy.provider_ref end
    if profile.provider.permission_mode then held["run in the permission mode"] = profile.provider.permission_mode end
    for name, value in pairs(profile.provider.options or {}) do held["run with the option " .. name] = text(value) end
    local place = profile.placement
    if place and place.kind == "native" and place.home == "machine" then held["use your own home folder"] = "" end
    local placed = choice.placement_profile
    if choice.placement_binding.placement_kind == "docker" and placed then
        held["run in a container on the network"] = placed.profile.network or "none"
        for _, mount in ipairs(placed.profile.mounts) do held["mount " .. mount.resource .. " for " .. mount.access] = mount.target end
    else held["run directly on this machine"] = "" end
    return held
end
-- wider lists what the wanted start may do beyond the approved one.
function M.wider(approved: unknown, wanted: Authority): {string}
    local held = bounds.object(approved) or {}
    local more: {string} = {}
    for power, value in pairs(wanted) do
        if held[power] ~= value then more[#more + 1] = value == "" and power or power .. " " .. value end
    end
    table.sort(more)
    return more
end
return M

-- MIT. The folder consent step of a person's window start, run as the Agents
-- app for a saved profile of one driver.
local bounds = require("bounds")
local descriptors = require("descriptors")
local folder_consent = require("folder_consent")
local resolution = require("resolution")

local function probe(request: unknown): {[string]: unknown}
    local input = assert(bounds.object(request))
    local driver, workspace = assert(bounds.id(input.driver)), assert(bounds.id(input.workspace_id))
    local root_ref, folder = assert(bounds.id(input.root_ref)), assert(bounds.subpath(input.folder))
    local plan: unknown = {mode = "window", saved_profile_id = "unsaved-profile",
        effective_profile = {placement = {kind = "native", home = "private"}, provider = {options = {folder_trust = "approved-workdir"}}},
        choice = {descriptor = assert(descriptors.load("bee.drivers." .. driver .. ".descriptor:cli")),
            binding = {binding_id = "bee.drivers." .. driver .. ".binding:binding", driver_id = driver}}}
    return {refused = folder_consent.run(plan :: resolution.Plan, workspace, root_ref, folder, true)}
end

return {probe = probe}

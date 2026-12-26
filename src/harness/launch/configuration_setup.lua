local configuration_types = require("configuration_types")
local harness_types = require("harness_types")
local resolution = require("resolution")
local funcs = require("funcs")
local env = require("env")
local bounds = require("bounds")
local canonical = require("canonical")
local seam = require("seam")
local configuration = require("configuration")
local profiles = require("profiles")
local configuration_check = require("configuration_check")
local M = {}
type Plan = {choice: harness_types.Choice, mode: string, placement_kind: string, catalog_generation: integer, effective_profile: profiles.Profile?}
type Memo = {[string]: configuration_types.Delivery}
type Requirement = {provider: string, base_path: string, launch: configuration_check.Context}
-- new_memo: the deliveries one listing reuses. A delivery depends only on the
-- driver call's inputs and the registry version that holds the driver.
function M.new_memo(): Memo
    return {}
end
local function deliver(memo: Memo?, generation: integer, binding_ref: string, target: string, request: configuration_types.Request): (configuration_types.Delivery?, string?)
    local key = memo and canonical.digest({binding_ref = binding_ref, target = target, request = request, generation = generation}) or nil
    local known = memo and key and memo[key]
    if known then return known, nil end
    seam.call("bee.harness.launch.configuration.delivered", {binding_ref = binding_ref})
    local delivery, delivery_error = configuration.call(binding_ref, target, request)
    if not delivery then return nil, tostring(delivery_error) end
    if memo and key then memo[key] = delivery end
    return delivery, nil
end
function M.requirements(plan: Plan, memo: Memo?): ({Requirement}?, string?)
    local choice = plan.choice
    local placement = plan.effective_profile and plan.effective_profile.placement
    local request, request_error = nil, nil
    if plan.placement_kind == "docker" then request = resolution.configuration(choice, "configuration-setup", "docker") end
    if not request then request, request_error = resolution.configuration(choice, "configuration-setup", nil) end
    if not request then return nil, request_error end
    local home, home_error = env.get("bee.env:machine_home")
    if type(home) ~= "string" or home_error then return nil, "The agent's home folder is unavailable." end
    request.attempt_id = "configuration-setup"
    request.context = plan.mode == "window" and "window" or "first_turn"
    request.private_home = not placement or placement.kind ~= "native" or placement.home == "private"
    request.home_directory = home
    local delivery, delivery_error = deliver(memo, plan.catalog_generation, choice.binding.binding_id, assert(choice.binding.methods.configure), request)
    if not delivery then return nil, delivery_error end
    local provider = choice.descriptor and choice.descriptor.provider or choice.binding.driver_id
    local launch: configuration_check.Context = {binding_ref = choice.binding.binding_id, policy_ref = choice.policy.ref, placement_profile_ref = choice.selection.placement_profile_ref,
        options = choice.policy.prepare_options}
    local result: {Requirement} = {}
    local seen: {[string]: boolean} = {}
    for _, file in ipairs(delivery.files) do
        if file.composition and not seen[file.composition.base_path] then
            local path = file.composition.base_path
            seen[path] = true
            result[#result + 1] = {provider = provider, base_path = path, launch = launch}
        end
    end
    return result, nil
end
function M.run(plan: Plan, workspace: string, operation: string, memo: Memo?): ({needs_setup: boolean, paths: {string}}?, string?)
    local requirements, err = M.requirements(plan, memo)
    if not requirements then return nil, err end
    local result: {needs_setup: boolean, paths: {string}} = {needs_setup = false, paths = {}}
    for _, requirement in ipairs(requirements) do
        local raw, call_error = funcs.call("bee.credentials.binding:configuration_setup", {workspace_id = workspace,
            provider = requirement.provider, base_path = requirement.base_path, operation = operation, launch = requirement.launch})
        local reply = bounds.object(raw)
        local value = reply and bounds.object(reply.value)
        if call_error or not reply or reply.ok ~= true or not value then
            local fault = reply and bounds.object(reply.error)
            return nil, tostring(call_error or (fault and fault.message) or "Choose Setup in Agents to allow its configuration file.")
        end
        if value.needs_setup == true then result.needs_setup = true end
        if type(value.path) == "string" then result.paths[#result.paths + 1] = value.path end
    end
    return result, nil
end
return M

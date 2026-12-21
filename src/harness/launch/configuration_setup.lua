local configuration_types = require("configuration_types")
local registry = require("registry")
local funcs = require("funcs")
local env = require("env")
local bounds = require("bounds")
local canonical = require("canonical")
local seam = require("seam")
local configuration = require("configuration")
local resolver = require("resolver")
local gateway_configuration = require("gateway_configuration")
local descriptors = require("descriptors")
local profiles = require("profiles")
local preferences = require("preferences")
local placement_profiles = require("placement_profiles")
local configuration_check = require("configuration_check")
local gateway_surface = require("gateway_surface")
local M = {}
type Plan = {placement_profile_ref: string?, binding_ref: string, policy_ref: string, profile_id: string, mode: string, effective_profile: unknown}
type Memo = {[string]: unknown}
type Requirement = {provider: string, base_path: string, launch: configuration_check.Context}
-- new_memo: the deliveries one listing reuses. A delivery depends only on the
-- driver call's inputs and the registry version that holds the driver.
function M.new_memo(): Memo
    return {}
end
local function deliver(memo: Memo?, pinned: registry.Snapshot, binding_ref: string, target: unknown, request: configuration_types.Request): (unknown, string?)
    local key: string? = nil
    local version = pinned:version()
    if memo and version then
        key = canonical.digest({binding_ref = binding_ref, target = target, request = request, version = tostring(version:id())})
        if key and memo[key] then return memo[key], nil end
    end
    seam.call("bee.harness.launch.configuration.delivered", {binding_ref = binding_ref})
    local delivery, delivery_error = configuration.call(binding_ref, target, request)
    if not delivery then return nil, tostring(delivery_error) end
    if memo and key then memo[key] = delivery end
    return delivery, nil
end
function M.requirements(plan: Plan, memo: Memo?): ({Requirement}?, string?)
    local pinned, pin_error = registry.snapshot()
    if not pinned then return nil, tostring(pin_error) end
    local target, target_error = resolver.configure(pinned, plan.binding_ref)
    if not target then return nil, target_error end
    local entry, entry_error = resolver.entry(pinned, plan.policy_ref)
    if entry_error then return nil, entry_error end
    local declared = entry and bounds.object(entry.data)
    if not declared then return nil, "Agent configuration policy is unavailable." end
    local effective = bounds.object(plan.effective_profile)
    local data, _, surface_error = gateway_surface.expand(pinned, declared, effective ~= nil)
    if not data then return nil, surface_error end
    local private = true
    local placement = effective and bounds.object(effective.placement)
    if placement and placement.kind == "native" then private = placement.home == "private" end
    local binding, binding_error = resolver.binding(pinned, plan.binding_ref)
    if binding_error then return nil, binding_error end
    local meta = binding and bounds.object(binding.meta)
    local descriptor_ref = meta and bounds.id(meta.descriptor_ref)
    local descriptor = descriptor_ref and descriptors.load_from(pinned, descriptor_ref)
    local provider = descriptor and descriptor.provider or (meta and bounds.id(meta.driver_id))
    if not provider then return nil, "Agent configuration does not name its provider." end
    local saved = effective and profiles.profile(effective)
    if saved then
        local selected, selection_error = profiles.preferences(saved)
        if not selected then return nil, selection_error end
        local resolved: {[string]: unknown} = {}
        for key, value in pairs(data) do resolved[key] = value end
        resolved.prepare_options = selected.options
        resolved.gateway_tools = selected.mcp_tools
        resolved.instructions = selected.instructions ~= "" and selected.instructions or nil
        data = resolved
    end
    local options, option_error = preferences.decode_prepare_options(data.prepare_options)
    if not options then return nil, option_error end
    local option_placement, placement_error = placement_profiles.placement(plan.placement_profile_ref)
    if not option_placement then return nil, placement_error end
    local request: configuration_types.Request = {attempt_id = "configuration-setup", placement = option_placement, fixture = data.fixture == true, context = plan.mode == "window" and "window" or "first_turn",
        option_values = options, private_home = private,
        instructions = type(data.instructions) == "string" and data.instructions or nil}
    local home, home_error = env.get("bee.env:machine_home")
    if type(home) ~= "string" or home_error then return nil, "The agent's home folder is unavailable." end
    request.home_directory = home
    local provider_ref = bounds.id(data.provider_ref)
    if provider_ref then
        local provider, provider_error = resolver.entry(pinned, provider_ref)
        if provider_error then return nil, provider_error end
        request.provider_ref = provider_ref
        request.provider = provider
    end
    local tools = bounds.ids(data.gateway_tools or {}, true) or {}
    local hooks = bounds.ids(data.gateway_hooks or {}, true) or {}
    local profile = resolver.profile(pinned, plan.binding_ref, plan.profile_id)
    hooks = resolver.select_hooks(profile, hooks)
    if #tools > 0 or #hooks > 0 then
        local endpoint, endpoint_error = nil, nil
        if plan.placement_kind == "docker" then
            endpoint = gateway_configuration.endpoint("docker")
        end
        if not endpoint then
            endpoint, endpoint_error = gateway_configuration.endpoint()
        end
        if not endpoint then return nil, endpoint_error end
        local command, command_error = gateway_configuration.hook_command(bounds.id(data.hook_command_ref))
        if command_error then return nil, command_error end
        request.gateway = {endpoint = endpoint, action_id = "configuration-setup", tools = tools, hooks = hooks,
            hook_command = command, token_environment = gateway_configuration.DESTINATION,
            hook_token_environment = #hooks > 0 and gateway_configuration.HOOK_DESTINATION or nil}
    end
    local delivery, delivery_error = deliver(memo, pinned, plan.binding_ref, target, request)
    if not delivery then return nil, delivery_error end
    local launch: configuration_check.Context = {binding_ref = plan.binding_ref, policy_ref = plan.policy_ref, placement_profile_ref = plan.placement_profile_ref, options = options}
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

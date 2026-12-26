-- MIT. Launch resolution. One pinned registry snapshot answers everything a
-- start needs from the host: resolve previews a definition or saved profile
-- with no effects and returns the plan every later step takes as it is;
-- choose reads the host's choices for one driver, profile and policy;
-- standing says whether a running session's choices still hold.
local ctx = require("ctx")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local titles = require("titles")
local canonical = require("canonical")
local catalog = require("catalog")
local classify = require("classify")
local definition = require("definition")
local agent_resolver = require("agent_resolver")
local acceptance = require("acceptance")
local permission = require("permission")
local driver_resolver = require("driver_resolver")
local configuration_types = require("configuration_types")
local gateway_configuration = require("gateway_configuration")
local placement_types = require("placement_types")
local placement_resolver = require("placement_resolver")
local placement_profiles = require("placement_profiles")
local profiles = require("profiles")
local profile_validation = require("profile_validation")
local effective_schema = require("effective_schema")
local descriptors = require("descriptors")
local policy_types = require("policy_types")
local policy = require("policy")
local harness_types = require("harness_types")
local authority = require("authority")
local M = {}
local MAX_AGENT_INSTRUCTIONS_BYTES = 4096
type Object = {[string]: unknown}
type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown}
type Selection = harness_types.Selection
type Choice = harness_types.Choice
type Exchange = harness_types.Exchange
type Plan = {trait_ceiling: {string}?, spawn_overrides: profiles.Overrides?,
    effective_profile: profiles.Profile,
    effective_profile_digest: string?,
    saved_profile_id: string?,
    saved_profile_revision: integer?,
    title: string,
    definition_ref: string,
    definition: definition.Definition,
    binding_ref: string,
    binding_digest: string,
    driver_id: string,
    profile_id: string,
    profile_digest: string,
    policy_ref: string,
    policy_digest: string,
    placement_profile_ref: string?,
    permission_answers: string,
    placement_binding_ref: string,
    placement_methods: {[string]: string},
    placement_kind: string,
    -- The overrides a request may make: the definition's own, with workdir,
    -- thread and placement kept only where the launch policy admits them too.
    overrides: {string},
    catalog_generation: integer,
    mode: string,
    plan_digest: string,
    -- The admitted framework agent closure, pinned by digest, when the
    -- launch names an agent.
    agent_ref: string?,
    spec_digest: string?,
    agent_tools: {string}?,
    agent_model: string?,
    declined_tuning: {string}?,
    choice: Choice,
}
function M.fail(code: string, message: string): Reply
    return {ok = false, error = {code = code, message = message}, value = nil}
end
local function read_definition(pinned: catalog.Pinned, definition_ref: string): (definition.Definition?, string?)
    local entry = catalog.entry(pinned, definition_ref)
    if not entry then return nil, "launch definition " .. definition_ref .. " is not in the registry" end
    return definition.decode(definition_ref, entry)
end
-- The bindings this host can use, as one catalog generation reads them.
local function usable_binding(pinned: catalog.Pinned, binding_ref: string): (classify.Binding?, Fault?, integer)
    local snapshot, snapshot_error = catalog.read(pinned, nil, binding_ref)
    if not snapshot then return nil, {code = "UNAVAILABLE", message = snapshot_error or "catalog"}, 0 end
    for _, candidate in ipairs(snapshot.bindings) do
        if candidate.binding_id == binding_ref and not candidate.activated then
            return nil, {code = "FORBIDDEN", message = "binding " .. binding_ref .. " is not activated"}, snapshot.generation
        end
    end
    local usable, usable_error = catalog.usable(snapshot)
    if not usable then return nil, {code = "UNAVAILABLE", message = usable_error or "catalog"}, snapshot.generation end
    for _, candidate in ipairs(usable) do
        if candidate.binding_id == binding_ref then return candidate, nil, snapshot.generation end
    end
    return nil, {code = "UNAVAILABLE", message = "binding " .. binding_ref .. " is not usable on this host"}, snapshot.generation
end
-- The typed data of a registry entry of one type.
local function typed_entry(pinned: catalog.Pinned, label: string, ref: string, entry_type: string): (Object?, string?)
    local entry = catalog.entry(pinned, ref)
    if not entry then return nil, label .. " " .. ref .. " is not in the registry" end
    local meta, data = bounds.object(entry.meta), bounds.object(entry.data)
    if not meta or meta.type ~= entry_type then return nil, ref .. " is not a " .. entry_type end
    if not data then return nil, label .. " " .. ref .. " has invalid data" end
    return data, nil
end
-- The permission exchange a policy enables: the profile's own adapter and
-- answer transport, and the acceptance record that matches this snapshot's
-- binding, profile, adapter and proof fixture.
local function permission_exchange(pinned: catalog.Pinned, launch_policy: policy_types.Policy, binding: classify.Binding,
    profile: classify.Profile, descriptor: descriptors.Descriptor?): (Exchange?, string?)
    local declared = launch_policy.permission_exchange
    if not declared then return nil, nil end
    if not launch_policy.fixture and (not profile.permission.eligible or profile.permission.adapter_ref ~= declared.adapter_ref) then
        return nil, "profile " .. profile.id .. " does not pin permission adapter " .. declared.adapter_ref
    end
    local adapter_data, adapter_entry_error = typed_entry(pinned, "permission adapter", declared.adapter_ref, "harness.permission_adapter")
    if not adapter_data then return nil, adapter_entry_error end
    local adapter, adapter_error = permission.decode(declared.adapter_ref, adapter_data.adapter)
    if not adapter then return nil, "permission adapter " .. declared.adapter_ref .. ": " .. tostring(adapter_error) end
    local record_data, record_entry_error = typed_entry(pinned, "acceptance record", declared.acceptance_ref, acceptance.ENTRY_TYPE)
    if not record_data then return nil, record_entry_error end
    local record, record_error = acceptance.decode(declared.acceptance_ref, record_data.acceptance)
    if not record then return nil, "acceptance record " .. declared.acceptance_ref .. ": " .. tostring(record_error) end
    local mismatch = acceptance.matches(record, {binding_id = binding.binding_id, profile_id = profile.id, binding_digest = binding.binding_digest.entry, profile_digest = binding.profile_digest.entry,
        adapter_ref = declared.adapter_ref, adapter_digest = adapter.digest, fixture_digest = declared.fixture_digest})
    if mismatch then return nil, "permission exchange acceptance: " .. mismatch end
    local transport = "stdio"
    if not launch_policy.fixture then
        local capability, capability_error = descriptor, nil
        if not capability then capability, capability_error = descriptors.find_provider(pinned, binding.driver_id) end
        if not capability then return nil, capability_error end
        local answer = descriptors.permission_answer(capability, profile.mode == "window" and "window" or "first_turn")
        if answer.transport == "provider" then return nil, answer.reason end
        if answer.adapter_ref ~= declared.adapter_ref then return nil, "host permission adapter differs from the driver's declared transport" end
        transport = answer.transport
    end
    return {transport = transport, answer_mode = launch_policy.permission_answers, adapter = adapter, acceptance_ref = declared.acceptance_ref, acceptance_digest = record.digest,
        executable_revision = record.executable_revision, executable_kind = record.executable_kind, executable_digest = record.executable_digest,
        approver_policy = declared.approver_policy, ttl_ms = declared.ttl_ms}, nil
end
local function refused(code: string, message: string?): (Choice?, Fault?)
    return nil, {code = code, message = message or "launch choice is unavailable"}
end
-- choose: everything the host declares for one driver, profile and policy
-- under the selected preferences, from one snapshot. The policy decode of a
-- selection that is not admitted reports POLICY, whose meaning is the
-- caller's.
function M.choose(pinned: catalog.Pinned, selection: Selection, known: classify.Binding?): (Choice?, Fault?)
    local binding, binding_fault = known, nil
    if not binding then binding, binding_fault = usable_binding(pinned, selection.binding_ref) end
    if not binding then return nil, binding_fault end
    local profile: classify.Profile? = nil
    for _, candidate in ipairs(binding.profiles) do if candidate.id == selection.profile_id then profile = candidate end end
    if not profile or not profile.supported then return refused("UNSUPPORTED_CAPABILITY", "profile " .. selection.profile_id .. " is not supported by " .. selection.binding_ref) end
    local policy_entry = catalog.entry(pinned, selection.policy_ref)
    if not policy_entry then return refused("NOT_FOUND", "launch policy " .. selection.policy_ref .. " is not in the registry") end
    local placement_profile, profile_error = placement_profiles.resolve(pinned, selection.placement_profile_ref)
    if not placement_profile then return refused("UNAVAILABLE", profile_error) end
    local preferences = selection.preferences
    if selection.placement_profile_ref then
        placement_profile, profile_error = placement_profiles.tune(placement_profile, preferences and preferences.docker_overrides)
        if not placement_profile then return refused("FORBIDDEN", profile_error) end
    end
    local placement, placement_error = placement_profiles.driver_placement(placement_profile.isolation, selection.placement_profile_ref)
    if not placement then return refused("UNAVAILABLE", placement_error) end
    local descriptor: descriptors.Descriptor? = nil
    local descriptor_error: string? = "Driver has no option schema"
    if binding.descriptor_ref then descriptor, descriptor_error = descriptors.load_from(pinned, binding.descriptor_ref) end
    local launch_policy, policy_error = policy.decode(selection.policy_ref, policy_entry, nil, preferences, descriptor, placement)
    if not launch_policy then return refused("POLICY", policy_error) end
    if preferences and not descriptor and not launch_policy.fixture then return refused("POLICY", descriptor_error) end
    local binding_target = launch_policy.placement_binding
    if selection.placement_profile_ref then
        if not bounds.member(selection.placement_profile_ref, launch_policy.placement_profiles) then return refused("FORBIDDEN", "launch policy does not admit this placement profile") end
        binding_target = placement_profile.profile.placement_binding
    end
    local placement_binding, target_error = placement_resolver.resolve(pinned, binding_target)
    if not placement_binding then return refused("UNAVAILABLE", target_error) end
    local exchange, exchange_error = permission_exchange(pinned, launch_policy, binding, profile, descriptor)
    if exchange_error then return refused("UNAVAILABLE", exchange_error) end
    local provider: Object? = nil
    if launch_policy.provider_ref then
        provider = catalog.entry(pinned, launch_policy.provider_ref)
        if not provider then return refused("NOT_FOUND", "provider " .. launch_policy.provider_ref .. " is not in the registry") end
    end
    local declared, declared_error = driver_resolver.profile(pinned, selection.binding_ref, selection.profile_id)
    if declared_error then return refused("UNAVAILABLE", declared_error) end
    local roots, roots_error = driver_resolver.writable_roots(pinned, selection.binding_ref, declared)
    if roots_error then return refused("UNAVAILABLE", roots_error) end
    if not binding.methods.configure then return refused("UNAVAILABLE", "binding " .. selection.binding_ref .. " binds no configure") end
    return {selection = selection, binding = binding, profile = profile, policy = launch_policy, policy_data = bounds.object(policy_entry.data) or {},
        descriptor = descriptor, placement = placement, placement_profile = selection.placement_profile_ref and placement_profile or nil,
        placement_binding = placement_binding, exchange = exchange, provider = provider,
        hooks = driver_resolver.select_hooks(declared, launch_policy.gateway_hooks), writable_roots = roots}, nil
end
type Selected = {grant_id: string, profile_id: string, revision: integer, profile: profiles.Profile}
-- The reasons a person reads when a session's saved profile stops admitting
-- it, the same for its hooks, its restore and its session view.
local PROFILE_DELETED = "The saved profile this session uses was deleted; start a new session."
local function profile_authority(state: unknown): string
    return "The saved profile's authority is " .. tostring(state) .. "; approve it again, then restart this session."
end
local function saved_record(workspace: string, id: string): ({[string]: unknown}?, Reply?)
    local raw, err = funcs.call("bee.harness.binding:call", {operation = "get", workspace_id = workspace, profile_id = id})
    if err then return nil, M.fail("UNAVAILABLE", "saved profile did not answer") end
    local reply = bounds.object(raw)
    if not reply then return nil, M.fail("UNAVAILABLE", "invalid saved profile reply") end
    if reply.ok ~= true then
        local code = bounds.id(reply.code) or "DENIED"
        return nil, M.fail(code, code == "NOT_FOUND" and PROFILE_DELETED or "saved profile is unavailable")
    end
    local value = bounds.object(reply.value)
    if not value or value.workspace_id ~= workspace or value.profile_id ~= id then return nil, M.fail("UNAVAILABLE", "saved profile identity differs") end
    return value, nil
end
-- The saved profile a start names; no revision selects its current one, as a
-- resumed session does.
local function selected_profile(workspace: string, id: string, revision: integer?, definition_ref: string): (Selected?, Reply?)
    local value, refused = saved_record(workspace, id)
    if not value then return nil, refused end
    if value.tombstone ~= false then return nil, M.fail("NOT_FOUND", PROFILE_DELETED) end
    local current = bounds.count(value.revision)
    if not current or (revision and current ~= revision) then return nil, M.fail("CONFLICT", "saved profile changed; select it again") end
    local profile, profile_error = profiles.profile(value.profile)
    if not profile then return nil, M.fail("UNAVAILABLE", profile_error or "invalid saved profile") end
    if profile.definition_ref ~= definition_ref then return nil, M.fail("CONFLICT", "saved profile selects a different launch definition") end
    local grant_id = bounds.id(value.grant_id)
    if not grant_id or value.grant_state ~= "active" then return nil, M.fail("DENIED", profile_authority(value.grant_state)) end
    return {grant_id = grant_id, profile_id = id, revision = current, profile = profile}, nil
end
local function with_authority(value: profiles.LaunchPreferences, grant_id: string): placement_types.Preferences
    return {context = value.context, requestable = value.requestable or {}, active_traits = value.active_traits or {}, authority_grant_id = grant_id, docker_overrides = value.docker_overrides, home = value.home, bee = value.bee, options = value.options, mcp_tools = value.mcp_tools, instructions = value.instructions}
end
-- agent_preferences: the carrier preferences for one admitted agent closure.
-- The run offers exactly the closure's tool aliases through the gateway and
-- carries its composed prompt and context as instructions; a saved profile
-- may narrow neither outward. The host-approved model mapping owns the
-- model option.
local function agent_preferences(selected: Selected?, closure: agent_resolver.Closure, checked: agent_resolver.Checked,
    launch_policy: policy_types.Policy, profile_instructions: boolean): (placement_types.Preferences?, Reply?)
    local options: {[string]: string | number | boolean} = {}
    local saved_instructions = ""
    if selected then
        local narrowed, narrow_error = profiles.agent_preferences(selected.profile, closure.tool_names)
        if not narrowed then return nil, M.fail("FORBIDDEN", narrow_error or "saved profile is outside the admitted agent") end
        for name, item in pairs(narrowed.options) do options[name] = item end
        saved_instructions = narrowed.instructions
    end
    if checked.model then options.model = checked.model end
    local host_tools: {[string]: boolean} = {}
    for _, name in ipairs(launch_policy.gateway_tools) do host_tools[name] = true end
    for _, name in ipairs(closure.tool_names) do
        if not host_tools[name] then
            return nil, M.fail("FORBIDDEN", "host policy admits no gateway tool " .. name .. " for agent definition " .. closure.ref)
        end
    end
    local instructions = closure.instructions
    if saved_instructions ~= "" then
        if not profile_instructions then
            return nil, M.fail("FORBIDDEN", "profile instructions are disabled by the host policy")
        end
        instructions = instructions .. "\n\n" .. saved_instructions
    end
    if #instructions > MAX_AGENT_INSTRUCTIONS_BYTES then
        return nil, M.fail("INVALID", "agent instructions exceed " .. tostring(MAX_AGENT_INSTRUCTIONS_BYTES) .. " bytes for this route")
    end
    return {context = selected and selected.profile.context or nil, requestable = selected and selected.profile.requestable or nil, active_traits = selected and selected.profile.active_traits or nil,authority_grant_id = selected and selected.grant_id or nil,bee = selected and selected.profile.bee or nil, options = options, mcp_tools = closure.tool_names, instructions = instructions}, nil
end
-- configuration: the inputs the host fixes for the driver's configuration of
-- one choice, with the listener the launch reaches in its placement's scope.
function M.configuration(choice: Choice, action_id: string, scope: string?): (configuration_types.Request?, string?)
    local launch_policy = choice.policy
    local tools, hooks = launch_policy.gateway_tools, choice.hooks
    local gateway: configuration_types.GatewayInput? = nil
    if #tools > 0 or #hooks > 0 then
        local address, endpoint_error = gateway_configuration.endpoint(scope)
        if not address then return nil, "gateway: " .. tostring(endpoint_error) end
        local hook_command: string? = nil
        local hook_destination: string? = nil
        if #hooks > 0 then
            local command_error: string? = nil
            hook_destination = gateway_configuration.HOOK_DESTINATION
            hook_command, command_error = gateway_configuration.hook_command(launch_policy.hook_command_ref)
            if command_error then return nil, command_error end
        end
        gateway = {hook_command = hook_command, endpoint = address, action_id = action_id, tools = tools, hooks = hooks,
            token_environment = gateway_configuration.DESTINATION, hook_token_environment = hook_destination}
    end
    return {provider_ref = launch_policy.provider_ref, provider = choice.provider, placement = choice.placement, option_provenance = launch_policy.option_provenance,
        option_values = launch_policy.prepare_options, instructions = launch_policy.instructions, instruction_builder = launch_policy.instruction_builder,
        gateway = gateway, fixture = launch_policy.fixture}, nil
end
-- narrowed applies a start's overrides to its saved profile, inside the
-- profile's own traits and the traits its parent holds.
local function narrowed(selected: Selected, requested: profiles.Overrides, parent: {string}?): (Selected?, Reply?)
    local profile = assert(profiles.profile(selected.profile))
    local allowed: {[string]: boolean} = {}
    for _, id in ipairs(profile.active_traits or {}) do allowed[id] = true end
    for _, id in ipairs(profile.requestable or {}) do allowed[id] = true end
    for _, id in ipairs(requested.traits or profile.active_traits or {}) do
        if not allowed[id] then return nil, M.fail("DENIED", "trait outside profile ceiling: " .. id) end
        if parent and not bounds.member(id, parent) then return nil, M.fail("DENIED", "trait outside parent ceiling: " .. id) end
    end
    if parent then
        local requestable: {string} = {}
        for _, id in ipairs(profile.requestable or {}) do if bounds.member(id, parent) then requestable[#requestable + 1] = id end end
        profile.requestable = requestable
    end
    profile.name = requested.name or profile.name
    profile.role = requested.role or profile.role
    if requested.traits then profile.active_traits = requested.traits end
    if profile.context or requested.context then
        local context: profiles.Context = {}
        for key, item in pairs(profile.context or {}) do context[key] = item end
        for key, item in pairs(requested.context or {}) do context[key] = item end
        local merged, err = profiles.context(context)
        if not merged then return nil, M.fail("INVALID", err or "combined context exceeds its bound") end
        profile.context = merged
    end
    return {grant_id = selected.grant_id, profile_id = selected.profile_id, revision = selected.revision, profile = profile}, nil
end
-- unsaved_preferences: a start without a saved profile that names traits or
-- context, or runs under a parent, stays inside the policy's own surface.
local function unsaved_preferences(host: policy_types.Policy, requested: profiles.Overrides, parent: {string}?, base: placement_types.Preferences?): (placement_types.Preferences?, Reply?)
    local surface = host.gateway_surface or {}
    local ceiling: {string} = {}
    for _, raw in ipairs(bounds.array(surface.traits, 64) or {}) do
        local trait = bounds.object(raw)
        local id = trait and bounds.id(trait.id)
        if id then ceiling[#ceiling + 1] = id end
    end
    local access = bounds.object(surface.access)
    for _, id in ipairs(access and bounds.ids(access.traits, true) or {}) do if not bounds.member(id, ceiling) then ceiling[#ceiling + 1] = id end end
    local active = requested.traits or bounds.ids(surface.active_traits, true) or {}
    for _, id in ipairs(active) do
        if not bounds.member(id, ceiling) then return nil, M.fail("DENIED", "trait outside launch ceiling: " .. id) end
        if parent and not bounds.member(id, parent) then return nil, M.fail("DENIED", "trait outside parent ceiling: " .. id) end
    end
    local requestable: {string} = {}
    for _, id in ipairs(ceiling) do if not parent or bounds.member(id, parent) then requestable[#requestable + 1] = id end end
    local result: placement_types.Preferences = base or {options = {}, mcp_tools = host.gateway_tools, instructions = ""}
    result.active_traits, result.requestable, result.context = active, requestable, requested.context
    return result, nil
end
type Agent = {closure: agent_resolver.Closure, checked: agent_resolver.Checked, preferences: placement_types.Preferences}
-- agent_route resolves the framework agent a definition or saved profile
-- names from this same snapshot, checks the driver's parity and measures the
-- closure's exact preferences. Its composed prompt and context travel through
-- the profile instruction channel, never as the caller's text.
local function agent_route(pinned: catalog.Pinned, launch: definition.Definition, selected: Selected?, host: policy_types.Policy, policy_data: Object, driver_id: string): (Agent?, Reply?)
    local ref = selected and selected.profile.agent_ref or launch.agent_ref
    if not ref then return nil, nil end
    if launch.agent_ref and ref ~= launch.agent_ref then return nil, M.fail("CONFLICT", "saved profile agent reference differs from launch definition") end
    local closure, closure_code, closure_error = agent_resolver.resolve(pinned, ref)
    if not closure then return nil, M.fail(closure_code or "UNAVAILABLE", closure_error or "agent definition") end
    local pinned_digest = selected and selected.profile.spec_digest
    if pinned_digest and pinned_digest ~= closure.digest then return nil, M.fail("CONFLICT", "saved profile spec digest differs from resolved agent closure") end
    local route, route_code, route_error = agent_resolver.check_route(pinned, closure,
        {driver_id = driver_id, model_map = host.agent_model_map, admitted_delegates = host.agent_delegates})
    if not route then return nil, M.fail(route_code or "UNAVAILABLE", route_error or "agent route") end
    if route.model then
        local restrictions, restrictions_error = effective_schema.decode_profile_restrictions(policy_data.profile_restrictions)
        if not restrictions then return nil, M.fail("NOT_FOUND", restrictions_error or "policy") end
        if restrictions[effective_schema.path("model")] == nil then
            return nil, M.fail("UNSUPPORTED_CAPABILITY", "host policy declares no model option for the mapped agent model")
        end
    end
    local preferences, preferences_refused = agent_preferences(selected, closure, route, host, policy_data.profile_instructions == true)
    if not preferences then return nil, preferences_refused end
    return {closure = closure, checked = route, preferences = preferences}, nil
end
-- effective_view is the profile a start runs as: its own values, with what
-- the policy and the driver's declared options decide.
local function effective_view(launch: definition.Definition, selected: Selected?, requested: profiles.Overrides, preferences: placement_types.Preferences?, choice: Choice, private_home: boolean): (profiles.Profile?, string?)
    local launch_policy = choice.policy
    local view: profiles.Profile = selected and assert(profiles.profile(selected.profile)) or {
        schema_revision = profiles.SCHEMA, name = requested.name or launch.title, definition_ref = launch.ref, role = requested.role, context = requested.context,
        active_traits = preferences and preferences.active_traits or nil, requestable = preferences and preferences.requestable or nil,
        driver_binding_ref = launch.binding_ref, provider = {}, bee = {}}
    local descriptor = choice.descriptor
    if descriptor then
        local compiled, compile_error = effective_schema.compile(descriptor, choice.policy_data, nil, preferences and preferences.options or {}, nil, nil, nil, choice.placement)
        if not compiled then return nil, compile_error or "Driver option schema unavailable" end
        for name, raw in pairs(bounds.object(descriptor.options.fields) or {}) do
            local field = bounds.object(raw)
            local path = field and bounds.id(field.path)
            local value = compiled.values[name]
            if path and value ~= nil then
                if path == "provider.model" and type(value) == "string" then view.provider.model = value
                elseif path == "provider.effort" and type(value) == "string" then view.provider.effort = value
                elseif path == "provider.permission_mode" and type(value) == "string" then view.provider.permission_mode = value
                elseif path:match("^provider.options%.") then
                    view.provider.options = view.provider.options or {}
                    view.provider.options[name] = value
                end
            end
        end
    end
    if launch_policy.instructions then view.provider.system_prompt_append = launch_policy.instructions end
    if view.bee.mcp == nil then
        local tools: {profiles.Mcp} = {}
        for _, tool in ipairs(launch_policy.gateway_tools) do tools[#tools + 1] = {tool = tool, scope = {}} end
        view.bee.mcp = tools
    end
    local answers = launch_policy.permission_answers
    if answers == "ask" then view.bee.permission_answers = "ask"
    elseif answers == "deny" then view.bee.permission_answers = "deny"
    elseif answers == "provider" then view.bee.permission_answers = "provider" end
    if not view.placement then
        local placed = choice.placement_profile
        if placed and choice.placement_binding.placement_kind == "docker" then view.placement = {kind = "docker", profile_ref = placed.ref}
        else view.placement = {kind = "native", home = private_home and "private" or "machine"} end
    end
    if requested.account then view.account = requested.account end
    if requested.worktree == "dedicated" or (launch.options and launch.options.worktree == "dedicated") then view.worktree = "dedicated" end
    return view, nil
end
function M.resolve_pinned(pinned: catalog.Pinned, launch: definition.Definition, mode: string?, saved: Selected?, spawn_overrides: unknown?): (Plan?, Reply?)
    local requested, override_error = profiles.overrides(spawn_overrides)
    if not requested then return nil, M.fail("INVALID", override_error or "invalid spawn overrides") end
    local parent = bounds.ids(ctx.get("bee.agent.trait_ceiling"), true)
    local selected: Selected? = nil
    if saved then
        local invalid = profile_validation.check(pinned, saved.profile)
        if invalid then return nil, M.fail("UNSUPPORTED_CAPABILITY", invalid) end
        local profile, profile_refused = narrowed(saved, requested, parent)
        if not profile then return nil, profile_refused end
        selected = profile
    end
    local chosen = launch.default_mode
    if mode and mode ~= chosen then
        if not definition.allows(launch, "mode") then return nil, M.fail("FORBIDDEN", "definition " .. launch.ref .. " does not allow a mode override") end
        if not bounds.member(mode, definition.MODES) then return nil, M.fail("INVALID", "mode must be window, session or batch") end
        chosen = mode
    end
    local binding, binding_fault, generation = usable_binding(pinned, launch.binding_ref)
    if not binding then return nil, {ok = false, error = binding_fault, value = nil} end
    local private_default: boolean? = nil
    for _, profile in ipairs(binding.profiles) do
        if profile.id == launch.profile_id and profile.supported and profile.mode == chosen then private_default = profile.private_home end
    end
    if private_default == nil then return nil, M.fail("UNSUPPORTED_CAPABILITY", "profile " .. launch.profile_id .. " of " .. launch.binding_ref .. " does not run in mode " .. chosen) end
    local policy_entry = catalog.entry(pinned, launch.policy_ref)
    if not policy_entry then return nil, M.fail("NOT_FOUND", "launch policy " .. launch.policy_ref .. " is not in the registry") end
    local host, host_error = policy.decode(launch.policy_ref, policy_entry)
    if not host then return nil, M.fail("INVALID", host_error or "policy") end
    local preferences: placement_types.Preferences? = nil
    local refusal_code = "INVALID"
    local agent, agent_refused = agent_route(pinned, launch, selected, host, bounds.object(policy_entry.data) or {}, binding.driver_id)
    if agent_refused then return nil, agent_refused end
    if agent then preferences, refusal_code = agent.preferences, "NOT_FOUND"
    elseif selected then
        local computed, preference_error = profiles.preferences(selected.profile)
        if not computed then return nil, M.fail("UNSUPPORTED_CAPABILITY", preference_error or "Profile preferences cannot be rendered") end
        preferences, refusal_code = with_authority(computed, selected.grant_id), "UNSUPPORTED_CAPABILITY"
    end
    if not selected and (requested.traits or requested.context or parent) then
        local surfaced, surface_refused = unsaved_preferences(host, requested, parent, preferences)
        if not surfaced then return nil, surface_refused end
        preferences, refusal_code = surfaced, "DENIED"
    end
    local place = selected and selected.profile.placement or nil
    if selected and selected.profile.driver_binding_ref ~= launch.binding_ref then return nil, M.fail("CONFLICT", "Profile driver binding differs from the admitted definition") end
    if place and place.kind == "native" and place.home == "machine" and not host.allow_host_home then
        return nil, M.fail("FORBIDDEN", "Host policy does not admit machine home")
    end
    local placement_profile_ref: string? = nil
    if place then placement_profile_ref = place.kind == "docker" and place.profile_ref or placement_profiles.DEFAULT end
    if placement_profile_ref and not bounds.member(placement_profile_ref, host.placement_profiles) then return nil, M.fail("FORBIDDEN", "launch policy does not admit this placement profile") end
    local choice, choice_fault = M.choose(pinned, {binding_ref = launch.binding_ref, profile_id = launch.profile_id, policy_ref = launch.policy_ref,
        placement_profile_ref = placement_profile_ref, preferences = preferences}, binding)
    if not choice then
        local fault = assert(choice_fault)
        return nil, M.fail(fault.code == "POLICY" and refusal_code or fault.code, fault.message)
    end
    local placement, launch_policy = choice.placement_binding, choice.policy
    -- A container shares no home with the host, so its CLI login travels as
    -- the definition's Docker credentials.
    local private_home = private_default
    if place and place.kind == "native" then private_home = place.home == "private" end
    launch.credentials = definition.credential_names(launch, placement.placement_kind, private_home)
    if selected then
        local profile = selected.profile
        if profile.bee.credential_refs then
            for _, ref in ipairs(profile.bee.credential_refs) do
                if not bounds.member(ref, launch.credentials) then return nil, M.fail("DENIED", "bee.credential_refs: definition does not admit " .. ref) end
            end
            launch.credentials = profile.bee.credential_refs
        end
        for name, value in pairs(profile.provider.env or {}) do
            if value.kind == "credential" and not bounds.member(value.credential_ref, launch.credentials) then return nil, M.fail("DENIED", "provider.env." .. name .. ": credential reference is outside the selected definition/credential_refs") end
        end
        for _, destination in ipairs(profile.bee.workspaces or {}) do
            for _, operation in ipairs(destination.operations) do
                if not security.can("funcs.call", operation) then return nil, M.fail("DENIED", "bee.workspaces: host does not admit owner operation " .. operation .. " for destination " .. destination.workspace_id) end
            end
        end
    end
    -- A listed profile needs a host-selected executable; the driver names
    -- which one when it prepares, and the policy binds that exact name.
    local has_absolute_executable = placement.placement_kind == "docker"
    for _, executable in pairs(launch_policy.executables) do
        if executable:sub(1, 1) == "/" then has_absolute_executable = true end
    end
    if not has_absolute_executable then return nil, M.fail("UNAVAILABLE", "launch policy " .. launch.policy_ref .. " has no absolute executable binding") end
    local overrides: {string} = {}
    for _, name in ipairs(launch.allowed_overrides) do
        if not bounds.member(name, policy.OVERRIDES) or definition.policy_admits(launch_policy.allowed_overrides, name) then overrides[#overrides + 1] = name end
    end
    local placed = choice.placement_profile
    local plan_digest, digest_error = canonical.digest({definition = launch.digest, binding = binding.binding_digest.entry, profile = binding.profile_digest.entry, policy = launch_policy.digest,
        placement_profile_ref = placed and placed.ref or nil, placement_profile_digest = placed and placed.digest or nil,
        placement_binding_ref = placement.binding_id, placement_binding_digest = placement.binding_digest, placement_methods = placement.methods,
        provider = choice.provider, mode = chosen, saved_profile = selected, spawn_overrides = next(requested) ~= nil and requested or nil,
        agent = agent and agent.closure.digest or nil, agent_model = agent and agent.checked.model or nil, declined_tuning = agent and agent.checked.declined or nil})
    if not plan_digest then return nil, M.fail("INVALID", digest_error or "plan") end
    local view, view_error = effective_view(launch, selected, requested, preferences, choice, private_home)
    if not view then return nil, M.fail("INVALID", view_error or "launch profile") end
    local saved_name = saved and saved.profile.name or nil
    return {trait_ceiling = parent, spawn_overrides = next(requested) ~= nil and requested or nil, effective_profile = view, effective_profile_digest = canonical.digest(view),
        title = titles.join({saved_name, view.name ~= saved_name and view.name or nil, view.role}), definition_ref = launch.ref, definition = launch,
        binding_ref = launch.binding_ref, binding_digest = binding.binding_digest.entry, driver_id = binding.driver_id,
        profile_id = launch.profile_id, profile_digest = binding.profile_digest.entry, policy_ref = launch.policy_ref, policy_digest = launch_policy.digest,
        permission_answers = launch_policy.permission_answers, placement_profile_ref = placed and placed.ref or nil,
        placement_binding_ref = placement.binding_id, placement_methods = placement.methods, placement_kind = placement.placement_kind, overrides = overrides,
        catalog_generation = generation, mode = chosen, plan_digest = plan_digest,
        saved_profile_id = selected and selected.profile_id or nil, saved_profile_revision = selected and selected.revision or nil,
        agent_ref = agent and agent.closure.ref or nil, spec_digest = agent and agent.closure.digest or nil, agent_tools = agent and agent.closure.tool_names or nil,
        agent_model = agent and agent.checked.model or nil, declined_tuning = agent and agent.checked.declined or nil, choice = choice}, nil
end
-- A caller composing a larger host plan retains the same snapshot for its
-- other declarations.
function M.read(pinned: catalog.Pinned, definition_ref: string, mode: string?): (Plan?, Reply?)
    local launch, definition_error = read_definition(pinned, definition_ref)
    if not launch then return nil, M.fail("NOT_FOUND", definition_error or "definition") end
    return M.resolve_pinned(pinned, launch, mode, nil, nil)
end
function M.resolve(definition_ref: string, mode: string?, workspace: string?, saved_id: string?, saved_revision: integer?, spawn_overrides: unknown?): (Plan?, Reply?)
    local selected: Selected? = nil
    if saved_id or saved_revision then
        if not workspace or not saved_id or (saved_revision and saved_revision < 1) then return nil, M.fail("INVALID", "saved profile needs workspace, identity and revision") end
        local found, profile_refused = selected_profile(workspace, saved_id, saved_revision, definition_ref)
        if not found then return nil, profile_refused end
        selected = found
    end
    local pinned, pin_error = catalog.pin()
    if not pinned then return nil, M.fail("UNAVAILABLE", pin_error or "pin the registry") end
    local launch, definition_error = read_definition(pinned, definition_ref)
    if not launch then return nil, M.fail("NOT_FOUND", definition_error or "definition") end
    return M.resolve_pinned(pinned, launch, mode, selected, spawn_overrides)
end
-- The admitted facts a window session keeps for its current attempt. Its
-- hooks are judged under them until its carrier starts again.
type SessionAdmission = {definition: string, plan_digest: string, driver_binding_ref: string, provider: string,
    profile_id: string, effective_profile: profiles.Profile?, profile_digest: string?, overrides: profiles.Overrides?,
    saved_profile_id: string?, saved_profile_revision: integer?, placement_methods: {[string]: string}, trait_ceiling: {string}?, authority: authority.Authority}
function M.session_admission(plan: Plan): SessionAdmission
    return {definition = plan.definition_ref, plan_digest = plan.plan_digest, driver_binding_ref = plan.binding_ref, provider = plan.driver_id,
        profile_id = plan.profile_id, effective_profile = plan.effective_profile, profile_digest = plan.effective_profile_digest,
        overrides = plan.spawn_overrides, saved_profile_id = plan.saved_profile_id, saved_profile_revision = plan.saved_profile_revision,
        placement_methods = plan.placement_methods, trait_ceiling = plan.trait_ceiling,
        authority = authority.of({driver = plan.binding_ref, choice = plan.choice, profile = plan.effective_profile,
            credentials = plan.definition.credentials, conversation = plan.spawn_overrides and plan.spawn_overrides.resume_ref})}
end
type Standing = {definition_ref: string, binding_ref: string, profile_id: string, workspace_id: string,
    saved_profile_id: string?, saved_profile_revision: integer?}
-- stands is why the choices a session runs under stop admitting it, as the
-- step the person takes: a removed launch definition, an unusable driver, a
-- deleted saved profile or inactive profile authority. A running carrier
-- also refuses a definition that selects another driver profile and a saved
-- profile past its admitted revision; a resumed carrier is admitted under
-- the definition's driver and the profile's current revision.
local function stands(pinned: catalog.Pinned, definition_ref: string, workspace: string, saved_id: string?, running: Standing?): (definition.Definition?, string?)
    local launch = read_definition(pinned, definition_ref)
    if not launch then return nil, "This session's launch definition " .. definition_ref .. " is no longer installed; start a new session." end
    if running and (launch.binding_ref ~= running.binding_ref or launch.profile_id ~= running.profile_id) then
        return nil, "This session's launch definition now selects another driver; restart this session to apply it."
    end
    if not usable_binding(pinned, launch.binding_ref) then
        return nil, "This session's driver " .. launch.binding_ref .. " is no longer usable on this host; install it again, then restart this session."
    end
    if saved_id then
        local value, refused = saved_record(workspace, saved_id)
        if not value then return nil, refused and refused.error and refused.error.message or "saved profile is unavailable" end
        if value.tombstone ~= false then return nil, PROFILE_DELETED end
        if running and value.revision ~= running.saved_profile_revision then
            return nil, "The saved profile this session uses changed; restart this session to apply the changed profile."
        end
        if value.grant_state ~= "active" then return nil, profile_authority(value.grant_state) end
    end
    return launch, nil
end
-- standing: a running session's admission stands while the choices it was
-- admitted under hold. Changed measurements of the same choices, as an
-- upgrade makes, leave it standing; they apply when its carrier next starts.
function M.standing(admitted: Standing): (definition.Definition?, catalog.Pinned?, string?)
    local pinned, pin_error = catalog.pin()
    if not pinned then return nil, nil, pin_error or "pin the registry" end
    local launch, refusal = stands(pinned, admitted.definition_ref, admitted.workspace_id, admitted.saved_profile_id, admitted)
    if not launch then return nil, nil, refusal end
    return launch, pinned, nil
end
-- resumable is why a session whose carrier is gone cannot resume under its
-- definition and saved profile, or nil when it can.
function M.resumable(definition_ref: string, workspace: string, saved_id: string?): string?
    local pinned, pin_error = catalog.pin()
    if not pinned then return pin_error or "pin the registry" end
    local _, refusal = stands(pinned, definition_ref, workspace, saved_id, nil)
    return refusal
end
function M.overrides(plan: Plan, name: string): boolean
    return bounds.member(name, plan.overrides) ~= nil
end
return M

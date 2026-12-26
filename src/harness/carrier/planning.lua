-- MIT. One driver launch over the host's resolved choices, frozen as the
-- spec its attempt runs.
local gateway_configuration = require("gateway_configuration")
local bounds = require("bounds")
local continuation = require("continuation")
local driver_types = require("driver_types")
local placement_types = require("placement_types")
local placement_decode = require("placement_decode")
local placement_spec = require("placement_spec")
local driver_reply = require("driver_reply")
local service_reply = require("service_reply")
local carrier_types = require("carrier_types")
local resolution = require("resolution")
local readiness = require("readiness")
local effective_schema = require("effective_schema")
local M = {}
type Object = {[string]: unknown}
type Reply = service_reply.Reply
type IO = carrier_types.IO
type Request = carrier_types.Request
type Exchange = carrier_types.Exchange
type Choice = carrier_types.Choice
type Spec = placement_types.Spec
local function reply_of(value: unknown, err: string?): (Reply?, string?)
    if err then return nil, err end
    return service_reply.decode(value)
end
type ExecutableCapability = {streaming: boolean, read_only_volume: boolean, detail: string}
local function executable_capability(value: unknown): (ExecutableCapability?, string?)
    local capabilities = bounds.object(value)
    if not capabilities then return nil, "capabilities must be an object" end
    local capability_fields = bounds.fields(capabilities, {"capability", "exit_observation", "stdin_close", "detail", "executable_measurement", "resource_authority",
        "delegated_resource_grants", "revocation_enforcement", "credential_broker", "credential_projections", "max_chunk_bytes", "gateway", "max_write_bytes",
        "max_outstanding_chunks", "max_spool_bytes", "max_evidence_page", "canonical"})
    if capability_fields then return nil, "capabilities: " .. capability_fields end
    local report = bounds.object(capabilities.executable_measurement)
    if not report then return nil, "executable_measurement must be an object" end
    local report_fields = bounds.fields(report, {"streaming", "read_only_volume", "detail"})
    local detail = bounds.text(report.detail, 4096)
    if report_fields or type(report.streaming) ~= "boolean" or type(report.read_only_volume) ~= "boolean" or detail == nil then
        return nil, "executable_measurement is malformed"
    end
    return {streaming = report.streaming, read_only_volume = report.read_only_volume, detail = detail}, nil
end
local function executable_measurement(value: unknown, expected_path: string): (placement_types.ExecutableMeasurement?, string?)
    local object = bounds.object(value)
    if not object then return nil, "measurement must be an object" end
    local unknown_field = bounds.fields(object, {"revision", "path", "kind", "interpreter", "size", "digest", "identity"})
    local revision, path = bounds.id(object.revision), bounds.text(object.path, bounds.MAX_TEXT_BYTES)
    local kind = bounds.member(object.kind, {"elf", "script", "other"})
    local size, digest = bounds.count(object.size), bounds.text(object.digest, 64)
    local interpreter: string? = nil
    if object.interpreter ~= nil then interpreter = bounds.text(object.interpreter, 4096) end
    if unknown_field then return nil, "measurement: " .. unknown_field end
    if not revision then return nil, "measurement revision is invalid" end
    if path ~= expected_path then return nil, "measurement names another path" end
    if not kind then return nil, "measurement kind is invalid" end
    if size == nil then return nil, "measurement size is invalid" end
    if not digest then return nil, "measurement digest is invalid" end
    if #digest ~= 64 or not digest:match("^[0-9a-f]+$") then return nil, "measurement digest is invalid" end
    if object.interpreter ~= nil and not interpreter then return nil, "measurement interpreter is invalid" end
    if (kind == "script") ~= (interpreter ~= nil) then return nil, "measurement interpreter does not match its kind" end
    local decoded_kind: string
    if kind == "elf" then decoded_kind = "elf"
    elseif kind == "script" then decoded_kind = "script"
    else decoded_kind = "other" end
    local identity: placement_types.ExecutableIdentity? = nil
    if object.identity ~= nil then
        local decoded_identity, identity_error = placement_decode.executable_identity(object.identity)
        if not decoded_identity then return nil, "measurement " .. tostring(identity_error) end
        if decoded_identity.size ~= size then return nil, "measurement identity names another size" end
        identity = decoded_identity
    end
    local decoded: placement_types.ExecutableMeasurement = {revision = revision, kind = decoded_kind, digest = digest, identity = identity}
    return decoded, nil
end
local function must(io: IO, target: string, request: unknown): (unknown, string?)
    local raw, call_error = io.call(target, request)
    local reply, reply_error = reply_of(raw, call_error)
    if not reply then return nil, target .. ": " .. tostring(reply_error) end
    if reply.ok == false then return nil, target .. ": " .. reply.error.code .. ": " .. reply.error.message end
    return reply.value, nil
end
-- measure_executable: the host-selected executable is measured by placement,
-- read-only, and the runner verifies the measurement again before exec. An
-- enabled exchange stands on an acceptance record that names that
-- measurement of a native image, so it needs a bound absolute path and a
-- runtime that can measure it; a fixture policy proceeds without. The second
-- value is why the exchange cannot run, the third why the launch cannot.
function M.measure_executable(io: IO, choice: Choice, path: string): (placement_types.ExecutableMeasurement?, string?, string?)
    local exchange, methods = choice.exchange, choice.placement_binding.methods
    local production = exchange ~= nil and not choice.policy.fixture
    local reason: string? = nil
    local function refuse(text: string) reason = reason or text end
    if production then
        if not methods.capabilities then refuse("production exchange: selected placement cannot measure an executable")
        else
            local raw, capabilities_error = must(io, methods.capabilities, {})
            if capabilities_error then return nil, nil, capabilities_error end
            local reported, report_error = executable_capability(raw)
            if not reported then return nil, nil, "placement returned malformed executable capabilities: " .. tostring(report_error) end
            if not reported.streaming then refuse("production exchange: this runtime cannot measure an executable as a stream")
            elseif not reported.read_only_volume then refuse("production exchange: the measurement volume is not proven read-only on this runtime: " .. reported.detail) end
        end
    end
    if path:sub(1, 1) ~= "/" then
        if production then refuse("production exchange: the launch policy binds no absolute executable to measure") end
        return nil, reason, nil
    end
    if not methods.measure_executable then
        if production then refuse("production exchange: selected placement cannot measure the executable") end
        return nil, reason, nil
    end
    local raw, call_error = io.call(methods.measure_executable, {path = path})
    local reply, reply_error = reply_of(raw, call_error)
    if not reply then return nil, nil, "measure executable: " .. tostring(reply_error) end
    if not reply.ok then
        local fault = reply.error or {code = "UNAVAILABLE", message = "measurement failed"}
        if production then refuse("production exchange: executable measurement: " .. fault.code .. ": " .. fault.message) end
        return nil, reason, nil
    end
    local measurement, measured_error = executable_measurement(reply.value, path)
    if not measurement then return nil, nil, "measure executable returned an invalid measurement: " .. tostring(measured_error) end
    if exchange then
        if production and measurement.kind ~= "elf" then
            refuse("production exchange: the executable is a " .. measurement.kind .. ", whose measurement does not cover what runs; a production exchange needs a native image")
        end
        if exchange.executable_revision ~= measurement.revision then refuse("permission exchange acceptance: executable measurement revision changed since acceptance") end
        if exchange.executable_kind ~= measurement.kind then refuse("permission exchange acceptance: executable kind changed since acceptance") end
        if exchange.executable_digest ~= measurement.digest then refuse("permission exchange acceptance: executable measurement changed since acceptance") end
    end
    return measurement, reason, nil
end
-- A launch may declare a host file it needs before it starts. Bee never
-- copies the owner's configuration or credentials into a private home, so a
-- launch that needs one is only available where the profile inherits the
-- host user's home. The refusal names the declared file without assuming a
-- provider-specific configuration format.
function M.required_file_refusal(launch: driver_types.Launch, private_home: boolean): string?
    if not private_home or not launch.required_files or #launch.required_files == 0 then return nil end
    local file = launch.required_files[1]
    if not file then return nil end
    return "the required host file " .. file.path ..
        " is only available where Bee inherits the user's home; a private home does not carry it"
end
-- option_refusal is why the installed CLI cannot take the selected options.
local function option_refusal(choice: Choice): string?
    local descriptor, selection = choice.descriptor, choice.selection
    if choice.policy.fixture or not descriptor then return nil end
    local probed = readiness.probe(selection.binding_ref, selection.profile_id, readiness.new_cache(), selection.placement_profile_ref, selection.policy_ref)
    local values: Object = {}
    local preferences = selection.preferences
    if preferences then
        for name, value in pairs(preferences.options) do values[name] = value end
        if preferences.instructions ~= "" then values.system_prompt_append = preferences.instructions end
    end
    local _, invalid = effective_schema.compile(descriptor, choice.policy_data, probed.result and probed.result.capabilities or {}, values, nil, nil, nil, choice.placement)
    return invalid
end
-- A launch line may allow gateway tools by name only within the admitted
-- set: neither the client's own allow list nor a tool annotation is
-- authorization. Session is the gateway's reserved control tool.
function M.tool_refusal(argv: {string}, gateway: placement_types.Gateway?): string?
    local prefix = "^mcp__" .. gateway_configuration.SERVER
    for index, item in ipairs(argv) do
        local listed: string? = nil
        if item == "--allowedTools" or item == "--allowed-tools" then listed = argv[index + 1]
        elseif item:find("^%-%-allowed[%-]?[tT]ools=") then listed = item:match("=(.*)$") end
        for name in (listed or ""):gmatch("[^,%s]+") do
            local tool = name:match(prefix .. "__([%w_]+)$")
            if name:find(prefix) and not (tool and gateway and (tool == "session" or bounds.member(tool, gateway.tools))) then
                return "the launch allows gateway tool " .. name .. " which the binding does not admit"
            end
        end
    end
    return nil
end
-- plan: take the driver's declarative launch for the resolved choices, bind
-- its executable and requirements from the host policy, and freeze them. A
-- window may start its agent with a prompt: the message waiting for it,
-- which is not the admitted brief.
function M.plan(io: IO, request: Request, prompt: string?): (Spec?, string?)
    local choice = request.choice
    local binding, profile, launch_policy, placement_binding, exchange = choice.binding, choice.profile, choice.policy, choice.placement_binding, choice.exchange
    if exchange and not request.workspace_id then return nil, "a permission exchange needs the request's workspace" end
    local refusal = option_refusal(choice)
    if refusal then return nil, refusal end
    local configuration, gateway_error = resolution.configuration(choice, request.action_id, choice.placement.kind == "docker" and "docker" or nil)
    if not configuration then return nil, gateway_error end
    local input = configuration.gateway
    local gateway: placement_types.Gateway? = input and {endpoint = input.endpoint, tools = input.tools, destination = input.token_environment,
        hooks = input.hooks, hook_destination = input.hook_token_environment} or nil
    local prepare_target, normalize_target = binding.methods.prepare, binding.methods.normalize
    if not prepare_target or not normalize_target then return nil, "binding " .. binding.binding_id .. " binds no prepare or normalize" end
    local resume_ref: string? = nil
    local previous_private_home: boolean? = nil
    if request.previous_attempt_id then
        if not request.session_ref then return nil, "continuation needs a retained session" end
        if profile.mode == "window" and request.brief ~= "" then return nil, "window continuation cannot replay a brief" end
        local resolver = profile.mode == "window" and continuation.resolve_window or continuation.resolve
        local resumed, resume_error, private_home = resolver(io.call, {thread_id = request.thread_id, action_id = request.action_id, attempt_id = request.attempt_id,
            owner_id = request.owner_id, previous_attempt_id = request.previous_attempt_id, session_ref = request.session_ref,
            binding_ref = binding.binding_id, binding_digest = binding.binding_digest.entry, profile_id = profile.id, profile_digest = binding.profile_digest.entry,
            placement_binding_ref = placement_binding.binding_id, placement_binding_digest = placement_binding.binding_digest, placement_methods = placement_binding.methods})
        -- A window whose previous agent began no conversation starts a new
        -- one in the same session and its home.
        if not resumed and not (profile.mode == "window" and resume_error == continuation.NO_CONVERSATION) then return nil, resume_error end
        previous_private_home = private_home
        if resumed then
            resume_ref = resumed
            local dispatch = binding.methods.dispatch
            if not dispatch then return nil, "driver has no continuation method" end
            prepare_target = dispatch
        end
    end
    if not resume_ref and request.resume_ref ~= nil then
        if profile.mode ~= "window" then return nil, "initial resume_ref requires a window profile" end
        resume_ref = request.resume_ref
    end
    configuration.context = profile.mode == "window" and "window" or (resume_ref and "resume" or "first_turn")
    local private_home = previous_private_home
    if private_home == nil then
        private_home = profile.private_home
        local preferences = choice.selection.preferences
        if preferences and preferences.home then private_home = preferences.home == "private" end
    end
    if placement_binding.placement_kind == "docker" then private_home = true end
    if launch_policy.provider_ref and not private_home then return nil, "selected provider configuration requires a private-home profile" end
    if not private_home and not launch_policy.allow_host_home then return nil, "launch policy does not authorize host HOME" end
    local prepare_request: Object = {descriptor_ref = binding.descriptor_ref, placement = choice.placement, option_provenance = launch_policy.option_provenance}
    for name, value in pairs(launch_policy.prepare_options) do prepare_request[name] = value end
    prepare_request.profile_id = profile.id
    prepare_request.brief = request.brief
    if prompt then
        if profile.mode ~= "window" then return nil, "only a window starts its agent with a prompt" end
        prepare_request.brief = prompt
    end
    prepare_request.resume_ref = resume_ref
    -- The host enabled an interactive permission exchange: the driver
    -- prepares the launch shape that keeps stdin open for the responses.
    if exchange and (exchange.transport == nil or exchange.transport == "stdio") then prepare_request.permission_exchange = true end
    -- The driver shapes its launch to reach the admitted gateway tools and
    -- to load the hook adapter the runner writes.
    if gateway then
        prepare_request.gateway_tools = gateway.tools
        if #gateway.hooks > 0 then prepare_request.gateway_hooks = gateway.hooks end
    end
    local prepared, prepare_error = io.call(prepare_target, prepare_request)
    if prepare_error or type(prepared) ~= "table" then return nil, "driver prepare: " .. tostring(prepare_error) end
    local prepared_reply = bounds.object(prepared)
    if not prepared_reply then return nil, "driver prepare: reply must be an object" end
    local unexpected = bounds.fields(prepared_reply, {"ok", "error", "launch"})
    if unexpected then return nil, "driver prepare: " .. unexpected end
    if prepared_reply.ok ~= true then return nil, "driver prepare: " .. tostring(prepared_reply.error or "driver refused launch") end
    local decoded_launch, launch_error = driver_reply.launch(prepared_reply.launch)
    if not decoded_launch then return nil, "driver prepare: " .. tostring(launch_error) end
    local launch: driver_types.Launch = decoded_launch
    -- The provider home the driver declares follows the HOME this launch
    -- selected, never the driver's own default.
    if launch.provider_home then launch.provider_home.private = private_home end
    refusal = M.required_file_refusal(launch, private_home) or M.tool_refusal(launch.argv, gateway)
    if refusal then return nil, refusal end
    if request.session_ref then
        local home: string? = nil
        for _, resource in ipairs(request.resources) do
            if resource.purpose == "session" and resource.access == "write" then
                if home then return nil, "retained session needs exactly one home resource" end
                home = resource.name
            end
        end
        if not home then return nil, "retained session needs a writable session resource" end
        launch.home_ref = home
    end
    if request.working_directory then launch.working_directory_ref = request.working_directory end
    local runtime_name = launch.executable
    local bound = launch_policy.executables[runtime_name]
    if not bound then return nil, "launch policy " .. launch_policy.ref .. " binds no executable " .. runtime_name end
    launch.executable = bound
    if placement_binding.placement_kind == "docker" then
        local name = runtime_name:match("^([A-Za-z0-9_.%-]+)$")
        if not name then return nil, "Docker executable has no runtime name" end
        launch.executable = "/usr/local/bin/" .. name
    end
    local measurement, exchange_refusal, measure_error = M.measure_executable(io, choice, launch.executable)
    if measure_error or exchange_refusal then return nil, measure_error or exchange_refusal end
    local environment: {[string]: string} = {}
    for name, value in pairs(request.environment) do environment[name] = value end
    for name, value in pairs(launch_policy.environment) do
        -- A resumed session keeps the configuration root in which its provider
        -- recorded the conversation. Fresh sessions still inherit every
        -- host-selected override from the current profile.
        if previous_private_home ~= true or launch_policy.host_environment[name] == nil then environment[name] = value end
    end
    if placement_binding.placement_kind == "docker" then
        environment.HOME = nil
        local home = launch.provider_home
        if home then
            if home.variable then environment[home.variable] = nil end
            for _, item in ipairs(home.extra_variables or {}) do environment[item.variable] = nil end
        end
    end
    local environment_refs: {[string]: string} = {}
    if not private_home then environment_refs.HOME = "bee.env:machine_home" end
    refusal = driver_reply.unsupplied(launch, request.resources, environment, environment_refs)
    if refusal then return nil, refusal end
    local preferences = choice.selection.preferences
    local spec: Spec = {
        workspace_id = request.workspace_id, idempotency_key = request.request_key, owner_id = request.owner_id, owner_incarnation = request.owner_incarnation,
        action_id = request.action_id, attempt_id = request.attempt_id, binding_ref = binding.binding_id, profile_id = profile.id,
        binding_digest = binding.binding_digest.entry, profile_digest = binding.profile_digest.entry,
        placement_binding = placement_binding, placement_profile = choice.placement_profile, authority_grant_id = preferences and preferences.authority_grant_id or nil,
        launch = launch, executable = measurement, gateway = gateway, resources = request.resources, environment = environment, environment_refs = environment_refs,
        projections = request.projections or {}, session_ref = request.session_ref, account_ref = request.account_ref, resume_ref = request.resume_ref, options = request.options,
        required_cleanup = launch_policy.required_cleanup, required_exit_observation = launch_policy.required_exit_observation,
        timeouts = {stop_grace_ms = launch_policy.stop_grace_ms, drain_ms = launch_policy.runner_drain_ms, retain_ms = launch_policy.retain_ms, hook_drain_ms = launch_policy.drain_ms},
        rules = {policy_ref = launch_policy.ref, policy = choice.policy_data, descriptor = choice.descriptor, placement = choice.placement, options = preferences and preferences.options or {}},
        configuration = {target = assert(binding.methods.configure), writable_roots = choice.writable_roots, request = configuration},
        thread_id = request.thread_id, parent_action_id = request.parent_action_id, previous_attempt_id = request.previous_attempt_id, origin_view = request.origin_view,
        title = request.title, mode = profile.mode, protocol = profile.protocol, brief = request.brief, driver_id = binding.driver_id, driver_title = binding.title,
        descriptor_ref = binding.descriptor_ref, normalize_target = normalize_target, conversation = resume_ref, selection = choice.selection,
        prepare_options = launch_policy.prepare_options, profile_grants = request.profile_grants or {}, gateway_surface = launch_policy.gateway_surface,
        gateway_ttl_ms = launch_policy.gateway_ttl_ms, exchange = exchange, plan_digest = ""}
    local plan_digest, digest_error = placement_spec.digest(spec)
    if not plan_digest then return nil, digest_error end
    spec.plan_digest = plan_digest
    return spec, nil
end
M.reply_of = reply_of
M.must = must
return M

local placement_types = require("placement_types")
local configuration = require("configuration")

-- The host enables an exchange by naming adapter, acceptance and fixture digest;
-- production policies pin the profile's adapter.
type PermissionExchange = {adapter_ref: string, acceptance_ref: string, fixture_digest: string, approver_policy: string, ttl_ms: integer}
type EnvironmentResolver = (string) -> (string?, string?)
type Policy = {
    ref: string,
    digest: string,
    permission_exchange: PermissionExchange?,
    permission_answers: string,
    provider_ref: string?,
    instructions: string?,
    instruction_builder: configuration.InstructionBuilder?,
    prepare_options: {[string]: unknown},
    option_provenance: {[string]: unknown}?,
    required_cleanup: placement_types.Capability,
    required_exit_observation: placement_types.ExitObservation,
    stop_grace_ms: integer,
    drain_ms: integer,
    runner_drain_ms: integer,
    retain_ms: integer,
    executables: {[string]: string},
    environment: {[string]: string},
    host_environment: {[string]: string},
    allow_host_home: boolean,
    -- Empty means no gateway binding.
    gateway_tools: {string},
    gateway_surface: {[string]: unknown}?,
    -- Maps agent model names to driver model ids; an unmapped model is refused.
    agent_model_map: {[string]: string},
    -- Empty means no delegation.
    agent_delegates: {string},
    gateway_hooks: {string},
    hook_command_ref: string?,
    fixture: boolean,
    placement_profiles: {string},
    placement_binding: string?,
    placement_options: {[string]: unknown}?,
    allowed_overrides: {string}?,
}

return {}

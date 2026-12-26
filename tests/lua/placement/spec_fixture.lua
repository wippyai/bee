-- MIT. Specs for placement tests: the fields a case names over plain
-- defaults, and the host choices a launch resolution fixes for its policy.
local json = require("json")
local bounds = require("bounds")
local types = require("types")
local catalog = require("catalog")
local harness_types = require("harness_types")
local configuration_types = require("configuration_types")
local resolution = require("resolution")
local placement_profiles = require("placement_profiles")
local effective_schema = require("effective_schema")
local M = {}
type Object = {[string]: unknown}
local DIGEST = string.rep("b", 64)
local SELECTION = {"policy_ref", "preferences", "placement_profile_ref"}
-- spec completes the named fields; a policy named alone only labels the
-- configuration rules. The case keeps no alias into the spec.
function M.spec(fields: Object): types.Spec
    local value: Object = {owner_incarnation = 1, profile_id = "batch", binding_digest = DIGEST, profile_digest = DIGEST,
        placement_binding = {binding_id = "bee.placement.native.binding:binding", binding_digest = DIGEST, placement_kind = "native", methods = {}},
        thread_id = "thread." .. tostring(fields.attempt_id), title = "Fixture", mode = fields.profile_id == "window" and "window" or "batch", protocol = "stream-json", brief = "", driver_id = "fixture",
        driver_title = "Fixture", normalize_target = "bee.tests.placement.native:fixture_agent_normalize", prepare_options = {}, profile_grants = {},
        selection = {binding_ref = "bee.test:binding", profile_id = "batch", policy_ref = "bee.test:policy"}, plan_digest = DIGEST, resources = {}, environment = {}, environment_refs = {}, secrets = {},
        required_cleanup = "direct_process", required_exit_observation = "independent"}
    for key, item in pairs(fields) do if not bounds.member(key, SELECTION) then value[key] = item end end
    local timeouts: Object = {stop_grace_ms = 5000, drain_ms = 5000, retain_ms = 30000, hook_drain_ms = 1000}
    for key, item in pairs(bounds.object(fields.timeouts) or {}) do timeouts[key] = item end
    value.timeouts = timeouts
    local placement = assert(placement_profiles.placement(nil))
    value.rules = value.rules or {policy_ref = fields.policy_ref or "bee.test:policy", policy = {}, placement = placement, options = {}}
    value.configuration = value.configuration or {target = "bee.tests.placement.native:fixture_agent_configure", request = {fixture = true, placement = placement}}
    return assert(json.decode(assert(json.encode(value)))) :: types.Spec
end
-- choose resolves the policy, driver and preferences a case names, as a
-- launch does before placement sees it.
function M.choose(fields: Object): (types.Spec?, {code: string, message: string}?)
    local preferences = fields.preferences ~= nil and assert(effective_schema.decode(fields.preferences)) or nil
    local choice, fault = resolution.choose(assert(catalog.pin()), {binding_ref = assert(bounds.id(fields.binding_ref)), profile_id = assert(bounds.id(fields.profile_id)),
        policy_ref = assert(bounds.id(fields.policy_ref)), placement_profile_ref = bounds.id(fields.placement_profile_ref), preferences = preferences})
    if not choice then return nil, fault end
    local configuration, configuration_error = resolution.configuration(choice, assert(bounds.id(fields.action_id)), nil)
    if not configuration then return nil, {code = "UNAVAILABLE", message = tostring(configuration_error)} end
    configuration.context = fields.profile_id == "window" and "window" or "first_turn"
    return M.of(choice, fields, configuration), nil
end
function M.of(choice: harness_types.Choice, fields: Object, configuration: configuration_types.Request): types.Spec
    local value: Object = {}
    for key, item in pairs(fields) do value[key] = item end
    local preferences = choice.selection.preferences
    value.placement_binding = choice.placement_binding
    value.placement_profile = choice.placement_profile
    value.authority_grant_id = preferences and preferences.authority_grant_id or nil
    value.rules = {policy_ref = choice.policy.ref, policy = choice.policy_data, descriptor = choice.descriptor, placement = choice.placement, options = preferences and preferences.options or {}}
    value.configuration = {target = assert(choice.binding.methods.configure), writable_roots = choice.writable_roots, request = configuration}
    return M.spec(value)
end
return M

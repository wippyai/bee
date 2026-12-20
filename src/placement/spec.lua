-- MIT. Typed immutable attempt specification and persisted request codec.
-- One owner constructs an attempt's frozen request and delivery record and
-- decodes it back across the persistence boundary with exact validation.
local json = require("json")
local bounds = require("bounds")
local types = require("types")
local request_protocol = require("request_protocol")
local configuration = require("configuration")
local M = {}

type PlacementSpec = {
    kind: string,
    spec_json: string?,
    identity_json: string?,
}
type Measured = {
    capability: types.Capability,
    exit_observation: types.ExitObservation,
}
type AttemptSpec = {
    request: types.LaunchRequest,
    request_digest: string,
    delivery: types.ConfigurationDelivery,
    capability: types.Capability,
    exit_observation: types.ExitObservation,
    placement: PlacementSpec?,
}
type RowIdentity = {
    attempt_id: unknown,
    owner_id: unknown,
    action_id: unknown,
}

local function copy_strings(list: {string}): {string}
    local out: {string} = {}
    for index, item in ipairs(list) do out[index] = item end
    return out
end

local function copy_map(map: {[string]: string}): {[string]: string}
    local out: {[string]: string} = {}
    for key, item in pairs(map) do out[key] = item end
    return out
end

local function copy_resources(list: {types.ResourceGrant}): {types.ResourceGrant}
    local out: {types.ResourceGrant} = {}
    for index, item in ipairs(list) do
        out[index] = {
            name = item.name,
            grant_ref = item.grant_ref,
            root_ref = item.root_ref,
            subpath = item.subpath,
            access = item.access,
            purpose = item.purpose,
        }
    end
    return out
end

local function copy_request(request: types.LaunchRequest): types.LaunchRequest
    local launch = request.launch
    local copied_launch = {
        executable = launch.executable,
        argv = copy_strings(launch.argv),
        stdin = launch.stdin,
        stdin_eof = launch.stdin_eof,
        session_end = launch.session_end,
        environment = copy_strings(launch.environment),
        working_directory_ref = launch.working_directory_ref,
        home_ref = launch.home_ref,
        required_files = launch.required_files,
        login = launch.login,
        provider_home = launch.provider_home,
        readiness = launch.readiness,
    }
    local gateway: types.Gateway? = nil
    if request.gateway then
        gateway = {
            endpoint = request.gateway.endpoint,
            tools = copy_strings(request.gateway.tools),
            destination = request.gateway.destination,
            hooks = copy_strings(request.gateway.hooks),
            hook_destination = request.gateway.hook_destination,
        }
    end
    local executable: types.ExecutableMeasurement? = nil
    if request.executable then
        local id = request.executable.identity
        executable = {
            revision = request.executable.revision,
            kind = request.executable.kind,
            digest = request.executable.digest,
            identity = id and {dev = id.dev, ino = id.ino, size = id.size, ctime_ns = id.ctime_ns, mtime_ns = id.mtime_ns} or nil,
        }
    end
    local options: types.WorkdirOptions? = nil
    if request.options then
        options = {worktree = request.options.worktree}
    end
    return {
        workspace_id = request.workspace_id,
        preferences = request.preferences,
        idempotency_key = request.idempotency_key,
        owner_id = request.owner_id,
        owner_incarnation = request.owner_incarnation,
        action_id = request.action_id,
        attempt_id = request.attempt_id,
        binding_ref = request.binding_ref,
        policy_ref = request.policy_ref,
        profile_id = request.profile_id,
        binding_digest = request.binding_digest,
        profile_digest = request.profile_digest,
        launch = copied_launch,
        configuration_context = request.configuration_context,
        configuration_digest = request.configuration_digest,
        executable = executable,
        gateway = gateway,
        resources = copy_resources(request.resources),
        environment = copy_map(request.environment),
        environment_refs = copy_map(request.environment_refs),
        projections = copy_strings(request.projections),
        session_ref = request.session_ref,
        required_cleanup = request.required_cleanup,
        required_exit_observation = request.required_exit_observation,
        timeouts = {
            stop_grace_ms = request.timeouts.stop_grace_ms,
            drain_ms = request.timeouts.drain_ms,
            retain_ms = request.timeouts.retain_ms,
        },
        placement_profile_ref = request.placement_profile_ref,
        placement_profile_digest = request.placement_profile_digest,
        placement_binding_ref = request.placement_binding_ref,
        placement_binding_digest = request.placement_binding_digest,
        options = options,
    }
end

local function copy_delivery(delivery: types.ConfigurationDelivery): types.ConfigurationDelivery
    local files: {types.Configuration} = {}
    for index, file in ipairs(delivery.files) do
        files[index] = {
            secret_fields = file.secret_fields,
            composition = file.composition,
            revision = file.revision,
            path = file.path,
            content = file.content,
            digest = file.digest,
            provider_ref = file.provider_ref,
        }
    end
    return {
        environment = delivery.environment and copy_map(delivery.environment) or nil,
        arguments = copy_strings(delivery.arguments),
        files = files,
        git_writable_roots = delivery.git_writable_roots,
    }
end

function M.build(
    request: types.LaunchRequest,
    request_digest: string,
    delivery: types.ConfigurationDelivery,
    measured: Measured,
    placement: PlacementSpec?
): AttemptSpec
    local frozen_placement: PlacementSpec? = nil
    if placement then
        frozen_placement = {
            kind = placement.kind,
            spec_json = placement.spec_json,
            identity_json = placement.identity_json,
        }
    end
    return {
        request = copy_request(request),
        request_digest = request_digest,
        delivery = copy_delivery(delivery),
        capability = measured.capability,
        exit_observation = measured.exit_observation,
        placement = frozen_placement,
    }
end

-- Keep the admitted request unchanged: its digest excludes the private
-- delivery, while the durable payload includes the validated driver output.
function M.encode_stored_request(request: {[string]: unknown}, delivery: types.ConfigurationDelivery): (string?, string?)
    local stored: {[string]: unknown} = {}
    for key, value in pairs(request) do
        if key ~= "delivery" then stored[key] = value end
    end
    stored.delivery = delivery
    local encoded, encode_error = json.encode(stored)
    if not encoded or encode_error then return nil, "request is not encodable" end
    return encoded, nil
end

function M.encode_stored(spec: AttemptSpec): (string?, string?)
    return M.encode_stored_request(spec.request, spec.delivery)
end

-- Persisted JSON is a typed boundary. Decode the original admitted request
-- separately from the private delivery callers cannot supply, and verify the
-- row identity matches before returning the typed request.
function M.decode_stored(encoded: string, row: RowIdentity): (types.LaunchRequest?, string?)
    local decoded, err = json.decode(encoded)
    local stored = bounds.object(decoded)
    if err or not stored then return nil, "attempt request is unreadable" end
    local admitted: {[string]: unknown} = {}
    for key, value in pairs(stored) do
        if key ~= "delivery" then admitted[key] = value end
    end
    local request, request_error = request_protocol.decode(admitted)
    if not request then return nil, "attempt request: " .. tostring(request_error) end
    -- request_digest measures caller input for retry identity. The stored
    -- request contains owner-resolved resource grants, so it is not that input.
    if request.attempt_id ~= row.attempt_id or request.owner_id ~= row.owner_id or request.action_id ~= row.action_id then
        return nil, "attempt request identity differs from its row"
    end
    local delivery, delivery_error = configuration.decode_stored_delivery(stored.delivery)
    if not delivery then return nil, "attempt delivery: " .. tostring(delivery_error) end
    local retained: types.LaunchRequest = request
    retained.delivery = delivery
    return retained, nil
end

return M

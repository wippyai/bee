-- MIT. Placement values: launch requests, attempts and cleanup capability.
local driver_types = require("driver_types")
local preferences = require("preferences")
local composition = require("composition")
local writable_roots = require("writable_roots")
local descriptors = require("descriptors")
local driver_placement = require("driver_placement")
local configuration_types = require("configuration_types")
local placement_profiles = require("placement_profiles")
local permission = require("permission")
local credential_protocol = require("credential_protocol")
type Preferences = preferences.Value
type Capability = "direct_process" | "process_group" | "contained_tree"
-- Whether exit is learned independently of pipes or only after both end.
type ExitObservation = "independent" | "eof_gated"
type ExecutionState = "intended" | "starting" | "running" | "stopping" | "exited" | "start_failed" | "uncertain"
type CleanupState = "pending" | "complete" | "uncertain"
type Access = "read" | "write"
type Purpose = "project" | "output" | "cache" | "session"
type StopMode = "cooperative" | "forced"
type LoginNotice = {code: "LOGIN_REQUIRED", provider: string, command: string}
type PreparationProgress = {version: integer, profile_ref: string, detail: string}
-- An admitted fs.directory root, subpath, access and grant; folder is the
-- directory at record time.
type FolderIdentity = {path: string, dev: string?, ino: string?}
type Place = {name: string, root_ref: string, subpath: string, access: Access, folder: FolderIdentity?}
type ResourceGrant = {name: string, root_ref: string, subpath: string, access: Access, folder: FolderIdentity?, purpose: Purpose}
-- drain_ms: reading after an independent exit while descendants hold pipes,
-- recorded as output.drain_elapsed. retain_ms: unacknowledged output kept after
-- exit and EOF, else output.lost. hook_drain_ms: hook intake after exit.
type Timeouts = {stop_grace_ms: integer, drain_ms: integer, retain_ms: integer, hook_drain_ms: integer}
-- A driver-rendered config file, created in an attempt home or published in a
-- retained one.
type SecretField = {path: {string}, environment: string, prefix: string}
type JsonOperation = {kind: "default" | "insert" | "append" | "set", path: {string}}
type Composition = {kind: "copy", base_path: string} | {kind: "toml_insert", base_path: string, path: {string}, append_text: boolean?} | {kind: "json_patch" | "toml_patch", base_path: string, operations: {JsonOperation}}
type Configuration = {secret_fields: {SecretField}?, composition: Composition?, revision: string, path: string, content: string, digest: string, provider_ref: string}
type ConfigurationDelivery = {environment: {[string]: string}?,arguments: {string}, files: {Configuration}, git_writable_roots: writable_roots.Declaration?}
-- File version identity: device, inode and change times as decimal text.
type ExecutableIdentity = {dev: string, ino: string, size: integer, ctime_ns: string, mtime_ns: string}
-- The executable measurement the runner verifies before exec, by identity or
-- content.
type ExecutableMeasurement = {revision: string, kind: string, digest: string, identity: ExecutableIdentity?}
-- The gateway binding of a launch: tools, endpoint, credential destinations and
-- token environment name. The binding is resolved by attempt and epoch at
-- materialization.
type Gateway = {endpoint: string, tools: {string}, destination: string, hooks: {string}, hook_destination: string?}
-- Registry metadata supplies method targets; the host keeps authority.
type PlacementBinding = {binding_id: string, binding_digest: string, placement_kind: string, methods: {[string]: string}}
-- What the person's configuration may hold for this launch.
type ConfigurationRules = {policy_ref: string, policy: {[string]: unknown}, descriptor: descriptors.Descriptor?, placement: driver_placement.Placement, options: {[string]: unknown}}
-- The driver configuration call; placement adds its home and the attempt.
type ConfigurationCall = {target: string, request: configuration_types.Request, writable_roots: writable_roots.Declaration?}
-- How permission questions reach the person, as accepted at record time.
type Exchange = {
    transport: string?,
    answer_mode: string?,
    adapter: permission.Adapter,
    acceptance_ref: string,
    acceptance_digest: string,
    executable_revision: string,
    executable_kind: string,
    executable_digest: string,
    approver_policy: string,
    ttl_ms: integer,
}
type ProfileGrant = {name: string, root_ref: string, subpath: string, access: Access, folder: FolderIdentity?, workspace_id: string}
type Selection = {binding_ref: string, profile_id: string, policy_ref: string, placement_profile_ref: string?, preferences: Preferences?}
-- What one attempt runs and all later steps read; grants, credentials, binding
-- and window observer are looked up again.
type Spec = {
    workspace_id: string?,
    idempotency_key: string,
    owner_id: string,
    owner_incarnation: integer,
    action_id: string,
    attempt_id: string,
    binding_ref: string,
    profile_id: string,
    binding_digest: string,
    profile_digest: string,
    placement_binding: PlacementBinding,
    placement_profile: placement_profiles.Resolved?,
    -- The saved profile's grant the launch rests on.
    authority_grant_id: string?,
    launch: driver_types.Launch,
    executable: ExecutableMeasurement?,
    gateway: Gateway?,
    resources: {ResourceGrant},
    environment: {[string]: string},
    environment_refs: {[string]: string},
    secrets: {credential_protocol.Secret},
    session_ref: string?,
    account_ref: string?,
    resume_ref: string?,
    required_cleanup: Capability,
    required_exit_observation: ExitObservation,
    timeouts: Timeouts,
    options: WorkdirOptions?,
    rules: ConfigurationRules,
    -- Rendered into delivery at record time and discarded.
    configuration: ConfigurationCall?,
    -- What the carrying process works with.
    thread_id: string,
    parent_action_id: string?,
    previous_attempt_id: string?,
    origin_view: {view_id: string, instance_id: string}?,
    title: string,
    mode: string,
    protocol: string,
    brief: string,
    driver_id: string,
    driver_title: string,
    descriptor_ref: string?,
    normalize_target: string,
    -- The provider conversation continued.
    conversation: string?,
    selection: Selection,
    prepare_options: {[string]: unknown},
    profile_grants: {ProfileGrant},
    gateway_surface: {[string]: unknown}?,
    exchange: Exchange?,
    plan_digest: string,
    -- Recording fills the rendered configuration and whether sign-in is pending.
    delivery: ConfigurationDelivery?,
    notice: LoginNotice?,
}
type WorkdirOptions = {worktree: "dedicated"?}
type WorkdirPreparerSetupInput = {
    state: unknown,
    attempt_id: string,
    owner_id: string,
    workspace_id: string?,
    working_directory: string,
    write_roots: {string},
    options: WorkdirOptions?,
    argv: {string},
}
type WorkdirPreparerPlanOutput = {state: unknown}
type WorkdirPreparerSetupOutput = {
    handled_options: {string}?,
    working_directory: string?,
    extra_writable_roots: {string}?,
    state: unknown,
}
type WorkdirPreparerCleanupInput = {
    attempt_id: string,
    owner_id: string,
    state: unknown,
    exit: Exit?,
    execution_state: ExecutionState?,
}
type WorkdirPreparerCleanupOutput = {
    retained: boolean?,
    reason: string?,
}
type Exit = {code: integer?, signal: integer?}
-- Attempt evidence; execution and cleanup stay separate.
type Attempt = {
    attempt_id: string,
    action_id: string,
    owner_id: string,
    owner_incarnation: integer,
    request_digest: string,
    execution_state: ExecutionState,
    cleanup_state: CleanupState,
    capability: Capability,
    required_cleanup: Capability,
    exit_observation: ExitObservation,
    exit_source: string?,
    start_failure: string?,
    start_cancelled: boolean?,
    attachment_generation: integer,
    exit: Exit?,
    session_ref: string?,
    home_ref: string?,
    runner: string?,
    evidence_count: integer,
    created_at: string,
    updated_at: string,
}
type Evidence = {sequence: integer, at: string, kind: string, detail: string}
type EvidencePage = {attempt_id: string, evidence: {Evidence}, next_after: integer?}
-- A live observation, apart from recorded state.
type Liveness = {observed: boolean, alive: boolean?, at: string, detail: string}
type Status = {attempt: Attempt, liveness: Liveness}
local M = {}
M.MAX_COMPOSED_CONFIGURATION_BYTES = composition.MAX_BYTES
M.DEFAULT_STOP_GRACE_MS = 5000
M.LAUNCH_POLICY_TYPE = "bee.launch_policy"
M.CAPABILITIES = {"direct_process", "process_group", "contained_tree"}
M.EXIT_OBSERVATIONS = {"independent", "eof_gated"}
M.ACCESS = {"read", "write"}
-- Measured kinds: native image, script file or other.
M.EXECUTABLE_KINDS = {"elf", "script", "other"}
M.PURPOSES = {"project", "output", "cache", "session"}
M.STOP_MODES = {"cooperative", "forced"}
M.WORKDIR_PREPARER_CONTRACT = "bee.placement:workdir_preparer"
M.WORKDIR_PREPARER_BINDING_TYPE = "bee.placement.workdir_preparer"
-- Actions required of preparer callers: the runner holds setup, the service cleanup.
M.WORKDIR_PREPARER_SETUP = "bee.placement.workdir_preparer.setup"
M.WORKDIR_PREPARER_CLEANUP = "bee.placement.workdir_preparer.cleanup"
-- Group control covers the direct process; containment covers both.
function M.rank(capability: Capability): integer
    if capability == "contained_tree" then return 3 end
    if capability == "process_group" then return 2 end
    return 1
end
function M.satisfies(available: Capability, required: Capability): boolean
    return M.rank(available) >= M.rank(required)
end
-- Nothing the attempt started is known to run.
function M.ended(execution: unknown): boolean
    return execution == "exited" or execution == "start_failed"
end
-- The started process ended, though group members may run.
function M.agent_ended(execution: ExecutionState, exit_source: string?): boolean
    return execution == "exited" or (execution == "stopping" and exit_source ~= nil)
end
function M.observes(available: ExitObservation, required: ExitObservation): boolean
    return available == "independent" or required == "eof_gated"
end
return M

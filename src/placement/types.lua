-- MIT. Placement values: what a launch asks for, what an attempt is, and
-- what a runtime can promise about cleanup. Nothing here runs anything.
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
-- How a runtime lets the runner learn the exit: independently of the pipes,
-- or only once both streams end.
type ExitObservation = "independent" | "eof_gated"
type ExecutionState = "intended" | "starting" | "running" | "stopping" | "exited" | "start_failed" | "uncertain"
type CleanupState = "pending" | "complete" | "uncertain"
type Access = "read" | "write"
type Purpose = "project" | "output" | "cache" | "session"
type StopMode = "cooperative" | "forced"
type LoginNotice = {code: "LOGIN_REQUIRED", provider: string, command: string}
type PreparationProgress = {version: integer, profile_ref: string, detail: string}
-- One folder an attempt holds: an fs.directory root the host admits, a
-- subpath inside it, the access, and the grant written with the attempt.
-- folder is the directory it named when the attempt was recorded.
type FolderIdentity = {path: string, dev: string?, ino: string?}
type Place = {name: string, root_ref: string, subpath: string, access: Access, folder: FolderIdentity?}
type ResourceGrant = {name: string, root_ref: string, subpath: string, access: Access, folder: FolderIdentity?, purpose: Purpose}
-- drain_ms bounds how long a runner keeps reading after an independently
-- observed exit while descendants hold the pipes open; expiry closes the
-- streams and is recorded as output.drain_elapsed. retain_ms bounds how
-- long unacknowledged output is kept after the child exited and both
-- streams ended; expiry is recorded as output.lost. hook_drain_ms bounds how
-- long the carrier still takes hooks of an agent that ended.
type Timeouts = {stop_grace_ms: integer, drain_ms: integer, retain_ms: integer, hook_drain_ms: integer}
-- A generated configuration file for the private home: reviewed content
-- rendered by the driver at admission, created in an attempt home or atomically
-- published in a retained session home. Provider state has separate ownership.
type SecretField = {path: {string}, environment: string, prefix: string}
type JsonOperation = {kind: "default" | "insert" | "append" | "set", path: {string}}
type Composition = {kind: "copy", base_path: string} | {kind: "toml_insert", base_path: string, path: {string}, append_text: boolean?} | {kind: "json_patch" | "toml_patch", base_path: string, operations: {JsonOperation}}
type Configuration = {secret_fields: {SecretField}?, composition: Composition?, revision: string, path: string, content: string, digest: string, provider_ref: string}
type ConfigurationDelivery = {environment: {[string]: string}?,arguments: {string}, files: {Configuration}, git_writable_roots: writable_roots.Declaration?}
-- The file version a measurement was taken from, as the OS identifies it:
-- device, inode and change times as decimal text.
type ExecutableIdentity = {dev: string, ino: string, size: integer, ctime_ns: string, mtime_ns: string}
-- The plan's measurement of the launch executable, verified by the runner
-- immediately before exec: against the identity when the plan carries one,
-- otherwise by measuring the content again.
type ExecutableMeasurement = {revision: string, kind: string, digest: string, identity: ExecutableIdentity?}
-- The gateway binding a launch carries: the admitted tool set, the
-- host-approved endpoint and credential destinations, and the
-- environment destination the runner fills with the materialized token.
-- The binding itself is resolved by attempt and carrier epoch at
-- materialization; no token or binding id travels in the request.
type Gateway = {endpoint: string, tools: {string}, destination: string, hooks: {string}, hook_destination: string?}
-- The host-selected implementation of the placement contract. Registry
-- metadata supplies the method targets; authority remains with the host.
type PlacementBinding = {binding_id: string, binding_digest: string, placement_kind: string, methods: {[string]: string}}
-- What a person's own configuration file may hold for this launch: the
-- driver's declared options under the host policy and the selected values.
type ConfigurationRules = {policy_ref: string, policy: {[string]: unknown}, descriptor: descriptors.Descriptor?, placement: driver_placement.Placement, options: {[string]: unknown}}
-- The driver's configuration call: its target and every input the host chose.
-- Placement adds only its own home directory and the attempt.
type ConfigurationCall = {target: string, request: configuration_types.Request, writable_roots: writable_roots.Declaration?}
-- How this agent's permission questions reach the person, as accepted when
-- the attempt was recorded.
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
-- The names a launch selects its host choices by.
type Selection = {binding_ref: string, profile_id: string, policy_ref: string, placement_profile_ref: string?, preferences: Preferences?}
-- What one attempt runs, as its launch resolved it, and the only thing any
-- later step reads: only its grants, credential values, gateway binding
-- and the driver's window observer are looked up again.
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
    -- The saved profile's grant this launch rests on.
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
    -- Rendered into delivery when the attempt is recorded, and not kept.
    configuration: ConfigurationCall?,
    -- What the process that carries the agent works with.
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
    -- The provider conversation this attempt continues.
    conversation: string?,
    selection: Selection,
    prepare_options: {[string]: unknown},
    profile_grants: {ProfileGrant},
    gateway_surface: {[string]: unknown}?,
    exchange: Exchange?,
    plan_digest: string,
    -- What placement adds when it records the attempt: the rendered
    -- configuration, and whether the person has yet to sign in.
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
-- The projection of an attempt's evidence: execution and cleanup are
-- separate so a finished cleanup never hides how the process ended.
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
-- One live observation, separate from the recorded state.
type Liveness = {observed: boolean, alive: boolean?, at: string, detail: string}
-- private_home is derived by placement from its persisted, typed request for a
-- retained session. It carries the session's HOME choice across a continuation
-- without exposing either the host path or placement's private directory.
type Status = {attempt: Attempt, liveness: Liveness, private_home: boolean?}
local M = {}
M.MAX_COMPOSED_CONFIGURATION_BYTES = composition.MAX_BYTES
M.DEFAULT_STOP_GRACE_MS = 5000
M.LAUNCH_POLICY_TYPE = "bee.launch_policy"
M.CAPABILITIES = {"direct_process", "process_group", "contained_tree"}
M.EXIT_OBSERVATIONS = {"independent", "eof_gated"}
M.ACCESS = {"read", "write"}
-- What an executable measurement covers: a native image, a script file
-- without its interpreter, or bytes of no known form.
M.EXECUTABLE_KINDS = {"elf", "script", "other"}
M.PURPOSES = {"project", "output", "cache", "session"}
M.STOP_MODES = {"cooperative", "forced"}
M.WORKDIR_PREPARER_CONTRACT = "bee.placement:workdir_preparer"
M.WORKDIR_PREPARER_BINDING_TYPE = "bee.placement.workdir_preparer"
-- Actions a preparer method requires of its caller. Placement's runner holds
-- the setup action and its service holds the cleanup action.
M.WORKDIR_PREPARER_SETUP = "bee.placement.workdir_preparer.setup"
M.WORKDIR_PREPARER_CLEANUP = "bee.placement.workdir_preparer.cleanup"
-- Capability order: a runtime that controls a group also controls the
-- direct process; a contained tree covers both.
function M.rank(capability: Capability): integer
    if capability == "contained_tree" then return 3 end
    if capability == "process_group" then return 2 end
    return 1
end
function M.satisfies(available: Capability, required: Capability): boolean
    return M.rank(available) >= M.rank(required)
end
-- agent_ended is whether the process an attempt started ended, though others
-- it left in its group may still run.
function M.agent_ended(execution: ExecutionState, exit_source: string?): boolean
    return execution == "exited" or (execution == "stopping" and exit_source ~= nil)
end
function M.observes(available: ExitObservation, required: ExitObservation): boolean
    return available == "independent" or required == "eof_gated"
end
return M

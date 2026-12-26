local classify = require("classify")
local driver_types = require("driver_types")
local placement_types = require("placement_types")
local policy = require("policy")
local permission = require("permission")
local checkpoint = require("checkpoint")
local stream_json = require("stream_json")
local settle = require("settle")
local record_types = require("record_types")
local descriptors = require("descriptors")
local driver_placement = require("driver_placement")
local writable_roots = require("writable_roots")
local placement_profiles = require("placement_profiles")
local M = {}

type IO = {
    call: (string, unknown) -> (unknown, string?),
    send: (string, string, unknown) -> (),
    self_pid: () -> string,
    now_ms: () -> integer,
    key: () -> string,
    after: ((string) -> ())?,
}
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
type ProfileGrant = {workspace_id: string, name: string, subpath: string, access: "read" | "write", grant_ref: string}
-- The names a launch selects its host choices by.
type Selection = {binding_ref: string, profile_id: string, policy_ref: string, placement_profile_ref: string?, preferences: placement_types.Preferences?}
-- The host's choices for one selection, read once from one registry snapshot.
-- Every later step of a start takes them from here.
type Choice = {
    selection: Selection,
    binding: classify.Binding,
    profile: classify.Profile,
    policy: policy.Policy,
    policy_data: {[string]: unknown},
    descriptor: descriptors.Descriptor?,
    placement: driver_placement.Placement,
    placement_profile: placement_profiles.Resolved?,
    placement_binding: placement_types.PlacementBinding,
    exchange: Exchange?,
    provider: {[string]: unknown}?,
    hooks: {string},
    writable_roots: writable_roots.Declaration?,
}
type Request = {
    choice: Choice,
    profile_grants: {ProfileGrant}?,
    thread_id: string,
    action_id: string,
    attempt_id: string,
    owner_id: string,
    owner_incarnation: integer,
    brief: string,
    resources: {placement_types.ResourceGrant},
    environment: {[string]: string},
    session_ref: string?,
    account_ref: string?,
    resume_ref: string?,
    previous_attempt_id: string?,
    working_directory: string?,
    projections: {string}?,
    workspace_id: string?,
    parent_action_id: string?,
    origin_view: {view_id: string, instance_id: string}?,
    options: placement_types.WorkdirOptions?,
}

type Plan = {
    request: Request,
    binding: classify.Binding,
    profile: classify.Profile,
    launch: driver_types.Launch,
    policy: policy.Policy,
    placement_binding: placement_types.PlacementBinding,
    plan_digest: string,
    spec: placement_types.Spec,
    exit_codes_trustworthy: boolean,
    exchange_refusal: string?,
    prepare_target: string,
    resume_ref: string?,
    normalize_target: string,
    exchange: Exchange?,
    gateway: placement_types.Gateway?,
}
type OutputState = "open" | "complete" | "truncated" | "unobserved" | "incomplete"
type Session = {
    plan: Plan,
    turn_id: string,
    turn_open: boolean,
    epoch: integer,
    revision: integer,
    checkpoint: checkpoint.Checkpoint,
    decoder: stream_json.Decoder,
    normalizer: unknown,
    terminal: driver_types.Terminal?,
    stream_ended: boolean,
    exit: settle.Exit?,
    eof: {stdout: boolean, stderr: boolean},
    runner: string?,
    runner_ended: boolean?,
    attempt_started: boolean?,
    placement_state: placement_types.ExecutionState?,
    start_failure: string?,
    start_cancelled: boolean?,
    settled: settle.Settlement?,
    recovered: boolean,
    output: OutputState,
    pending_hint: {page_id: string, scanned_through: integer}?,
    placement_evidence: integer,
    stderr_sequence: integer,
    last_sequence: {stdout: integer, stderr: integer},
    held_from: integer?,
    dropping_stdout: boolean,
}
type Offer = {
    thread_id: string,
    action_id: string,
    record_id: string,
    inbox_sequence: integer,
    payload_digest: string,
    message_id: string,
    message_kind: "request" | "progress" | "reply" | "notification",
    sender_action_id: string,
    sender_thread_id: string,
    sender_node_id: string,
    content: record_types.Content,
    in_reply_to: record_types.Ref?,
    state: "offered" | "transport_accepted",
    dispatch: boolean,
    offer_count: integer,
}

function M.admitted_action(request: Request, binding_ref: string, binding_digest: string, budget_ref: string,
    grant_refs: {string}, input_text: string): record_types.Admitted
    local admitted: record_types.Admitted = {request_id = "launch:" .. request.attempt_id,
        principal_id = request.owner_id, binding_ref = binding_ref, binding_digest = binding_digest,
        grant_refs = grant_refs, budget_ref = budget_ref, input = {text = input_text}}
    if request.parent_action_id then admitted.parent_action_id = request.parent_action_id end
    return admitted
end
return M

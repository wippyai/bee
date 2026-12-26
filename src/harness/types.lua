local classify = require("classify")
local driver_types = require("driver_types")
local placement_types = require("placement_types")
local credential_protocol = require("credential_protocol")
local policy = require("policy")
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
type Exchange = placement_types.Exchange
type Selection = placement_types.Selection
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
-- What admission obtained for one start; planning freezes it into the spec.
type Request = {
    title: string,
    request_key: string,
    choice: Choice,
    profile_grants: {placement_types.ProfileGrant}?,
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
    secrets: {credential_protocol.Secret},
    workspace_id: string?,
    parent_action_id: string?,
    origin_view: {view_id: string, instance_id: string}?,
    options: placement_types.WorkdirOptions?,
}

type OutputState = "open" | "complete" | "truncated" | "unobserved" | "incomplete"
type Session = {
    spec: placement_types.Spec,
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

function M.admitted_action(spec: placement_types.Spec, input_text: string): record_types.Admitted
    local grant_refs: {string} = {}
    for index, grant in ipairs(spec.resources) do grant_refs[index] = grant.grant_ref end
    return {request_id = "launch:" .. spec.attempt_id, principal_id = spec.owner_id, binding_ref = spec.binding_ref, binding_digest = spec.binding_digest,
        grant_refs = grant_refs, budget_ref = spec.rules.policy_ref, input = {text = input_text}, parent_action_id = spec.parent_action_id}
end
return M

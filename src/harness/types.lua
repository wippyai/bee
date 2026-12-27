local classify = require("classify")
local placement_types = require("placement_types")
local credential_protocol = require("credential_protocol")
local policy = require("policy")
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
    pause: ((integer) -> ())?,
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
    -- What the session's previous attempt leaves to this one.
    resume: {attempt_id: string, conversation: string?, private_home: boolean}?,
    working_directory: string?,
    secrets: {credential_protocol.Secret},
    workspace_id: string?,
    parent_action_id: string?,
    origin_view: {view_id: string, instance_id: string}?,
    options: placement_types.WorkdirOptions?,
}

return M

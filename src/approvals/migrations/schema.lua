-- MIT. Fresh baseline schema for the approval owner store: authority
-- incarnation, requests with embedded immutable decisions, history, inbox
-- ledger, projection outbox, effects, events, closed origins, attention
-- cursor, and grants. TABLES lists them in drop order.
local grant_schema = require("grant_schema")
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE bee_approval_authority (
  owner_node TEXT PRIMARY KEY,
  incarnation INTEGER NOT NULL CHECK (incarnation > 0),
  established_at TEXT NOT NULL
)]],
    [[CREATE TABLE bee_approval_requests (
  approval_id TEXT PRIMARY KEY,
  owner_node TEXT NOT NULL,
  owner_incarnation INTEGER NOT NULL,
  workspace_id TEXT NOT NULL,
  requester_id TEXT NOT NULL,
  requester_key TEXT NOT NULL,
  request_digest TEXT NOT NULL,
  request_kind TEXT NOT NULL CHECK (request_kind IN ('permission', 'question')),
  policy TEXT NOT NULL,
  proposal_json TEXT NOT NULL CHECK (length(CAST(proposal_json AS BLOB)) <= 8192),
  proposal_digest TEXT NOT NULL,
  prompt_json TEXT NOT NULL,
  response_schema_json TEXT NOT NULL CHECK (length(CAST(response_schema_json AS BLOB)) <= 4096),
  thread_id TEXT,
  binding_json TEXT,
  revision INTEGER NOT NULL CHECK (revision > 0),
  state TEXT NOT NULL CHECK (state IN ('pending', 'decided', 'expired', 'withdrawn', 'superseded', 'invalidated')),
  decision TEXT CHECK (decision IN ('approved', 'denied')),
  decider_id TEXT,
  decided_at TEXT,
  response_json TEXT,
  decision_json TEXT CHECK (decision_json IS NULL OR length(CAST(decision_json AS BLOB)) <= 8192),
  validated_incarnation INTEGER,
  validated_by TEXT,
  validated_at TEXT,
  consumer_id TEXT,
  consumed_effect TEXT,
  consumed_at TEXT,
  expires_ms INTEGER NOT NULL,
  expires_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  effect_completed_at TEXT,
  effect_result_json TEXT,
  window_grant_id TEXT,
  allowed_by_grant TEXT,
  contract_version INTEGER NOT NULL CHECK (contract_version = 2),
  contract_json TEXT NOT NULL,
  reviewed_digest TEXT NOT NULL,
  effect_admission_ms INTEGER NOT NULL,
  requesting_session TEXT,
  CHECK ((state = 'decided') = (decision IS NOT NULL)),
  CHECK ((state = 'decided') = (decider_id IS NOT NULL)),
  CHECK ((state = 'decided') = (decided_at IS NOT NULL)),
  CHECK ((state = 'decided') = (decision_json IS NOT NULL)),
  UNIQUE (requester_id, requester_key)
)]],
    [[CREATE INDEX bee_approval_requests_pending ON bee_approval_requests (state, expires_ms)]],
    [[CREATE INDEX bee_approval_requests_workspace ON bee_approval_requests (workspace_id, state)]],
    [[CREATE INDEX bee_approval_requests_effects ON bee_approval_requests (state, decision, effect_completed_at, approval_id)]],
    [[CREATE TABLE bee_approval_history (
  approval_id TEXT NOT NULL REFERENCES bee_approval_requests(approval_id),
  revision INTEGER NOT NULL,
  state TEXT NOT NULL,
  decision TEXT,
  actor_id TEXT NOT NULL,
  reason TEXT NOT NULL,
  at TEXT NOT NULL,
  PRIMARY KEY (approval_id, revision)
)]],
    [[CREATE TABLE bee_approval_inbox (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  workspace_id TEXT NOT NULL,
  approval_id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  at TEXT NOT NULL
)]],
    [[CREATE INDEX bee_approval_inbox_workspace ON bee_approval_inbox (workspace_id, seq)]],
    [[CREATE TABLE bee_approval_outbox (
  event_id TEXT PRIMARY KEY,
  approval_id TEXT NOT NULL REFERENCES bee_approval_requests(approval_id),
  revision INTEGER NOT NULL,
  thread_id TEXT NOT NULL,
  kind TEXT NOT NULL CHECK (kind IN ('approval.request', 'approval.transition', 'message')),
  body_json TEXT NOT NULL CHECK (length(CAST(body_json AS BLOB)) <= 16384),
  context_json TEXT,
  attempts INTEGER NOT NULL DEFAULT 0,
  next_attempt_ms INTEGER NOT NULL,
  lease_owner TEXT,
  lease_until_ms INTEGER,
  acknowledged_at TEXT,
  exhausted_at TEXT,
  last_error TEXT,
  created_at TEXT NOT NULL
)]],
    [[CREATE INDEX bee_approval_outbox_due ON bee_approval_outbox (acknowledged_at, exhausted_at, next_attempt_ms)]],
    [[CREATE TABLE bee_approval_effects (
  approval_id TEXT PRIMARY KEY REFERENCES bee_approval_requests(approval_id),
  effect_id TEXT NOT NULL,
  destination TEXT,
  context_json TEXT NOT NULL,
  state TEXT NOT NULL CHECK (state IN ('waiting', 'authorized', 'reserved', 'admitted', 'started', 'succeeded', 'failed', 'canceled', 'uncertain')),
  revision INTEGER NOT NULL DEFAULT 1,
  consumer_id TEXT,
  owner_incarnation INTEGER,
  receipt_json TEXT,
  updated_at TEXT NOT NULL,
  UNIQUE (destination, effect_id)
)]],
    [[CREATE TABLE bee_approval_events (
  seq INTEGER PRIMARY KEY AUTOINCREMENT,
  event_id TEXT NOT NULL UNIQUE,
  approval_id TEXT NOT NULL REFERENCES bee_approval_requests(approval_id),
  revision INTEGER NOT NULL,
  kind TEXT NOT NULL,
  destination TEXT NOT NULL,
  body_json TEXT NOT NULL,
  acknowledged_at TEXT,
  settled_reason TEXT,
  created_at TEXT NOT NULL
)]],
    [[CREATE INDEX bee_approval_events_due ON bee_approval_events (destination, acknowledged_at, seq)]],
    [[CREATE TABLE bee_approval_closed_origins (
  requester_id TEXT NOT NULL,
  instance_id TEXT NOT NULL,
  closed_at TEXT NOT NULL,
  PRIMARY KEY (requester_id, instance_id)
)]],
    [[CREATE TABLE bee_approval_attention (
  id INTEGER PRIMARY KEY CHECK (id = 1),
  announced_seq INTEGER NOT NULL
)]],
    [[INSERT INTO bee_approval_attention (id, announced_seq) VALUES (1, 0)]],
}
for _, statement in ipairs(grant_schema.STATEMENTS) do
    STATEMENTS[#STATEMENTS + 1] = statement
end
STATEMENTS[#STATEMENTS + 1] = [[CREATE INDEX IF NOT EXISTS bee_approval_grants_request ON bee_approval_grants (approval_id)]]
STATEMENTS[#STATEMENTS + 1] = [[CREATE INDEX IF NOT EXISTS bee_approval_grants_requester ON bee_approval_grants (owner_node, workspace_id, requester_id, domain)]]
STATEMENTS[#STATEMENTS + 1] = [[CREATE TABLE bee_approval_grant_effects (
  grant_id TEXT NOT NULL REFERENCES bee_approval_grants(grant_id),
  destination TEXT NOT NULL,
  effect_id TEXT NOT NULL,
  context_json TEXT NOT NULL,
  PRIMARY KEY (grant_id, destination, effect_id)
)]]
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "bee_approval_grant_effects", "bee_approval_grant_uses", "bee_approval_grant_history", "bee_approval_grants",
    "bee_approval_attention", "bee_approval_closed_origins", "bee_approval_events", "bee_approval_effects",
    "bee_approval_outbox", "bee_approval_inbox", "bee_approval_history", "bee_approval_requests",
    "bee_approval_authority",
}
return M

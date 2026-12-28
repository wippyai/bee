-- MIT. Schema of the gateway store: the bindings that stand for admitted
-- attempts, the hashes of their credentials, their queued hooks and MCP
-- surfaces, the listener, the receipts of approved access, the external MCP
-- clients and the approved Hub changes the gateway carries out.
-- TABLES lists them in drop order.
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE "bee_gateway_bindings" (
  binding_id TEXT PRIMARY KEY,
  subject TEXT NOT NULL,
  action_id TEXT NOT NULL,
  attempt_id TEXT NOT NULL,
  placement_backed INTEGER NOT NULL CHECK (placement_backed IN (0, 1)),
  thread_id TEXT NOT NULL,
  owner_incarnation INTEGER NOT NULL CHECK (owner_incarnation > 0),
  carrier_epoch INTEGER NOT NULL CHECK (carrier_epoch >= 0),
  tools_json TEXT NOT NULL,
  epoch INTEGER NOT NULL CHECK (epoch >= 0),
  credential_generation INTEGER NOT NULL CHECK (credential_generation >= 0),
  expires_at TEXT,
  revoked_at TEXT,
  idempotency_key TEXT,
  request_digest TEXT,
  created_at TEXT NOT NULL,
  materialization_key_hash TEXT,
  materialization_expires_at TEXT,
  hooks_json TEXT NOT NULL DEFAULT '[]',
  sealed_at TEXT,
  policy_ref TEXT,
  workspace_id TEXT,
  origin_view_json TEXT,
  workspace_name TEXT,
  CHECK (placement_backed = 1 OR expires_at IS NOT NULL)
)]],
    [[CREATE UNIQUE INDEX bee_gateway_bindings_replay ON bee_gateway_bindings(subject, idempotency_key) WHERE idempotency_key IS NOT NULL]],
    [[CREATE INDEX bee_gateway_bindings_attempt ON bee_gateway_bindings(attempt_id, carrier_epoch)]],
    [[CREATE INDEX bee_gateway_bindings_workspace_live ON bee_gateway_bindings(workspace_id, created_at) WHERE revoked_at IS NULL AND workspace_id IS NOT NULL]],
    [[CREATE INDEX bee_gateway_bindings_workspace_name ON bee_gateway_bindings(workspace_id, workspace_name) WHERE revoked_at IS NULL AND workspace_id IS NOT NULL]],
    [[CREATE TABLE "bee_gateway_credentials" (
  credential_id TEXT PRIMARY KEY,
  binding_id TEXT NOT NULL REFERENCES bee_gateway_bindings(binding_id),
  generation INTEGER NOT NULL CHECK (generation > 0),
  kind TEXT NOT NULL CHECK (kind IN ('tool', 'hook')),
  token_hash TEXT NOT NULL UNIQUE,
  runner TEXT NOT NULL,
  materialized_at TEXT NOT NULL,
  revoked_at TEXT,
  presented_count INTEGER NOT NULL DEFAULT 0,
  last_presented_at TEXT,
  UNIQUE (binding_id, generation, kind)
)]],
    [[CREATE TABLE "bee_gateway_hooks" (
  event_id TEXT PRIMARY KEY,
  binding_id TEXT NOT NULL REFERENCES bee_gateway_bindings(binding_id),
  attempt_id TEXT NOT NULL,
  action_id TEXT NOT NULL,
  carrier_epoch INTEGER NOT NULL,
  event TEXT NOT NULL,
  occurrence TEXT NOT NULL,
  ambiguous INTEGER NOT NULL CHECK (ambiguous IN (0, 1)),
  digest TEXT NOT NULL,
  fields_json TEXT NOT NULL,
  provenance TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('queued', 'committed', 'rejected')),
  claimed_epoch INTEGER NOT NULL DEFAULT 0,
  claimed_at TEXT,
  rejected_reason TEXT,
  sequence INTEGER NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
)]],
    [[CREATE INDEX bee_gateway_hooks_occurrence ON bee_gateway_hooks(binding_id, event, occurrence)]],
    [[CREATE INDEX bee_gateway_hooks_status ON bee_gateway_hooks(binding_id, status, sequence)]],
    [[CREATE TABLE "bee_gateway_surfaces" (
  binding_id TEXT PRIMARY KEY REFERENCES bee_gateway_bindings(binding_id),
  surface_json TEXT NOT NULL CHECK(length(CAST(surface_json AS BLOB)) BETWEEN 1 AND 131072),
  active_json TEXT NOT NULL CHECK(length(CAST(active_json AS BLOB)) BETWEEN 1 AND 8192),
  context_json TEXT NOT NULL CHECK(length(CAST(context_json AS BLOB)) BETWEEN 1 AND 16384),
  revision INTEGER NOT NULL CHECK(revision BETWEEN 1 AND 9007199254740991)
)]],
    [[CREATE TABLE bee_gateway_listener (
  singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
  epoch INTEGER NOT NULL CHECK (epoch >= 0),
  address TEXT NOT NULL,
  drained INTEGER NOT NULL CHECK (drained IN (0, 1)),
  opened_at TEXT NOT NULL,
  drain_deadline_at TEXT,
  secret TEXT NOT NULL DEFAULT '',
  native_key TEXT
)]],
    [[CREATE TABLE "bee_gateway_access_receipts" (
  binding_id TEXT NOT NULL REFERENCES bee_gateway_bindings(binding_id),
  approval_id TEXT NOT NULL,
  proposal_digest TEXT NOT NULL CHECK(length(proposal_digest) = 64),
  traits_json TEXT NOT NULL CHECK(length(CAST(traits_json AS BLOB)) BETWEEN 1 AND 8192),
  grant_id TEXT REFERENCES bee_approval_grants(grant_id),
  PRIMARY KEY(binding_id, approval_id)
)]],
    [[CREATE TABLE bee_gateway_external_clients (
  client_id TEXT PRIMARY KEY,
  name TEXT NOT NULL CHECK(length(CAST(name AS BLOB)) BETWEEN 1 AND 80),
  workspace_id TEXT NOT NULL,
  caller TEXT NOT NULL,
  binding_id TEXT NOT NULL UNIQUE REFERENCES bee_gateway_bindings(binding_id),
  approval_id TEXT,
  issued INTEGER NOT NULL DEFAULT 0 CHECK(issued IN (0, 1)),
  created_at TEXT NOT NULL
)]],
    [[CREATE INDEX bee_gateway_external_workspace ON bee_gateway_external_clients(workspace_id, created_at)]],
    [[CREATE TABLE bee_gateway_hub_changes (approval_id TEXT PRIMARY KEY, binding_id TEXT NOT NULL, kind TEXT NOT NULL CHECK (kind IN ('installation', 'publication')))]],
}
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "bee_gateway_access_receipts",
    "bee_gateway_credentials",
    "bee_gateway_external_clients",
    "bee_gateway_hooks",
    "bee_gateway_surfaces",
    "bee_gateway_hub_changes",
    "bee_gateway_listener",
    "bee_gateway_bindings",
}
return M

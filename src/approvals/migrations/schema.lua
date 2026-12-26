-- MIT. Schema of the approval owner store: requests with their embedded
-- immutable decisions, grants and their uses. seq orders every change of a
-- request; announced_seq is the last of them this node was told of, and
-- notice_revision the change its asking session has yet to hear.
-- TABLES lists them in drop order.
local grant_schema = require("grant_schema")
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE bee_approval_requests (
  approval_id TEXT PRIMARY KEY,
  owner_node TEXT NOT NULL,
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
  expires_ms INTEGER NOT NULL,
  expires_at TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  effect_state TEXT CHECK (effect_state IN ('succeeded', 'failed', 'canceled')),
  effect_completed_at TEXT,
  effect_result_json TEXT,
  notice_revision INTEGER,
  window_grant_id TEXT,
  allowed_by_grant TEXT,
  contract_version INTEGER NOT NULL CHECK (contract_version = 2),
  contract_json TEXT NOT NULL,
  reviewed_digest TEXT NOT NULL,
  requesting_session TEXT,
  seq INTEGER NOT NULL UNIQUE,
  announced_seq INTEGER NOT NULL DEFAULT 0,
  CHECK ((effect_state IS NULL) = (effect_result_json IS NULL)),
  CHECK ((state = 'decided') = (decision IS NOT NULL)),
  CHECK ((state = 'decided') = (decider_id IS NOT NULL)),
  CHECK ((state = 'decided') = (decided_at IS NOT NULL)),
  CHECK ((state = 'decided') = (decision_json IS NOT NULL)),
  UNIQUE (requester_id, requester_key)
)]],
    [[CREATE INDEX bee_approval_requests_pending ON bee_approval_requests (state, expires_ms)]],
    [[CREATE INDEX bee_approval_requests_workspace ON bee_approval_requests (workspace_id, state)]],
    [[CREATE INDEX bee_approval_requests_changes ON bee_approval_requests (workspace_id, seq)]],
    [[CREATE INDEX bee_approval_requests_notices ON bee_approval_requests (notice_revision) WHERE notice_revision IS NOT NULL]],
    [[CREATE INDEX bee_approval_requests_unannounced ON bee_approval_requests (seq) WHERE announced_seq < seq]],
}
for _, statement in ipairs(grant_schema.STATEMENTS) do
    STATEMENTS[#STATEMENTS + 1] = statement
end
STATEMENTS[#STATEMENTS + 1] = [[CREATE INDEX IF NOT EXISTS bee_approval_grants_request ON bee_approval_grants (approval_id)]]
STATEMENTS[#STATEMENTS + 1] = [[CREATE INDEX IF NOT EXISTS bee_approval_grants_requester ON bee_approval_grants (owner_node, workspace_id, requester_id, domain)]]
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "bee_approval_grant_uses", "bee_approval_grants",
    "bee_approval_requests",
}
return M

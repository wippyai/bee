local M = {}
M.STATEMENTS = {
    [[CREATE TABLE IF NOT EXISTS bee_approval_grants (grant_id TEXT PRIMARY KEY, approval_id TEXT, decision_id TEXT, subject_json TEXT NOT NULL, scope_json TEXT NOT NULL, terms_json TEXT NOT NULL, state TEXT NOT NULL CHECK(state IN ('active','revoked','expired','exhausted')), revision INTEGER NOT NULL, used INTEGER NOT NULL DEFAULT 0, until_ms INTEGER, max_uses INTEGER, created_at TEXT NOT NULL, domain TEXT NOT NULL, owner_node TEXT NOT NULL, workspace_id TEXT NOT NULL, requester_id TEXT NOT NULL, granted_by TEXT NOT NULL, granted_definition TEXT, provenance_json TEXT NOT NULL, metadata_json TEXT NOT NULL, revoked_at TEXT, revoked_by TEXT, revoked_definition TEXT)]],
    [[CREATE INDEX IF NOT EXISTS bee_approval_grants_scope ON bee_approval_grants(owner_node,workspace_id,domain,grant_id)]],
    [[CREATE TABLE IF NOT EXISTS bee_approval_grant_uses (grant_id TEXT NOT NULL REFERENCES bee_approval_grants(grant_id) ON DELETE CASCADE, effect_key TEXT NOT NULL, request_digest TEXT NOT NULL, actor_id TEXT NOT NULL, at TEXT NOT NULL, PRIMARY KEY(grant_id,effect_key))]],
}
return M

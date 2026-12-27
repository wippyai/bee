-- MIT. Schema of the governance store: immutable artifacts,
-- generation-fenced installs and their slot locks, durable dedicated
-- application databases, caller-owned overlay staging, and the body each
-- application migration ran with, which outlives the installation as the
-- application's database does.
-- TABLES lists them in drop order.
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE gov_artifact (
  digest TEXT PRIMARY KEY,
  bytes BLOB NOT NULL,
  title TEXT NOT NULL,
  origin TEXT NOT NULL,
  created_at INTEGER NOT NULL DEFAULT 0
)]],
    [[CREATE TABLE gov_install (
  workspace TEXT NOT NULL,
  slot TEXT NOT NULL,
  generation INTEGER NOT NULL DEFAULT 0,
  wanted_digest TEXT NULL,
  approval_id TEXT NULL,
  approved INTEGER NOT NULL DEFAULT 0,
  review TEXT NULL,
  applied_digest TEXT NULL,
  applied_review TEXT NULL,
  previous_digest TEXT NULL,
  previous_review TEXT NULL,
  problem TEXT NULL,
  follow INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (workspace, slot)
)]],
    [[CREATE INDEX idx_gov_install_approval ON gov_install(approval_id) WHERE approval_id IS NOT NULL]],
    [[CREATE TABLE gov_slot_lock (
  workspace TEXT NOT NULL,
  slot TEXT NOT NULL,
  fence INTEGER NOT NULL DEFAULT 0,
  holder TEXT NULL,
  operation TEXT NULL,
  expires_at INTEGER NOT NULL DEFAULT 0,
  effect_active INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (workspace, slot)
)]],
    [[CREATE TABLE gov_database (
  workspace TEXT NOT NULL,
  slot TEXT NOT NULL,
  name TEXT NOT NULL,
  id TEXT NOT NULL,
  path TEXT NOT NULL,
  PRIMARY KEY (workspace, slot, name)
)]],
    [[CREATE TABLE gov_staging_overlays (
  workspace_id TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  overlay_id TEXT NOT NULL,
  revision INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (workspace_id, owner_id, overlay_id)
)]],
    [[CREATE TABLE gov_staging_files (
  workspace_id TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  overlay_id TEXT NOT NULL,
  path TEXT NOT NULL,
  content_base64 TEXT NOT NULL,
  digest TEXT NOT NULL,
  size_bytes INTEGER NOT NULL,
  PRIMARY KEY (workspace_id, owner_id, overlay_id, path)
)]],
    [[CREATE TABLE gov_staging_snapshots (
  workspace_id TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  overlay_id TEXT NOT NULL,
  revision INTEGER NOT NULL,
  digest TEXT NOT NULL,
  artifact_bytes BLOB NOT NULL,
  created_at INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (workspace_id, owner_id, overlay_id, digest)
)]],
    [[CREATE TABLE gov_staging_idempotency (
  workspace_id TEXT NOT NULL,
  owner_id TEXT NOT NULL,
  overlay_id TEXT NOT NULL,
  key TEXT NOT NULL,
  operation TEXT NOT NULL,
  result_json TEXT NOT NULL,
  PRIMARY KEY (workspace_id, owner_id, overlay_id, key)
)]],
    [[CREATE TABLE gov_applied_migration (
  workspace TEXT NOT NULL,
  slot TEXT NOT NULL,
  id TEXT NOT NULL,
  checksum TEXT NOT NULL,
  PRIMARY KEY (workspace, slot, id)
)]],
}
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "gov_applied_migration",
    "gov_artifact",
    "gov_install",
    "gov_slot_lock",
    "gov_database",
    "gov_staging_overlays",
    "gov_staging_files",
    "gov_staging_snapshots",
    "gov_staging_idempotency",
}
return M

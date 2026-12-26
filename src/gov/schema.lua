-- SPDX-License-Identifier: MIT
-- Single governance schema: immutable artifacts, generation-fenced installs,
-- durable dedicated app databases, and caller-owned overlay staging.
local mig = require("migration")

local M = {}

M.TABLES = {
    "gov_artifact",
    "gov_install",
    "gov_slot_lock",
    "gov_database",
    "gov_staging_overlays",
    "gov_staging_files",
    "gov_staging_snapshots",
    "gov_staging_idempotency",
}

local function define()
    return mig.define(function()
        migration("gov_schema", function()
            database("sqlite", function()
                up(function(db)
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_artifact (
    digest TEXT PRIMARY KEY,
    bytes BLOB NOT NULL,
    title TEXT NOT NULL,
    origin TEXT NOT NULL,
    created_at INTEGER NOT NULL DEFAULT 0
)]])
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_install (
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
)]])
                    db:execute("CREATE INDEX IF NOT EXISTS idx_gov_install_approval ON gov_install(approval_id) WHERE approval_id IS NOT NULL")
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_slot_lock (
    workspace TEXT NOT NULL,
    slot TEXT NOT NULL,
    fence INTEGER NOT NULL DEFAULT 0,
    holder TEXT NULL,
    operation TEXT NULL,
    expires_at INTEGER NOT NULL DEFAULT 0,
    effect_active INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (workspace, slot)
)]])
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_database (
    workspace TEXT NOT NULL,
    slot TEXT NOT NULL,
    name TEXT NOT NULL,
    id TEXT NOT NULL,
    path TEXT NOT NULL,
    PRIMARY KEY (workspace, slot, name)
)]])
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_staging_overlays (
    workspace_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    overlay_id TEXT NOT NULL,
    revision INTEGER NOT NULL DEFAULT 0,
    updated_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (workspace_id, owner_id, overlay_id)
)]])
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_staging_files (
    workspace_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    overlay_id TEXT NOT NULL,
    path TEXT NOT NULL,
    content_base64 TEXT NOT NULL,
    digest TEXT NOT NULL,
    size_bytes INTEGER NOT NULL,
    PRIMARY KEY (workspace_id, owner_id, overlay_id, path)
)]])
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_staging_snapshots (
    workspace_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    overlay_id TEXT NOT NULL,
    revision INTEGER NOT NULL,
    digest TEXT NOT NULL,
    artifact_bytes BLOB NOT NULL,
    created_at INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (workspace_id, owner_id, overlay_id, digest)
)]])
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_staging_idempotency (
    workspace_id TEXT NOT NULL,
    owner_id TEXT NOT NULL,
    overlay_id TEXT NOT NULL,
    key TEXT NOT NULL,
    operation TEXT NOT NULL,
    result_json TEXT NOT NULL,
    PRIMARY KEY (workspace_id, owner_id, overlay_id, key)
)]])
                end)
                down(function(db)
                    for index = #M.TABLES, 1, -1 do
                        db:execute("DROP TABLE IF EXISTS " .. M.TABLES[index])
                    end
                end)
            end)
        end)
    end)
end

M.run = define()
return M

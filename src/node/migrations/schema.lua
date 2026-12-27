-- MIT. Schema of the node store: the workspaces and their folder names, the
-- desktops and app instances a node restores when it starts, node settings
-- and application test runs. A desktop or instance an agent asked for names
-- its opener and the key of the request.
-- TABLES lists them in drop order.
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE bee_node_workspaces (
  id TEXT PRIMARY KEY,
  path TEXT NOT NULL UNIQUE,
  label TEXT NOT NULL,
  created_at TEXT NOT NULL
)]],
    [[CREATE TABLE bee_node_settings (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
)]],
    [[CREATE TABLE bee_node_desktops (
  id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL REFERENCES bee_node_workspaces(id) ON DELETE CASCADE,
  title TEXT NOT NULL,
  created_at TEXT NOT NULL,
  opener TEXT,
  request TEXT
)]],
    [[CREATE UNIQUE INDEX bee_node_desktops_request ON bee_node_desktops (opener, request) WHERE request IS NOT NULL]],
    [[CREATE TABLE bee_node_instances (
  id TEXT PRIMARY KEY,
  desktop_id TEXT NOT NULL REFERENCES bee_node_desktops(id) ON DELETE CASCADE,
  app TEXT NOT NULL,
  args TEXT NOT NULL,
  created_at TEXT NOT NULL,
  workspace_id TEXT REFERENCES bee_node_workspaces(id) ON DELETE CASCADE,
  opener TEXT,
  request TEXT
)]],
    [[CREATE TABLE bee_node_test_runs (
  run_id TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL,
  actor_id TEXT NOT NULL,
  overlay TEXT NOT NULL,
  application TEXT NOT NULL,
  plan_json TEXT NOT NULL,
  state TEXT NOT NULL,
  result_json TEXT,
  created_ms INTEGER NOT NULL
)]],
    [[CREATE TABLE bee_node_folders (
  workspace_id TEXT NOT NULL,
  name TEXT NOT NULL,
  root_ref TEXT NOT NULL,
  subpath TEXT NOT NULL,
  access TEXT NOT NULL CHECK (access IN ('read', 'write')),
  PRIMARY KEY (workspace_id, name)
)]],
}
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "bee_node_folders",
    "bee_node_test_runs",
    "bee_node_instances",
    "bee_node_desktops",
    "bee_node_settings",
    "bee_node_workspaces",
}
return M

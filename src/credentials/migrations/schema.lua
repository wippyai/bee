-- MIT. Credential store schema: named sources, entered values sealed by the node
-- key and admitted config files; secrets are stored sealed. TABLES lists them in
-- drop order.
local M = {}
local STATEMENTS: {string} = {
    [[CREATE TABLE bee_secret_sources (
  workspace_id TEXT NOT NULL,
  name TEXT NOT NULL,
  revision INTEGER NOT NULL CHECK (revision > 0),
  provider TEXT NOT NULL,
  form TEXT NOT NULL CHECK (form IN ('environment', 'file')),
  source_ref TEXT NOT NULL,
  destination TEXT NOT NULL,
  optional INTEGER NOT NULL CHECK (optional IN (0, 1)),
  digest TEXT NOT NULL,
  PRIMARY KEY (workspace_id, name)
)]],
    [[CREATE TABLE bee_secret_values (workspace_id TEXT NOT NULL, source_ref TEXT NOT NULL, ciphertext TEXT NOT NULL, PRIMARY KEY (workspace_id, source_ref))]],
    [[CREATE TABLE bee_configuration_admissions (
  workspace_id TEXT NOT NULL, provider TEXT NOT NULL, base_path TEXT NOT NULL,
  source_path TEXT NOT NULL, digest TEXT NOT NULL, approval_id TEXT NOT NULL,
  PRIMARY KEY (workspace_id, provider, base_path))]],
}
M.STATEMENTS = STATEMENTS
M.TABLES = {
    "bee_configuration_admissions",
    "bee_secret_values",
    "bee_secret_sources",
}
return M

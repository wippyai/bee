-- MIT. bee_attempts, where one row is one execution, with the files kept in a
-- retained session home and the folder trust an attempt was given. What an
-- earlier schema stored is dropped with it.
local RETIRED = {"bee_placement_trust", "bee_placement_session_files", "bee_placement_runner_authorities",
    "bee_placement_preparer_states", "bee_placement_evidence", "bee_placement_attempts"}
local STATEMENTS = {
    [[CREATE TABLE bee_attempts (
  attempt_id TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  owner_incarnation INTEGER NOT NULL CHECK (owner_incarnation > 0),
  action_id TEXT NOT NULL,
  session_ref TEXT,
  request_key TEXT NOT NULL,
  request_digest TEXT NOT NULL,
  spec_json TEXT NOT NULL,
  placement_kind TEXT NOT NULL CHECK (placement_kind IN ('native', 'docker')),
  host_json TEXT CHECK ((placement_kind = 'docker') = (host_json IS NOT NULL)),
  identity_json TEXT,
  execution_state TEXT NOT NULL DEFAULT 'intended' CHECK (execution_state IN ('intended', 'starting', 'running', 'stopping', 'exited', 'start_failed', 'uncertain')),
  spawn TEXT NOT NULL DEFAULT 'none' CHECK (spawn IN ('none', 'intended', 'seen')),
  stop_requested INTEGER NOT NULL DEFAULT 0 CHECK (stop_requested IN (0, 1)),
  start_failure TEXT CHECK (execution_state != 'start_failed' OR start_failure IS NOT NULL),
  exit_source TEXT CHECK (exit_source IN ('runner', 'reconcile', 'terminal', 'person')),
  exit_code INTEGER,
  exit_signal INTEGER,
  cleanup_state TEXT NOT NULL DEFAULT 'pending' CHECK (cleanup_state IN ('pending', 'complete', 'uncertain')),
  cleanup_requested INTEGER NOT NULL DEFAULT 0 CHECK (cleanup_requested IN (0, 1)),
  cleanup_error TEXT,
  capability TEXT NOT NULL CHECK (capability IN ('direct_process', 'process_group', 'contained_tree')),
  required_cleanup TEXT NOT NULL CHECK (required_cleanup IN ('direct_process', 'process_group', 'contained_tree')),
  exit_observation TEXT NOT NULL CHECK (exit_observation IN ('independent', 'eof_gated')),
  attachment_generation INTEGER NOT NULL DEFAULT 0 CHECK (attachment_generation >= 0),
  recipient TEXT,
  supervisor_pid TEXT,
  runner_pid TEXT,
  control_token TEXT NOT NULL UNIQUE,
  is_window INTEGER NOT NULL DEFAULT 0 CHECK (is_window IN (0, 1)),
  exit_reported INTEGER NOT NULL DEFAULT 0 CHECK (exit_reported IN (0, 1)),
  home_key TEXT,
  pid INTEGER,
  pgid INTEGER,
  boot_id TEXT,
  prepared_json TEXT NOT NULL DEFAULT '[]',
  log_json TEXT NOT NULL DEFAULT '[]',
  evidence_count INTEGER NOT NULL DEFAULT 1 CHECK (evidence_count >= 0),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE (owner_id, request_key)
)]],
    [[CREATE INDEX bee_attempts_session ON bee_attempts (owner_id, session_ref)]],
    [[CREATE INDEX bee_attempts_state ON bee_attempts (execution_state, cleanup_state)]],
    [[CREATE TABLE bee_placement_session_files (
  owner_id TEXT NOT NULL,
  session_ref TEXT NOT NULL,
  path TEXT NOT NULL,
  digest TEXT NOT NULL CHECK (length(digest) = 64),
  created_at TEXT NOT NULL,
  PRIMARY KEY (owner_id, session_ref, path)
)]],
    [[CREATE TABLE bee_placement_trust (
  attempt_id TEXT PRIMARY KEY REFERENCES bee_attempts (attempt_id),
  grant_id TEXT NOT NULL,
  parent_grant_id TEXT,
  home_path TEXT NOT NULL UNIQUE,
  mapping_json TEXT NOT NULL
)]],
    [[CREATE INDEX bee_placement_trust_grant ON bee_placement_trust (grant_id)]],
    [[CREATE INDEX bee_placement_trust_parent ON bee_placement_trust (parent_grant_id)]],
}
return require("migration").define(function()
    migration("Record one attempt as one row", function()
        database("sqlite", function()
            up(function(db)
                for _, name in ipairs(RETIRED) do assert(db:execute("DROP TABLE IF EXISTS " .. name)) end
                for _, statement in ipairs(STATEMENTS) do assert(db:execute(statement)) end
            end)
            down(function(db)
                for _, name in ipairs({"bee_placement_trust", "bee_placement_session_files", "bee_attempts"}) do
                    assert(db:execute("DROP TABLE IF EXISTS " .. name))
                end
            end)
        end)
    end)
end)

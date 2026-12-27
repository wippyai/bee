-- MIT. bee_attempts, where one row is the state of one execution; its large
-- texts, kept apart so that a change of state stays small; the files kept in
-- a retained session home, and measurements of host executables.
local STATEMENTS = {
    [[CREATE TABLE bee_attempts (
  attempt_id TEXT PRIMARY KEY,
  owner_id TEXT NOT NULL,
  owner_incarnation INTEGER NOT NULL CHECK (owner_incarnation > 0),
  thread_id TEXT NOT NULL,
  action_id TEXT NOT NULL,
  prepared_record_id TEXT NOT NULL UNIQUE REFERENCES bee_thread_records(record_id),
  started_record_id TEXT UNIQUE REFERENCES bee_thread_records(record_id),
  session_ref TEXT,
  request_key TEXT NOT NULL,
  request_digest TEXT NOT NULL,
  placement_kind TEXT NOT NULL CHECK (placement_kind IN ('native', 'docker')),
  identity_json TEXT,
  execution_state TEXT NOT NULL DEFAULT 'intended' CHECK (execution_state IN ('intended', 'starting', 'running', 'stopping', 'exited', 'start_failed', 'uncertain')),
  spawn TEXT NOT NULL DEFAULT 'none' CHECK (spawn IN ('none', 'intended', 'seen')),
  stop_reason TEXT,
  stop_mode TEXT CHECK (stop_mode IN ('cooperative', 'forced')),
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
  carrier_epoch INTEGER NOT NULL DEFAULT 0 CHECK (carrier_epoch >= 0),
  attachment_generation INTEGER NOT NULL DEFAULT 0 CHECK (attachment_generation >= 0),
  recipient TEXT,
  runner_pid TEXT,
  control_token TEXT NOT NULL UNIQUE,
  is_window INTEGER NOT NULL DEFAULT 0 CHECK (is_window IN (0, 1)),
  exit_reported INTEGER NOT NULL DEFAULT 0 CHECK (exit_reported IN (0, 1)),
  home_key TEXT,
  conversation TEXT,
  conversation_conflict INTEGER NOT NULL DEFAULT 0 CHECK (conversation_conflict IN (0, 1)),
  pid INTEGER,
  pgid INTEGER,
  boot_id TEXT,
  starter_pid TEXT,
  trust_json TEXT,
  prepared_json TEXT NOT NULL DEFAULT '[]',
  evidence_count INTEGER NOT NULL DEFAULT 1 CHECK (evidence_count >= 0),
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE (owner_id, request_key),
  UNIQUE (thread_id, action_id, attempt_id),
  FOREIGN KEY (thread_id, action_id) REFERENCES bee_thread_actions(thread_id, action_id)
)]],
    [[CREATE TABLE bee_attempt_texts (
  attempt_id TEXT NOT NULL REFERENCES bee_attempts(attempt_id) ON DELETE CASCADE,
  part TEXT NOT NULL CHECK (part IN ('spec', 'host', 'checkpoint', 'log')),
  body TEXT NOT NULL CHECK (part <> 'checkpoint' OR length(CAST(body AS BLOB)) <= 65536),
  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
  PRIMARY KEY (attempt_id, part)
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
    [[CREATE TABLE bee_placement_executable_measurements (
  key_digest TEXT PRIMARY KEY,
  path TEXT NOT NULL,
  dev TEXT,
  ino TEXT,
  size INTEGER NOT NULL CHECK (size >= 0),
  ctime_ns TEXT,
  mtime_ns TEXT NOT NULL,
  measurement TEXT NOT NULL CHECK (length(CAST(measurement AS BLOB)) <= 524288),
  measured_at TEXT NOT NULL
)]],
}
return require("migration").define(function()
    migration("Create the placement schema", function()
        database("sqlite", function()
            up(function(db)
                for _, statement in ipairs(STATEMENTS) do assert(db:execute(statement)) end
            end)
            down(function(db)
                for _, name in ipairs({"bee_placement_executable_measurements", "bee_placement_session_files", "bee_attempt_texts", "bee_attempts"}) do
                    assert(db:execute("DROP TABLE IF EXISTS " .. name))
                end
            end)
        end)
    end)
end)

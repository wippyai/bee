-- SPDX-License-Identifier: MIT
return {
    TABLES = {"bee_diagnostics", "bee_diagnostics_seen"},
    STATEMENTS = {
        [[CREATE TABLE bee_diagnostics (
            seq INTEGER PRIMARY KEY AUTOINCREMENT,
            subject_kind TEXT NOT NULL CHECK (subject_kind IN ('attempt', 'service', 'app')),
            subject_id TEXT NOT NULL,
            stage TEXT NOT NULL,
            label TEXT NOT NULL,
            reason TEXT NOT NULL,
            recorded_at INTEGER NOT NULL,
            cause TEXT NOT NULL,
            truncated INTEGER NOT NULL CHECK (truncated IN (0, 1))
        )]],
        "CREATE INDEX bee_diagnostics_subject ON bee_diagnostics (subject_kind, subject_id, seq)",
        "CREATE TABLE bee_diagnostics_seen (id INTEGER PRIMARY KEY CHECK (id = 1), seq INTEGER NOT NULL)",
    },
}

-- SPDX-License-Identifier: MIT
-- The raw causes of failures, kept on the node for the person: a ring of the
-- newest entries, each bounded in bytes, keyed by the subject that failed.
-- label and reason are lines Bee writes to name what failed and how; cause is
-- the raw text.
local sql = require("sql")
local time = require("time")
local utf8_text = require("utf8_text")
local transaction = require("transaction")
local bounds = require("bounds")
local M = {}
M.RESOURCE = "bee:diagnostics_db"
M.FILES = "bee:diagnostics_files"
local SCHEMA = {
    [[CREATE TABLE IF NOT EXISTS bee_diagnostics (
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
    "CREATE INDEX IF NOT EXISTS bee_diagnostics_subject ON bee_diagnostics (subject_kind, subject_id, seq)",
    "CREATE TABLE IF NOT EXISTS bee_diagnostics_seen (id INTEGER PRIMARY KEY CHECK (id = 1), seq INTEGER NOT NULL)",
}
M.MAX_ENTRIES = 256
M.MAX_CAUSE_BYTES = 4096
M.MAX_LINE_BYTES = 160
-- recorded_at is in milliseconds since the Unix epoch.
type Entry = {kind: string, id: string, stage: string, label: string, reason: string, recorded_at: integer, cause: string,
    truncated: boolean}
type Failure = {stage: string, label: string, reason: string, cause: string}
type Subject = {kind: string, id: string}
local KINDS = {attempt = true, service = true, app = true}

function M.subject(kind: unknown, id: unknown): Subject?
    if type(kind) ~= "string" or not KINDS[kind] then return nil end
    local named = bounds.id(id)
    if not named then return nil end
    return {kind = kind, id = named}
end

local function open(): (sql.DB?, string?)
    local db, err = sql.get(M.RESOURCE)
    if not db then return nil, "diagnostics database: " .. tostring(err) end
    for _, statement in ipairs(SCHEMA) do
        local _, schema_error = db:execute(statement)
        if schema_error then
            db:release()
            return nil, "diagnostics schema: " .. tostring(schema_error)
        end
    end
    return db, nil
end

-- record adds one cause and evicts the oldest beyond the ring's size. A
-- failure it answers carries no text of the cause.
function M.record(subject: Subject, failure: Failure): (boolean, string?)
    local db, open_error = open()
    if not db then return false, open_error end
    local kept = utf8_text.cut(failure.cause, M.MAX_CAUSE_BYTES)
    local written = transaction.write(db, "diagnostics", function(tx: sql.Transaction): transaction.Result
        local _, insert_error = tx:execute("INSERT INTO bee_diagnostics (subject_kind, subject_id, stage, label, reason, recorded_at, cause, truncated) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            {subject.kind, subject.id, failure.stage, utf8_text.visible(failure.label), utf8_text.visible(failure.reason),
                math.floor(time.now():unix_nano() / 1000000), kept, #kept < #failure.cause and 1 or 0})
        if insert_error then return transaction.failure("INTERNAL", "the cause was not inserted") end
        local _, evict_error = tx:execute("DELETE FROM bee_diagnostics WHERE seq NOT IN (SELECT seq FROM bee_diagnostics ORDER BY seq DESC LIMIT ?)", {M.MAX_ENTRIES})
        if evict_error then return transaction.failure("INTERNAL", "the oldest causes were not evicted") end
        return transaction.success(nil, false)
    end)
    local result = transaction.release(db, "diagnostics", written)
    if not result.ok then return false, result.message end
    return true, nil
end

-- recent is what the ring holds, newest first. With seen, the person has
-- opened that list: nothing in it counts as new afterwards.
function M.recent(seen: boolean?): ({Entry}?, string?)
    local db, open_error = open()
    if not db then return nil, open_error end
    local rows, query_error = db:query("SELECT seq, subject_kind, subject_id, stage, label, reason, recorded_at, cause, truncated FROM bee_diagnostics ORDER BY seq DESC LIMIT ?",
        {M.MAX_ENTRIES})
    local mark_error: unknown = nil
    local newest = rows and rows[1]
    if seen and newest then
        local _, failed = db:execute("INSERT INTO bee_diagnostics_seen (id, seq) VALUES (1, ?) ON CONFLICT (id) DO UPDATE SET seq = excluded.seq", {newest.seq})
        mark_error = failed
    end
    db:release()
    if not rows then return nil, "read diagnostics: " .. tostring(query_error) end
    if mark_error then return nil, "mark diagnostics seen: " .. tostring(mark_error) end
    local entries: {Entry} = {}
    for _, row in ipairs(rows) do
        entries[#entries + 1] = {kind = tostring(row.subject_kind), id = tostring(row.subject_id), stage = tostring(row.stage),
            label = tostring(row.label), reason = tostring(row.reason), recorded_at = assert(bounds.count(row.recorded_at)),
            cause = tostring(row.cause), truncated = row.truncated == 1}
    end
    return entries, nil
end

-- unseen reports whether a cause was kept since the person last opened the
-- list. It reads no cause.
function M.unseen(): (boolean?, string?)
    local db, open_error = open()
    if not db then return nil, open_error end
    local rows, query_error = db:query("SELECT 1 FROM bee_diagnostics WHERE seq > COALESCE((SELECT seq FROM bee_diagnostics_seen WHERE id = 1), 0) LIMIT 1")
    db:release()
    if not rows then return nil, "read diagnostics: " .. tostring(query_error) end
    return #rows > 0, nil
end
return M

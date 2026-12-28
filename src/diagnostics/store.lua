-- SPDX-License-Identifier: MIT
-- The raw causes of failures, kept on the node for the person: a ring of the
-- newest entries, each bounded in bytes, keyed by the subject that failed.
local sql = require("sql")
local time = require("time")
local utf8_text = require("utf8_text")
local transaction = require("transaction")
local bounds = require("bounds")
local M = {}
M.RESOURCE = "bee:diagnostics_db"
M.MAX_ENTRIES = 256
M.MAX_CAUSE_BYTES = 4096
-- recorded_at is in milliseconds since the Unix epoch.
type Entry = {stage: string, recorded_at: integer, cause: string, truncated: boolean}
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
    return db, nil
end

-- record adds one cause and evicts the oldest beyond the ring's size. A
-- failure it answers carries no text of the cause.
function M.record(subject: Subject, stage: string, cause: string): (boolean, string?)
    local db, open_error = open()
    if not db then return false, open_error end
    local kept = utf8_text.cut(cause, M.MAX_CAUSE_BYTES)
    local written = transaction.write(db, "diagnostics", function(tx: sql.Transaction): transaction.Result
        local _, insert_error = tx:execute("INSERT INTO bee_diagnostics (subject_kind, subject_id, stage, recorded_at, cause, truncated) VALUES (?, ?, ?, ?, ?, ?)",
            {subject.kind, subject.id, stage, math.floor(time.now():unix_nano() / 1000000), kept, #kept < #cause and 1 or 0})
        if insert_error then return transaction.failure("INTERNAL", "the cause was not inserted") end
        local _, evict_error = tx:execute("DELETE FROM bee_diagnostics WHERE seq NOT IN (SELECT seq FROM bee_diagnostics ORDER BY seq DESC LIMIT ?)", {M.MAX_ENTRIES})
        if evict_error then return transaction.failure("INTERNAL", "the oldest causes were not evicted") end
        return transaction.success(nil, false)
    end)
    local result = transaction.release(db, "diagnostics", written)
    if not result.ok then return false, result.message end
    return true, nil
end

-- newest is the latest cause of a subject, or nil when the ring holds none.
function M.newest(subject: Subject): (Entry?, string?)
    local db, open_error = open()
    if not db then return nil, open_error end
    local rows, query_error = db:query("SELECT stage, recorded_at, cause, truncated FROM bee_diagnostics WHERE subject_kind = ? AND subject_id = ? ORDER BY seq DESC LIMIT 1",
        {subject.kind, subject.id})
    db:release()
    if not rows then return nil, "read diagnostics: " .. tostring(query_error) end
    local row = rows[1]
    if not row then return nil, nil end
    return {stage = tostring(row.stage), recorded_at = assert(bounds.count(row.recorded_at)), cause = tostring(row.cause),
        truncated = row.truncated == 1}, nil
end
return M

-- SPDX-License-Identifier: MIT
-- Attempts needing their placement's supervision.
local sql = require("sql")
local M = {}
-- Each owner also watches attempts whose starter has yet to start them.
local NATIVE = [[(placement_kind = 'native' AND (
    (execution_state = 'intended' AND starter_pid IS NOT NULL) OR
    execution_state IN ('starting', 'running', 'stopping') OR
    (execution_state IN ('exited', 'start_failed') AND trust_json IS NOT NULL) OR
    (execution_state IN ('exited', 'start_failed') AND cleanup_state != 'complete' AND EXISTS (
        SELECT 1 FROM json_each(prepared_json) WHERE json_extract(value, '$.outcome') = 'planned')) OR
    (execution_state = 'exited' AND exit_source IS NOT NULL AND session_ref LIKE 'bs:%' AND is_window = 1 AND exit_reported = 0)
    ))]]
local DOCKER = [[placement_kind = 'docker' AND (
    (execution_state = 'intended' AND starter_pid IS NOT NULL) OR
    execution_state IN ('starting', 'running', 'stopping', 'uncertain') OR
    (execution_state = 'exited' AND cleanup_state != 'complete') OR
    (execution_state = 'start_failed' AND cleanup_state != 'complete' AND cleanup_requested = 1))]]
-- A native attempt left uncertain after its runner ended stays in every pass
-- until recorded facts prove the child ended; nothing is due for it.
local UNPROVEN = [[(placement_kind = 'native' AND execution_state = 'uncertain' AND runner_pid IS NULL
    AND (pgid IS NOT NULL OR boot_id IS NOT NULL))]]
local function read(db: sql.DB, condition: string, order: string, limit: integer): ({{[string]: unknown}}?, string?)
    return db:query("SELECT attempt_id FROM bee_attempts WHERE " .. condition .. " ORDER BY " .. order .. " LIMIT ?", {limit})
end
-- What one pass reads.
function M.rows(db: sql.DB, kind: string, limit: integer): ({{[string]: unknown}}?, string?)
    assert(kind == "native" or kind == "docker")
    if kind == "docker" then return read(db, DOCKER, "updated_at", limit) end
    -- Unproven attempts fill the batch after running ones.
    return read(db, NATIVE .. " OR " .. UNPROVEN, "execution_state = 'uncertain', updated_at", limit)
end
-- Whether an attempt is due.
function M.due(db: sql.DB, kind: string, attempt_id: string): boolean
    assert(kind == "native" or kind == "docker")
    local rows, problem = db:query("SELECT 1 FROM bee_attempts WHERE attempt_id = ? AND (" .. (kind == "native" and NATIVE or DOCKER) .. ")", {attempt_id})
    if problem or not rows then error("read supervision backlog: " .. tostring(problem)) end
    return #rows > 0
end
-- Whether something is due.
function M.pending(db: sql.DB, kind: string): boolean
    assert(kind == "native" or kind == "docker")
    local rows, problem = read(db, kind == "native" and NATIVE or DOCKER, "updated_at", 1)
    if problem or not rows then error("read supervision backlog: " .. tostring(problem)) end
    return #rows > 0
end
return M

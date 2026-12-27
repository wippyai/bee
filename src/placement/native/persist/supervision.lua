-- SPDX-License-Identifier: MIT
-- The attempts that still need their placement's supervision.
local sql = require("sql")
local M = {}
-- Each owner also watches over its attempts whose starter has yet to start
-- them.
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
function M.rows(db: sql.DB, kind: string, limit: integer): ({{[string]: unknown}}?, string?)
    assert(kind == "native" or kind == "docker")
    return db:query("SELECT attempt_id FROM bee_attempts WHERE " .. (kind == "native" and NATIVE or DOCKER) .. " ORDER BY updated_at LIMIT ?", {limit})
end
function M.pending(db: sql.DB, kind: string): boolean
    local rows, problem = M.rows(db, kind, 1)
    if problem or not rows then error("read supervision backlog: " .. tostring(problem)) end
    return #rows > 0
end
return M

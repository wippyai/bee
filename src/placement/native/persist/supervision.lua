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
-- A native attempt left uncertain by a runner whose end is recorded, and so
-- names no runner, keeps its place in every pass until what was recorded of its
-- child proves the end. Nothing is due for it, so it is no reason to run one.
local UNPROVEN = [[(placement_kind = 'native' AND execution_state = 'uncertain' AND runner_pid IS NULL
    AND (pgid IS NOT NULL OR boot_id IS NOT NULL))]]
local function read(db: sql.DB, condition: string, order: string, limit: integer): ({{[string]: unknown}}?, string?)
    return db:query("SELECT attempt_id FROM bee_attempts WHERE " .. condition .. " ORDER BY " .. order .. " LIMIT ?", {limit})
end
-- rows is what one pass looks at.
function M.rows(db: sql.DB, kind: string, limit: integer): ({{[string]: unknown}}?, string?)
    assert(kind == "native" or kind == "docker")
    if kind == "docker" then return read(db, DOCKER, "updated_at", limit) end
    -- An unproven attempt can stay for good, so it takes a place in the batch
    -- only after the attempts that run.
    return read(db, NATIVE .. " OR " .. UNPROVEN, "execution_state = 'uncertain', updated_at", limit)
end
-- pending is whether something is due, which is a reason to run a pass.
function M.pending(db: sql.DB, kind: string): boolean
    assert(kind == "native" or kind == "docker")
    local rows, problem = read(db, kind == "native" and NATIVE or DOCKER, "updated_at", 1)
    if problem or not rows then error("read supervision backlog: " .. tostring(problem)) end
    return #rows > 0
end
return M

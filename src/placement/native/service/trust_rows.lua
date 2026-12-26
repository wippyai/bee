-- MIT. The live attempts whose folder trust rests on one consent grant, or on
-- the profile consent that grant was given under.
local sql = require("sql")
local M = {}
type Row = {attempt_id: string, home_path: string, mapping_json: string, runner_pid: string, control_token: string}
function M.resting(tx: sql.Transaction | sql.DB, grant_id: string): ({unknown}?, string?)
    local rows, err = tx:query([[SELECT t.attempt_id, t.home_path, t.mapping_json, a.runner_pid, r.control_token FROM bee_placement_trust t
        JOIN bee_placement_attempts a ON a.attempt_id = t.attempt_id JOIN bee_placement_runner_authorities r ON r.attempt_id = t.attempt_id
        WHERE t.grant_id = ? OR t.parent_grant_id = ?]], {grant_id, grant_id})
    if not rows or err then return nil, "read folder trust of a revoked consent: " .. tostring(err) end
    return rows, nil
end
return M

-- MIT. Puts an attempt into a state a case starts from, whoever would have
-- brought it there. What the state machine allows is tested on the store.
local sql = require("sql")
local store = require("store")
local M = {}
type State = {execution: string?, cleanup: string?, spawn: string?, fields: {[string]: unknown}?, evidence: {kind: string, detail: string}}
function M.put(db: sql.DB, attempt_id: string, state: State): store.Result
    local fields: {[string]: unknown} = {}
    for name, value in pairs(state.fields or {}) do fields[name] = value end
    fields.execution_state, fields.cleanup_state, fields.spawn = state.execution, state.cleanup, state.spawn
    if state.execution == "starting" then fields.boot_id = store.host_boot()
    elseif state.execution == "running" then fields.spawn = "seen"
    elseif state.execution == "start_failed" then fields.start_failure = state.evidence.detail end
    local names: {string} = {}
    local values: {unknown} = {}
    for name, value in pairs(fields) do names[#names + 1], values[#values + 1] = name .. " = ?", value end
    values[#values + 1] = attempt_id
    if #names > 0 then assert(db:execute("UPDATE bee_attempts SET " .. table.concat(names, ", ") .. " WHERE attempt_id = ?", values)) end
    return store.transition(db, attempt_id, {change = "note", evidence = state.evidence})
end
return M

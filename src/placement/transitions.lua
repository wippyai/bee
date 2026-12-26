-- MIT. The attempt state machine as a table: which execution transitions
-- exist and who may make each, which cleanup transitions exist, and when
-- cleanup may run. Pure.
local types = require("types")
local M = {}
-- owner: the principal that started the attempt, by asking placement to stop
-- it. runner: the process the attempt names as its runner. supervision:
-- placement itself, on proof it observed. person: whoever looked for an agent
-- whose end nobody can prove.
type Role = "owner" | "runner" | "supervision" | "person"
local EXECUTION: {[string]: {[string]: {Role}}} = {
    intended = {starting = {"runner", "supervision"}, exited = {"owner", "supervision"}},
    starting = {running = {"runner"}, stopping = {"owner", "supervision"}, exited = {"runner", "supervision"},
        start_failed = {"runner", "supervision"}, uncertain = {"supervision"}},
    running = {stopping = {"owner", "runner", "supervision"}, exited = {"runner", "supervision"}, uncertain = {"supervision"}},
    stopping = {exited = {"runner", "supervision"}, start_failed = {"runner", "supervision"}, uncertain = {"supervision"}},
    start_failed = {exited = {"supervision"}},
    exited = {},
    uncertain = {exited = {"supervision", "person"}},
}
local CLEANUP: {[string]: {string}} = {
    pending = {"complete", "uncertain"},
    uncertain = {"complete"},
    complete = {},
}
local function member(list: {string}?, wanted: string): boolean
    for _, candidate in ipairs(list or {}) do
        if candidate == wanted then return true end
    end
    return false
end
function M.execution(from: types.ExecutionState, to: types.ExecutionState, by: Role): boolean
    return member(EXECUTION[from][to], by)
end
function M.cleanup(from: types.CleanupState, to: types.CleanupState): boolean
    return member(CLEANUP[from], to)
end
-- Cleanup removes an attempt home only when the process is proven gone:
-- exited, never uncertain, never while anything may still run.
function M.may_clean(execution: types.ExecutionState): boolean
    return execution == "exited"
end
function M.live(execution: types.ExecutionState): boolean
    return execution == "starting" or execution == "running" or execution == "stopping"
end
return M

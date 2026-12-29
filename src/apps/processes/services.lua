-- SPDX-License-Identifier: MIT
-- Supervisor services without error text, which can quote credentials. The
-- function holds the supervisor read so the app never does; calling it needs
-- bee.processes.services.
local system = require("system")
local security = require("security")
local M = {}
type Row = {id: string, status: string, desired: string, retry_count: integer?, details: boolean?}
type Reply = {states: {Row}?, problem: string?}

function M.list(): Reply
    if not security.can("bee.processes.services", "bee.apps.processes:services") then
        return {problem = "the service list is not allowed to this caller"}
    end
    local states, read_error = system.supervisor.states()
    if read_error or not states then return {problem = "the supervisor's services cannot be read"} end
    local rows: {Row} = {}
    for _, state in ipairs(states) do
        rows[#rows + 1] = {id = state.id, status = state.status, desired = state.desired, retry_count = state.retry_count,
            details = state.details ~= nil or nil}
    end
    return {states = rows}
end
return M

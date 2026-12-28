-- SPDX-License-Identifier: MIT
-- The supervisor's services without their error text, which can quote a
-- credential. The function holds the supervisor read, so the app that lists
-- them never does: a row's details only says that the supervisor reports some.
local system = require("system")
local M = {}
type Row = {id: string, status: string, desired: string, retry_count: integer?, details: boolean?}
type Reply = {states: {Row}?, problem: string?}

function M.list(): Reply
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

-- SPDX-License-Identifier: MIT
-- What placement records and answers for an error Bee did not write. Such text
-- can quote a credential, an environment value, a command argument or a path,
-- so it goes to the runtime log alone, and the record names the step that
-- failed and how it ended.
local logger = require("logger")
local bounds = require("bounds")
local M = {}
-- raise: an error raised while a runner starts its attempt. command_start and
-- terminal_start: the executor's error for a child it did not start.
-- process_end: the EXIT result of a runner.
type Source = "raise" | "command_start" | "terminal_start" | "process_end"
local RAISED = "it raised an unexpected error"
local COMMAND_UNSTARTED = "the executor could not start the command"
local TERMINAL_UNSTARTED = "the executor could not start the terminal"
local KILLED = "it was killed"
local ERRORED = "it ended with an error"
local CANCELLED = "it was cancelled"
local RETURNED = "it returned without recording an outcome"
-- The runtime's error for a process it terminated.
local TERMINATED = "process terminated"
-- recorded answers the text to record. cause is the error, or for process_end
-- the EXIT result; cancelled says the runner was asked to end.
function M.recorded(attempt_id: string, source: Source, cause: unknown, cancelled: boolean?): string
    local raw: unknown = cause
    local text = source == "command_start" and COMMAND_UNSTARTED or source == "terminal_start" and TERMINAL_UNSTARTED or RAISED
    if source == "process_end" then
        local result = bounds.object(cause)
        raw = result and result.error
        if raw == nil then return cancelled and CANCELLED or RETURNED end
        text = tostring(raw) == TERMINATED and KILLED or ERRORED
    end
    logger:error("Unexpected error text is kept out of the record", {attempt_id = attempt_id, recorded = text, cause = tostring(raw)})
    return text
end
return M

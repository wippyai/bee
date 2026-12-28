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
local ERRORED = "it ended with an error"
local CANCELLED = "it was cancelled"
local RETURNED = "it returned without recording an outcome"
-- recorded answers the text to record. cause is the error, or for process_end
-- the EXIT result; cancelled says the runner was asked to end. An EXIT result
-- carries an error or none, and nothing typed tells a kill from a crash, so
-- one reason names every error. A cause that is no result is an error.
function M.recorded(attempt_id: string, source: Source, cause: unknown, cancelled: boolean?): string
    local raw: unknown = cause
    local text = source == "command_start" and COMMAND_UNSTARTED or source == "terminal_start" and TERMINAL_UNSTARTED or RAISED
    if source == "process_end" then
        local result = bounds.object(cause)
        if result then raw = result.error end
        if raw == nil then return cancelled and CANCELLED or RETURNED end
        text = ERRORED
    end
    logger:error("Unexpected error text is kept out of the record", {attempt_id = attempt_id, recorded = text, cause = tostring(raw)})
    return text
end
-- contained runs work of a process that holds an attempt. An error it raises
-- leaves as the recorded reason, so no monitor of the process receives its text.
function M.contained(attempt_id: string, work: () -> ())
    local completed, failure = pcall(work)
    if not completed then error(M.recorded(attempt_id, "raise", failure), 0) end
end
return M

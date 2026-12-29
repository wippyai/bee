-- SPDX-License-Identifier: MIT
-- Errors Bee did not write may quote secrets, so they go to bee.diagnostics only;
-- the record names the step and outcome.
local logger = require("logger")
local bounds = require("bounds")
local store = require("store")
local titles = require("titles")
local keep = require("keep")
local M = {}
-- raise: an error starting an attempt; command_start and terminal_start: a child
-- not started; process_end: a runner's EXIT.
type Source = "raise" | "command_start" | "terminal_start" | "process_end"
local RAISED = "it raised an unexpected error"
local COMMAND_UNSTARTED = "the executor could not start the command"
local TERMINAL_UNSTARTED = "the executor could not start the terminal"
local ERRORED = "it ended with an error"
local CANCELLED = "it was cancelled"
local RETURNED = "it returned without recording an outcome"
-- The person's name of an attempt from frozen spec titles.
local function label(attempt_id: string): string
    local named = ""
    local db = store.open()
    if db then
        local row = store.row(db, attempt_id)
        db:release()
        local spec = row and store.spec(row) or nil
        if spec then named = titles.join({spec.driver_title, spec.title}) end
    end
    if named == "" then named = "Agent attempt" end
    return named
end
-- The text to record. cancelled: the runner was asked to end. An untyped EXIT
-- cannot tell kill from crash, so one reason names every error.
function M.recorded(attempt_id: string, source: Source, cause: unknown, cancelled: boolean?): string
    local raw: unknown = cause
    local text = source == "command_start" and COMMAND_UNSTARTED or source == "terminal_start" and TERMINAL_UNSTARTED or RAISED
    if source == "process_end" then
        local result = bounds.object(cause)
        if result then raw = result.error end
        if raw == nil then return cancelled and CANCELLED or RETURNED end
        text = ERRORED
    end
    -- A contained runner's error is the recorded reason.
    if tostring(raw) == RAISED then return text end
    if not keep.keep({kind = "attempt", id = attempt_id, stage = source, label = label(attempt_id), reason = text, cause = raw}) then
        logger:error("Unexpected error text was not kept", {attempt_id = attempt_id, recorded = text})
    end
    return text
end
-- Raises leave as the recorded reason, so monitors get no error text.
function M.contained(attempt_id: string, work: () -> ())
    local completed, failure = pcall(work)
    if not completed then error(M.recorded(attempt_id, "raise", failure), 0) end
end
return M

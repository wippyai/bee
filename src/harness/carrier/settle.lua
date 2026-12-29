-- MIT. Settles a turn: the driver's terminal envelope decides, and exit alone
-- does not. Exit is observed and output drained within a bound before a missing
-- envelope is decided; an end-of-stream terminal counts as missing. Pure.
local driver_types = require("driver_types")
local M = {}
type Outcome = "succeeded" | "failed" | "cancelled" | "uncertain"
-- The child ended after placement was asked to stop it.
type Exit = {code: integer?, signal: integer?, uncertain: boolean, stopped: boolean?}
type Settlement = {outcome: Outcome, answer: string?, resume_ref: string?, reason: string, exit_reconciled: boolean}
-- The terminal was derived from end of stdout.
type Evidence = {terminal: driver_types.Terminal?, stream_ended: boolean, exit: Exit?, drained: boolean, exit_codes_trustworthy: boolean}
-- Returns nil while more may arrive.
function M.decide(evidence: Evidence): Settlement?
    local terminal = evidence.terminal
    local exit = evidence.exit
    if terminal and evidence.stream_ended then
        if not exit or not evidence.drained then return nil end
        if exit.stopped then
            return {outcome = "cancelled", answer = terminal.answer, resume_ref = terminal.resume_ref, exit_reconciled = true,
                reason = "process stopped on request before a result envelope"}
        end
        return {outcome = terminal.outcome, answer = terminal.answer, resume_ref = terminal.resume_ref, exit_reconciled = true,
            reason = "the stream ended without a result envelope"}
    end
    if terminal then
        if terminal.outcome == "succeeded" and exit and not exit.uncertain and exit.code ~= 0 and evidence.exit_codes_trustworthy then
            return {outcome = "uncertain", answer = terminal.answer, resume_ref = terminal.resume_ref, exit_reconciled = false,
                reason = "terminal envelope reports success but the trusted exit code is " .. tostring(exit.code)}
        end
        return {outcome = terminal.outcome, answer = terminal.answer, resume_ref = terminal.resume_ref, exit_reconciled = exit ~= nil,
            reason = "terminal envelope"}
    end
    if not exit then return nil end
    if not evidence.drained then return nil end
    if exit.signal and exit.signal > 0 then
        return {outcome = "cancelled", answer = nil, resume_ref = nil, exit_reconciled = true, reason = "process ended by signal " .. tostring(exit.signal) .. " with no terminal envelope"}
    end
    if exit.stopped then
        return {outcome = "cancelled", answer = nil, resume_ref = nil, exit_reconciled = true, reason = "process stopped on request with no terminal envelope"}
    end
    if exit.uncertain then
        return {outcome = "uncertain", answer = nil, resume_ref = nil, exit_reconciled = true, reason = "no exit observed and no terminal envelope; the placement reports the attempt uncertain"}
    end
    return {outcome = "uncertain", answer = nil, resume_ref = nil, exit_reconciled = true, reason = "process exited with no terminal envelope"}
end
return M

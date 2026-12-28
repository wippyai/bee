-- SPDX-License-Identifier: MIT
-- One run of an attempt, the same whether its child has pipes or a terminal:
-- the claim, the files, the child and its identity, the control messages it
-- is asked with, and what is left to do once it ended.
local process = require("process")
local logger = require("logger")
local sql = require("sql")
local bounds = require("bounds")
local types = require("types")
local transitions = require("transitions")
local store = require("store")
local service = require("service")
local protocol = require("protocol")
local reasons = require("reasons")
local materialization = require("materialization")
local executors = require("executor")
local seam = require("seam")
local M = {}
-- created: a child may exist, so only its observed end settles the attempt.
type Run = {db: sql.DB, attempt_id: string, attempt: types.Attempt, spec: types.Spec, executor: executors.Executor, token: string, group: boolean,
    generation: integer, recipient: string?, binding: string?, writebacks: {materialization.WriteBack}, home_path: string, ready: executors.Ready?,
    created: boolean, close: (() -> ())?, facts: store.Facts}
-- What an opened child answers: its pid, or why the executor refused it and
-- whether that refusal proves that no child exists.
type Opened = {pid: integer?, refused: string?, absent: boolean?}
type Status = {execution: protocol.Execution, exit_code: integer?, eof_seen: integer, pending_outputs: integer, remembered_writes: integer, truncated: boolean}
function M.note(run: Run, kind: string, detail: string)
    store.transition(run.db, run.attempt_id, {change = "note", evidence = {kind = kind, detail = detail}})
end
-- claim makes this process the only one that runs the attempt. A window's
-- claim is another change of the state machine; nothing else differs.
function M.claim(attempt_id: string, executor: executors.Executor, change: "claim" | "open_window", detail: string): (Run?, string?, string?)
    local db, open_error = store.open()
    if not db then return nil, "STORAGE", open_error or "open placement store" end
    local function refuse(code: string, message: string): (Run?, string?, string?) db:release(); return nil, code, message end
    local row, row_error = store.row(db, attempt_id)
    if not row then return refuse("NOT_FOUND", row_error or "attempt is not recorded") end
    local spec, spec_error = store.spec(row)
    if not spec then return refuse("STORAGE", spec_error or "attempt spec unreadable") end
    if spec.placement_binding.binding_id ~= executor.binding then return refuse("INVALID", "the attempt belongs to another placement") end
    local claimed, held = store.claim(db, attempt_id, {change = change, evidence = {kind = "runner.started", detail = detail}})
    local attempt = claimed.attempt
    if not claimed.ok or not attempt or not held then return refuse(claimed.code or "STORAGE", claimed.message or "claim attempt") end
    return {db = db, attempt_id = attempt_id, attempt = attempt, spec = spec, executor = executor, token = tostring(held.control_token),
        group = attempt.capability == "process_group", generation = attempt.attachment_generation, recipient = bounds.id(held.recipient),
        writebacks = {}, home_path = "", created = false, facts = {}}, nil, nil
end
-- end_binding ends the gateway binding the run holds, once. A sealed one is
-- still drained by its carrier.
function M.end_binding(run: Run, how: "revoke" | "seal", why: string)
    local binding = run.binding
    if how == "revoke" then run.binding = nil end
    if binding then service.end_binding(run.attempt_id, how, binding, why) end
end
-- refuse ends a start and answers why, with whatever else failed on the way.
function M.refuse(run: Run, reason: string): string
    if run.created and run.close then run.close() end
    local ready = run.ready
    if ready then
        if ready.stop then ready.stop() end
        ready.runtime:release()
    end
    M.end_binding(run, "revoke", "start refused: " .. reason)
    local attempt = store.attempt(run.db, run.attempt_id)
    if attempt and not run.created and transitions.live(attempt.execution_state) then
        local failed = store.fail_start(run.db, run.attempt_id, reason)
        attempt = failed.attempt
        if not failed.ok then reason = reason .. "; record failed start: " .. tostring(failed.message) end
    end
    if attempt and types.ended(attempt.execution_state) then
        local cleaned, cleanup_error = run.executor.cleanup(attempt, true)
        if not cleaned then reason = reason .. "; cleanup: " .. tostring(cleanup_error) end
    end
    service.wake_supervision(run.db, run.attempt_id, run.executor.kind)
    run.db:release()
    return reason
end
-- record_failed_start records a raise as the failure of a start that is still
-- starting and asked for no child, and answers why it could not.
local function record_failed_start(db: sql.DB, run: Run, cause: string): string?
    local row, row_error = store.row(db, run.attempt_id)
    if not row then return row_error or "attempt is not recorded" end
    if row.execution_state ~= "starting" or row.spawn ~= "none" then return nil end
    seam.hold("bee.placement.native.service.run.recording_failed_start", {attempt_id = run.attempt_id, environment = run.spec.environment})
    local failed = store.fail_start(db, run.attempt_id, service.UNSTARTED .. ": " .. cause)
    if not failed.ok then return failed.message or "record failed start" end
    if not failed.wrote then return nil end
    M.end_binding(run, "revoke", "start failed")
    service.wake_supervision(db, run.attempt_id, run.executor.kind)
    service.tell_carrier(run.attempt_id)
    return nil
end
-- settling runs the work of a claimed start. An error that ends the work while
-- the attempt is still starting and asked for no child is recorded here as the
-- start's failure. Once a child was asked for, the rules of its placement
-- decide. The error raised from here carries what is recorded of the one that
-- ended the work, so no monitor of the runner receives its text. A failure to
-- record is logged.
function M.settling(run: Run, work: () -> ())
    local completed, failure = pcall(work)
    if completed then return end
    local raised = reasons.recorded(run.attempt_id, "raise", failure)
    local db, problem = store.open()
    if db then
        local ran, unrecorded = pcall(record_failed_start, db, run, raised)
        if ran then problem = unrecorded else problem = tostring(unrecorded) end
        db:release()
    end
    if problem then logger:error("A failed start was not recorded", {attempt_id = run.attempt_id, cause = problem}) end
    error(raised, 0)
end
-- launch takes a claimed attempt to its child, which open starts, and answers
-- why there is none.
function M.launch(run: Run, gateway_binding: string?, key: string?, terminal: boolean, open: (executors.Ready) -> Opened): string?
    local db, id, spec = run.db, run.attempt_id, run.spec
    seam.hold("bee.placement.native.service.runner.claimed", {attempt_id = id, environment = spec.environment})
    local materialized, refused, binding = materialization.prepare(db, spec, id, run.generation, gateway_binding, key, run.executor.home)
    run.binding = binding
    if not materialized then return refused or "attempt materialization" end
    run.writebacks, run.home_path = materialized.writebacks, materialized.home_path
    M.note(run, "runner.materialized", "attempt launch materialization complete")
    local ready, unready = run.executor.prepare(db, spec, materialized, terminal)
    if not ready then return unready or "placement executor unavailable" end
    if run.group then ready.options.process_group = true end
    run.ready = ready
    local unasked = service.ask_child(db, id, spec, terminal and "executor terminal start" or "executor process start")
    if unasked then return unasked end
    seam.hold("bee.placement.native.service.runner.starting", {attempt_id = id, environment = spec.environment, recipient = run.recipient})
    local opened = open(ready)
    if opened.refused then
        store.transition(db, id, {change = opened.absent and "child_refused" or "note", evidence = {kind = "child.refused", detail = opened.refused}})
        return opened.refused
    end
    run.created = true
    local facts, unidentified = run.executor.identify(spec, opened.pid, run.group)
    if not facts then return unidentified or "execution identity unavailable" end
    run.facts = facts
    return nil
end
-- started records the child. It is false when a stop was recorded while the
-- child started: the attempt stays stopping, with the child's identity.
function M.started(run: Run, detail: string): (boolean?, string?)
    local running = store.transition(run.db, run.attempt_id, {change = "started", facts = run.facts, evidence = {kind = "child.started", detail = detail}})
    if running.ok then return true, nil end
    local stopping = store.transition(run.db, run.attempt_id, {change = "started_stopping", facts = run.facts,
        evidence = {kind = "child.started", detail = detail .. "; stop requested during startup"}})
    if stopping.ok then return false, nil end
    return nil, running.message or "record start"
end
-- control reads one control message. The attempt's token authenticates the
-- placement that sent it. A status request is answered here; what is
-- returned is for the holder of the child.
function M.control(run: Run, message: process.Message, status: () -> Status): {[string]: unknown}?
    local data = bounds.object(message:payload():data())
    if not data or data.control_token ~= run.token then return nil end
    if data.command ~= "status" then return data end
    if data.attempt_id == run.attempt_id and bounds.id(data.probe) then
        local seen = status()
        process.send(tostring(message:from()), protocol.TOPIC_STATUS, {attempt_id = run.attempt_id, generation = run.generation, probe = data.probe,
            execution = seen.execution, exit_code = seen.exit_code, eof_seen = seen.eof_seen, pending_outputs = seen.pending_outputs,
            remembered_writes = seen.remembered_writes, truncated = seen.truncated})
    end
    return nil
end
-- finish lets go of an ended child and cleans up after the attempt.
function M.finish(run: Run, whole: boolean): string?
    local ready = assert(run.ready)
    if ready.stop then ready.stop() end
    ready.runtime:release()
    local attempt = store.attempt(run.db, run.attempt_id)
    local cleaned, problem = true, nil
    if attempt and (whole or attempt.execution_state == "exited") then cleaned, problem = run.executor.cleanup(attempt, whole) end
    service.wake_supervision(run.db, run.attempt_id, run.executor.kind)
    run.db:release()
    return not cleaned and (problem or "cleanup failed") or nil
end
return M

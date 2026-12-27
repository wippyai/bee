-- MIT. The attempt state machine as a table. Each named change says from
-- which states it is made, who makes it and the only facts it may write, so
-- no caller chooses a column, a state or a role. Pure.
local types = require("types")
local M = {}
-- owner: the principal that started the attempt. carrier: a process the owner
-- runs that holds the right to run the attempt. runner: the process the
-- attempt names as such. supervision: placement itself.
-- person: whoever looked for an agent whose end nobody can prove. grantor: who
-- takes back what an attempt was given.
type Role = "owner" | "carrier" | "runner" | "supervision" | "person" | "grantor"
-- Whether a child of the attempt can exist: none was asked for, one was, or
-- one was seen.
type Spawn = "none" | "intended" | "seen"
-- own names the column that receives the process making the change; reason
-- keeps the first reason the attempt was asked to stop for.
type Change = {from: {types.ExecutionState}, to: types.ExecutionState?, by: {Role}?, writes: {string}, sets: {[string]: string | integer}?,
    clears: {string}?, own: string?, cleanup: types.CleanupState?, spawn_from: Spawn?, spawn: Spawn?, reason: boolean?}
local ANY: {types.ExecutionState} = {"intended", "starting", "running", "stopping", "exited", "start_failed", "uncertain"}
local LIVE: {types.ExecutionState} = {"starting", "running", "stopping"}
local ENDED: {types.ExecutionState} = {"exited", "start_failed"}
-- The states of an attempt that is over, and those that end its connection:
-- a stop ends that at once.
M.ENDED = "('exited', 'start_failed')"
M.DISCONNECTED = "('stopping', 'exited', 'start_failed')"
local IDENTITY = {"pid", "pgid", "identity_json"}
local CHANGES: {[string]: Change} = {}
-- note only appends to the log.
CHANGES.note = {from = ANY, writes = {}}
-- claim makes the process that says so the attempt's runner.
CHANGES.claim = {from = {"intended"}, to = "starting", by = {"supervision"}, own = "runner_pid", writes = {}}
-- The window that is to start the attempt says so itself.
CHANGES.await = {from = {"intended"}, by = {"carrier"}, own = "starter_pid", writes = {}}
CHANGES.open_window = {from = {"intended"}, to = "starting", by = {"carrier"}, own = "runner_pid", sets = {is_window = 1}, writes = {}}
CHANGES.home = {from = {"starting"}, by = {"runner"}, writes = {"home_key"}}
CHANGES.prepare = {from = ANY, by = {"runner", "supervision"}, writes = {"prepared_json"}}
-- The process that was to start the attempt ended first.
CHANGES.abandon = {from = {"intended"}, to = "exited", cleanup = "complete", by = {"supervision"}, reason = true, writes = {}}
-- A grant the attempt holds or rests on ended: made with that revocation, in
-- its transaction.
CHANGES.revoke_unstarted = {from = {"intended"}, to = "start_failed", cleanup = "complete", by = {"grantor"}, reason = true, writes = {}}
CHANGES.revoke = {from = {"starting", "running", "stopping"}, to = "stopping", by = {"grantor"}, reason = true, writes = {}}
CHANGES.trust = {from = {"starting"}, by = {"runner"}, writes = {"trust_json"}}
CHANGES.untrust = {from = ANY, by = {"runner", "supervision"}, clears = {"trust_json"}, writes = {}}
CHANGES.attach = {from = {"intended", "starting", "running", "stopping", "exited"}, by = {"carrier"}, writes = {"attachment_generation", "recipient"}}
CHANGES.ask_child = {from = {"starting"}, by = {"runner"}, spawn_from = "none", spawn = "intended", writes = {}}
-- The executor itself answered that no child exists.
CHANGES.child_refused = {from = {"starting", "stopping"}, by = {"runner"}, spawn_from = "intended", spawn = "none", writes = {}}
CHANGES.started = {from = {"starting"}, to = "running", by = {"runner"}, spawn = "seen", writes = IDENTITY}
CHANGES.started_stopping = {from = {"stopping"}, by = {"runner"}, spawn = "seen", writes = IDENTITY}
CHANGES.finish = {from = LIVE, to = "exited", by = {"runner"}, spawn = "seen", writes = {"pid", "pgid", "identity_json", "exit_code", "exit_signal", "exit_source"}}
-- The agent ended and processes it started still belong to its group: the
-- attempt stays open, with its exit written, until that group is empty.
CHANGES.leave = {from = LIVE, to = "stopping", by = {"runner"}, spawn = "seen", writes = CHANGES.finish.writes}
CHANGES.fail_start = {from = {"starting"}, to = "start_failed", by = {"runner", "supervision"}, writes = {}}
CHANGES.not_started = {from = {"stopping"}, to = "exited", by = {"runner", "supervision"}, clears = {"runner_pid"}, writes = {}}
CHANGES.release = {from = ANY, by = {"runner", "supervision"}, clears = {"runner_pid"}, writes = {}}
CHANGES.withdraw = {from = {"intended"}, to = "exited", cleanup = "complete", by = {"owner"}, reason = true, writes = {}}
CHANGES.stop = {from = LIVE, to = "stopping", by = {"owner", "supervision", "runner"}, reason = true, writes = {"stop_mode"}}
CHANGES.unreadable = {from = ANY, by = {"supervision"}, reason = true, writes = {}}
CHANGES.identify = {from = {"starting", "running", "stopping", "exited", "start_failed", "uncertain"}, by = {"supervision"}, writes = {"identity_json", "exit_code", "exit_source"}}
CHANGES.lose = {from = {"starting", "running", "stopping", "uncertain"}, to = "uncertain", by = {"runner", "supervision"}, writes = {}}
-- What placement itself observed proves the end.
CHANGES.prove = {from = {"starting", "running", "stopping", "uncertain"}, to = "exited", by = {"supervision"}, sets = {exit_source = "reconcile"}, writes = {"exit_code", "identity_json"}}
CHANGES.clear = {from = {"uncertain"}, to = "exited", by = {"person"}, sets = {exit_source = "person"}, writes = {}}
-- The person takes the session back although what an ended agent left may
-- still run.
CHANGES.leave_running = {from = {"stopping"}, to = "exited", by = {"person"}, spawn_from = "seen", sets = {exit_source = "person"}, writes = {}}
CHANGES.report_exit = {from = ANY, by = {"supervision"}, sets = {exit_reported = 1}, writes = {}}
CHANGES.request_cleanup = {from = ENDED, by = {"owner"}, sets = {cleanup_requested = 1}, clears = {"cleanup_error"}, writes = {}}
CHANGES.refuse_cleanup = {from = ENDED, by = {"supervision"}, writes = {"cleanup_error"}}
CHANGES.doubt_cleanup = {from = ENDED, by = {"supervision"}, cleanup = "uncertain", writes = {}}
CHANGES.clean = {from = ENDED, by = {"supervision"}, cleanup = "complete", writes = {}}
local function member(list: {string}, wanted: string): boolean
    for _, candidate in ipairs(list) do if candidate == wanted then return true end end
    return false
end
-- plan answers with the change to make from a recorded state, or why the
-- state machine has none.
function M.plan(name: string, execution: types.ExecutionState, cleanup: types.CleanupState, spawn: Spawn, facts: {[string]: unknown}): (Change?, string?)
    local change = CHANGES[name]
    if not change then return nil, "there is no change " .. name end
    if not member(change.from, execution) then return nil, "execution " .. execution .. " does not allow " .. name end
    if change.spawn_from and change.spawn_from ~= spawn then return nil, "a child " .. spawn .. " does not allow " .. name end
    if change.cleanup and cleanup == "complete" then return nil, "cleanup is complete" end
    for column in pairs(facts) do
        if not member(change.writes, column) then return nil, name .. " does not write " .. column end
    end
    return change, nil
end
-- Cleanup removes an attempt home only when the process is proven gone:
-- exited, never uncertain, never while anything may still run.
function M.may_clean(execution: types.ExecutionState): boolean
    return execution == "exited"
end
function M.ended(execution: unknown): boolean
    return execution == "exited" or execution == "start_failed"
end
function M.connects(execution: unknown): boolean
    return execution ~= nil and execution ~= "stopping" and not M.ended(execution)
end
function M.live(execution: types.ExecutionState): boolean
    return member(LIVE, execution)
end
return M

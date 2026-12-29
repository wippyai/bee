-- MIT. The attempt state machine as a table: each change names source states,
-- actor and writable facts. Pure.
local types = require("types")
local M = {}
-- owner: the starting principal; carrier: an owner process with run right;
-- runner: the named process; supervision: placement; person: who looked for an
-- unprovable agent; grantor: who revokes.
-- takes back what an attempt was given.
type Role = "owner" | "carrier" | "runner" | "supervision" | "person" | "grantor"
-- Whether a child can exist: none asked, asked or seen.
type Spawn = "none" | "intended" | "seen"
-- own: column receiving the changing process; reason: keeps the first stop reason.
type Change = {from: {types.ExecutionState}, to: types.ExecutionState?, by: {Role}?, writes: {string}, sets: {[string]: string | integer}?,
    clears: {string}?, own: string?, cleanup: types.CleanupState?, spawn_from: Spawn?, spawn: Spawn?, reason: boolean?}
local ANY: {types.ExecutionState} = {"intended", "starting", "running", "stopping", "exited", "start_failed", "uncertain"}
local LIVE: {types.ExecutionState} = {"starting", "running", "stopping"}
local ENDED: {types.ExecutionState} = {"exited", "start_failed"}
-- Attempt states that are over.
M.ENDED = "('exited', 'start_failed')"
local IDENTITY = {"pid", "pgid", "identity_json"}
local CHANGES: {[string]: Change} = {}
-- Appends to the log only.
CHANGES.note = {from = ANY, writes = {}}
-- Makes the caller the runner.
CHANGES.claim = {from = {"intended"}, to = "starting", by = {"supervision"}, own = "runner_pid", writes = {}}
-- The starting window declares itself.
CHANGES.await = {from = {"intended"}, by = {"carrier"}, own = "starter_pid", writes = {}}
CHANGES.open_window = {from = {"intended"}, to = "starting", by = {"carrier"}, own = "runner_pid", sets = {is_window = 1}, writes = {}}
CHANGES.home = {from = {"starting"}, by = {"runner"}, writes = {"home_key"}}
CHANGES.prepare = {from = ANY, by = {"runner", "supervision"}, writes = {"prepared_json"}}
-- The starter ended first.
CHANGES.abandon = {from = {"intended"}, to = "exited", cleanup = "complete", by = {"supervision"}, reason = true, writes = {}}
-- A held grant ended, in the revoking transaction.
CHANGES.revoke_unstarted = {from = {"intended"}, to = "start_failed", cleanup = "complete", by = {"grantor"}, reason = true, writes = {}}
CHANGES.revoke = {from = {"starting", "running", "stopping"}, to = "stopping", by = {"grantor"}, reason = true, writes = {}}
CHANGES.trust = {from = {"starting"}, by = {"runner"}, writes = {"trust_json"}}
-- An unchanged provider file withdraws the trust record, even while stopping.
CHANGES.trust_unwritten = {from = {"starting", "stopping"}, by = {"runner"}, writes = {"trust_json"}}
CHANGES.untrust = {from = ANY, by = {"runner", "supervision"}, clears = {"trust_json"}, writes = {}}
CHANGES.attach = {from = {"intended", "starting", "running", "stopping", "exited"}, by = {"carrier"}, writes = {"attachment_generation", "recipient"}}
CHANGES.ask_child = {from = {"starting"}, by = {"runner"}, spawn_from = "none", spawn = "intended", writes = {}}
-- The executor reports no child.
CHANGES.child_refused = {from = {"starting", "stopping"}, by = {"runner"}, spawn_from = "intended", spawn = "none", writes = {}}
CHANGES.started = {from = {"starting"}, to = "running", by = {"runner"}, spawn = "seen", writes = IDENTITY}
CHANGES.started_stopping = {from = {"stopping"}, by = {"runner"}, spawn = "seen", writes = IDENTITY}
CHANGES.finish = {from = LIVE, to = "exited", by = {"runner"}, spawn = "seen", writes = {"pid", "pgid", "identity_json", "exit_code", "exit_signal", "exit_source"}}
-- An ended agent with group processes stays open with its exit until the group
-- empties.
CHANGES.leave = {from = LIVE, to = "stopping", by = {"runner"}, spawn = "seen", writes = CHANGES.finish.writes}
CHANGES.fail_start = {from = {"starting"}, to = "start_failed", by = {"runner", "supervision"}, writes = {}}
CHANGES.not_started = {from = {"stopping"}, to = "exited", by = {"runner", "supervision"}, clears = {"runner_pid"}, writes = {}}
CHANGES.release = {from = ANY, by = {"runner", "supervision"}, clears = {"runner_pid"}, writes = {}}
CHANGES.withdraw = {from = {"intended"}, to = "exited", cleanup = "complete", by = {"owner"}, reason = true, writes = {}}
CHANGES.stop = {from = LIVE, to = "stopping", by = {"owner", "supervision", "runner"}, reason = true, writes = {"stop_mode"}}
CHANGES.unreadable = {from = ANY, by = {"supervision"}, reason = true, writes = {}}
CHANGES.identify = {from = {"starting", "running", "stopping", "exited", "start_failed", "uncertain"}, by = {"supervision"}, writes = {"identity_json", "exit_code", "exit_source"}}
CHANGES.lose = {from = {"starting", "running", "stopping", "uncertain"}, to = "uncertain", by = {"runner", "supervision"}, writes = {}}
-- Placement's own observation proves the end.
CHANGES.prove = {from = {"starting", "running", "stopping", "uncertain"}, to = "exited", by = {"supervision"}, sets = {exit_source = "reconcile"}, writes = {"exit_code", "identity_json"}}
CHANGES.clear = {from = {"uncertain"}, to = "exited", by = {"person"}, sets = {exit_source = "person"}, writes = {}}
-- The person releases the session though leftovers may run.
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
-- The change to make from a recorded state, or why there is none.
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
-- An attempt home is removed only when the process is proven exited.
function M.may_clean(execution: types.ExecutionState): boolean
    return execution == "exited"
end
function M.live(execution: types.ExecutionState): boolean
    return member(LIVE, execution)
end
return M

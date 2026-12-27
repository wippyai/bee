-- MIT. A session's next attempt follows the one before it. That attempt must
-- have ended by proof, is settled if its carrier could not, is cleaned up, and
-- names the conversation the next one resumes. No prompt is ever replayed:
-- what an ended agent was told and did not answer stays uncertain.
local placement_types = require("placement_types")
local checkpoint = require("checkpoint")
local part_output = require("part_output")
local part_placement = require("part_placement")
local part_planning = require("part_planning")
local part_launch = require("part_launch")
local part_gateway = require("part_gateway")
local M = {}
type IO = part_output.IO
type Spec = part_output.Spec
type Request = {thread_id: string, action_id: string, previous_attempt_id: string, owner_id: string, session_ref: string,
    binding_ref: string, profile_id: string, placement_ref: string}
-- What the next attempt takes over: the conversation its agent resumes, if one
-- began, and whether its session keeps a private home.
type Resume = {attempt_id: string, conversation: string?, private_home: boolean}
-- The reason a person reads when an earlier process may still run.
M.MAY_RUN = "its earlier agent process may still be running on this machine"
-- The reason while processes an ended agent started still run.
M.LEFTOVERS = "its earlier agent ended, but processes it started still run on this machine"
-- settle ends on its thread an attempt whose carrier is gone. A child that
-- never existed failed; of one that ended, what its hooks still tell is
-- collected first and the outcome stays uncertain.
local function settle(io: IO, spec: Spec, attempt: placement_types.Attempt): string?
    local session, claim_error = part_launch.take(io, spec, "claim:" .. io.key())
    if not session then return claim_error end
    if part_launch.never_ran(attempt) then
        return part_launch.settle(io, session, "failed", {code = "launch_failed", message = "the window closed before its process started", retryable = false})
    end
    local complete, hooks_error = part_gateway.last_hooks(io, session)
    if not complete then return "interrupted window hooks are not fully drained: " .. tostring(hooks_error or "the gateway no longer answers for them") end
    return part_launch.settle(io, session, "uncertain", {code = "native_window_interrupted",
        message = "native process exited without its window owner; recoverable hook deliveries reconciled", retryable = false})
end
-- private_home is whether an attempt kept a home of its own. Any other home
-- than the person's is one this version does not know how to continue in.
local function private_home(spec: Spec): (boolean?, string?)
    local home = spec.environment_refs.HOME
    if home == nil then return true, nil end
    if home == part_planning.PERSON_HOME then return false, nil end
    return nil, "previous attempt ran in a home Bee does not know: " .. home
end
-- resume answers with what the next attempt takes over, or why the session is
-- still held. An attempt that was never recorded had no process and no
-- conversation: nothing is taken over and nothing is wrong.
function M.resume(io: IO, request: Request): (Resume?, string?)
    local before, read_error = part_placement.outcome(io, request.previous_attempt_id)
    if not before then return nil, read_error end
    local attempt = before.attempt
    if attempt.action_id ~= request.action_id or attempt.owner_id ~= request.owner_id or attempt.session_ref ~= request.session_ref then
        return nil, "previous attempt belongs to another action, owner or session"
    end
    local spec, spec_error = part_placement.spec(io, attempt.attempt_id)
    if not spec then return nil, spec_error end
    if spec.thread_id ~= request.thread_id then return nil, "previous attempt belongs to another thread" end
    -- The next attempt runs under today's implementation of the same driver,
    -- profile and placement; what the earlier one measured decides nothing.
    if spec.binding_ref ~= request.binding_ref or spec.profile_id ~= request.profile_id or spec.placement_binding.binding_id ~= request.placement_ref then
        return nil, "previous attempt used another driver, profile or placement"
    end
    local private, unknown_home = private_home(spec)
    if private == nil then return nil, unknown_home end
    local value, thread_error = part_output.must(io, part_output.THREADS .. ":checkpoint", {thread_id = spec.thread_id, attempt_id = spec.attempt_id})
    if thread_error then return nil, thread_error end
    local thread, damaged = checkpoint.stored(value, spec.attempt_id)
    if not thread then return nil, damaged end
    -- An attempt nobody started ends here; any other is observed.
    if not placement_types.ended(attempt.execution_state) then
        local observed: placement_types.Attempt?, problem: string? = nil, nil
        if attempt.execution_state == "intended" then observed, problem = part_placement.stop(io, spec)
        else observed, problem = part_placement.reconcile(io, spec) end
        if not observed then return nil, problem end
        attempt = observed
        if not placement_types.ended(attempt.execution_state) then
            return nil, attempt.execution_state == "stopping" and attempt.exit_source ~= nil and M.LEFTOVERS or M.MAY_RUN
        end
    end
    -- Without hooks Bee cannot know which conversation the agent began, so it
    -- does not quietly start another one.
    local hooked = thread.checkpoint ~= nil and thread.checkpoint.gateway_binding ~= nil
    if not hooked and not part_launch.never_ran(attempt) then return nil, "previous window has no recorded hook binding" end
    if thread.attempt_state ~= "ended" then
        local unsettled = settle(io, spec, attempt)
        if unsettled then return nil, unsettled end
    end
    if attempt.cleanup_state ~= "complete" then
        local cleaned, cleanup_error = part_placement.cleanup(io, spec)
        if not cleaned or cleaned.cleanup_state ~= "complete" then return nil, "previous native process cleanup is not complete: " .. tostring(cleanup_error or cleaned and cleaned.cleanup_state) end
    end
    -- Its last hooks may name the conversation. An agent that
    -- ended before it reported one still continued the one it was given.
    local after, reread_error = part_placement.outcome(io, spec.attempt_id)
    if not after then return nil, reread_error or "previous attempt is gone" end
    if after.conversation_conflict then return nil, "conflicting provider conversation references" end
    return {attempt_id = spec.attempt_id, conversation = after.conversation or spec.conversation, private_home = private}, nil
end
return M

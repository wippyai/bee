-- MIT. What an approved Hub installation and an approved Hub publication
-- share: the asking attempt, its recorded decision and the effect's outcome.
-- Pure: nothing here calls the Hub, the approval owner or the registry.
local bounds = require("bounds")
local canonical = require("canonical")
local M = {}
type Object = {[string]: unknown}
type Context = {binding_id: string, thread_id: string, action_id: string, attempt_id: string}
type Status = {status: string, code: string?, message: string?, state: string?, replayed: boolean?}

function M.component(value: unknown): string?
    local name = bounds.line(value, 160)
    return name and name:match("^[a-z0-9][a-z0-9._-]*/[a-z0-9][a-z0-9._-]*$")
end

-- The idempotency key binds the asking gateway attempt to the exact plan, so a
-- retried request replays one approval instead of asking twice.
function M.idempotency_key(prefix: string, context: Context, digest: string): string?
    local sum = canonical.digest({binding_id = context.binding_id, attempt_id = context.attempt_id, plan_digest = digest})
    return sum and prefix .. ":" .. sum or nil
end

-- payload: the recorded proposal of an approval that is the agent's own
-- request for this thread and attempt under the host policy.
function M.payload(view_raw: unknown, ref: string, noun: string, subject: string, workspace_id: string, policy: string,
    context: Context): (Object?, string?, string?)
    local view = bounds.object(view_raw)
    local proposal = view and bounds.object(view.proposal) or nil
    local payload = proposal and bounds.object(proposal.payload) or nil
    if not view or not proposal or not payload or proposal.ref ~= ref then
        return nil, nil, "request is not a Hub " .. noun .. " request"
    end
    if view.requester_id ~= subject or view.thread_id ~= context.thread_id or view.workspace_id ~= workspace_id
        or view.policy ~= policy then
        return nil, nil, "request does not belong to this agent, thread and workspace"
    end
    if payload.binding_id ~= context.binding_id or payload.attempt_id ~= context.attempt_id
        or payload.action_id ~= context.action_id then
        return nil, nil, "request does not belong to this attempt"
    end
    local digest = bounds.digest_hex(payload.plan_digest)
    if not digest or proposal.input_digest ~= digest then return nil, nil, "recorded proposal is malformed" end
    return payload, digest, nil
end

-- The decision the approval owner records, before any effect.
function M.decision(view_raw: unknown, noun: string): Status
    local view = bounds.object(view_raw) or {}
    if view.state == "pending" then return {status = "pending"} end
    if view.state == "decided" and view.decision == "approved" then
        local effect = bounds.object(view.effect)
        if effect and effect.state == "canceled" then return {status = "refused", code = "CANCELED", message = noun .. " authority ended before execution"} end
        return {status = "approved"}
    end
    if view.state == "decided" then return {status = "refused", code = "DENIED", message = "the person refused the " .. noun} end
    local reason = tostring(view.state)
    return {status = "refused", code = reason:upper(), message = "the request " .. reason .. " before a decision"}
end

-- status: the effect's reply as the agent's outcome. An uncertain or
-- unavailable effect stays approved so the owner worker can repeat the same
-- digest-bound effect; agent polling only reads status and recorded receipts.
function M.status(reply_raw: unknown, done: {[string]: boolean}, failed: string): Status
    local reply = bounds.object(reply_raw) or {}
    local receipt = bounds.object(reply.value) or {}
    local code, state = bounds.line(reply.code, 160), bounds.line(receipt.state, 80)
    local message = bounds.text(reply.message, 4096) or bounds.text(receipt.message, 4096)
    local replayed = reply.replayed == true
    if reply.ok == true and done[state or ""] then return {status = "applied", state = state, message = message, replayed = replayed} end
    if reply.ok ~= true and (code == "UNCERTAIN" or code == "UNAVAILABLE" or code == "NOT_FOUND") then
        return {status = "approved", code = code, message = message, replayed = replayed}
    end
    return {status = "failed", code = code or "FAILED", state = state, message = message or failed, replayed = replayed}
end

-- effect_result: keep the status receipt the agent needs without copying the
-- effect's own output, such as package definitions, into durable records.
function M.effect_result(reply_raw: unknown, done: {[string]: boolean}): Object
    local reply = bounds.object(reply_raw) or {}
    local outcome = M.status(reply_raw, done, "")
    local applied = outcome.status == "applied"
    local message = outcome.message ~= "" and outcome.message or nil
    local result: Object = {ok = applied, replayed = outcome.replayed, message = message}
    if not applied then result.code = bounds.line(reply.code, 160) or "FAILED" end
    local state = bounds.line((bounds.object(reply.value) or {}).state, 80)
    if state then result.value = {state = state, message = message} end
    return result
end

return M

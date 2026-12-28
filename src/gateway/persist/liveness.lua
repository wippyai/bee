-- MIT. Whether a gateway binding is live, decided from recorded state alone: it
-- is not revoked and not expired, and a binding that a placement
-- attempt backs has that attempt connected and never stopped. A stop that was
-- asked for, or the exit of the agent, stays recorded on the attempt, so a
-- binding does not come back when its stopped attempt is later uncertain. A
-- binding that names no placement attempt lives until its expiry, so one
-- without an expiry is not live.
-- A seal is not part of the rule: it ends intake and keeps the credentials.
-- What takes something new from a binding (a hook, a call, a grant, a name)
-- also requires that it is not sealed.
-- condition and live are the two forms of the rule; liveness_test proves that
-- they agree.
local time = require("time")
local bounds = require("bounds")
local clock = require("clock")
local M = {}
type Facts = {revoked: boolean, sealed: boolean, placement_backed: boolean, expires_at: string?, attempt_state: string?,
    attempt_stopped: boolean}
-- The states in which an attempt's connection stands. Any other recorded value
-- ends it.
local CONNECTED: {string} = {"intended", "starting", "running", "uncertain"}
-- stopped is, on a bee_attempts row named a, that the attempt was asked to
-- stop or its agent ended.
M.stopped = "(a.stop_reason IS NOT NULL OR a.exit_source IS NOT NULL)"
-- connected is the rule on the bee_attempts row named a that backs a binding.
M.connected = "a.execution_state IN ('" .. table.concat(CONNECTED, "', '") .. "') AND NOT " .. M.stopped
-- An expiry is a time as the store writes it; SQLite answers that form for a
-- value only when the value already has it.
local EXPIRY = "(b.expires_at IS NULL OR (b.expires_at IS strftime('%Y-%m-%dT%H:%M:%fZ', julianday(b.expires_at)) AND b.expires_at > ?))"
-- condition is the rule on a bee_gateway_bindings row named b. Its one
-- parameter is the present time. It is never NULL, so it can be negated.
M.condition = "b.revoked_at IS NULL AND " .. EXPIRY .. " AND CASE b.placement_backed " ..
    "WHEN 1 THEN EXISTS (SELECT 1 FROM bee_attempts a WHERE a.attempt_id = b.attempt_id AND " .. M.connected .. ") " ..
    "WHEN 0 THEN b.expires_at IS NOT NULL ELSE 0 END"
-- intake is the condition on a binding that still takes something new.
M.intake = M.condition .. " AND b.sealed_at IS NULL"
-- facts reads what the rule needs from a binding row joined with the state of
-- its attempt as attempt_state and attempt_stopped. A row without recorded
-- provenance has none.
function M.facts(row: {[string]: unknown}): Facts?
    local backed = bounds.count(row.placement_backed)
    if backed ~= 0 and backed ~= 1 then return nil end
    local expires_at = row.expires_at
    if expires_at ~= nil and type(expires_at) ~= "string" then return nil end
    return {revoked = row.revoked_at ~= nil, sealed = row.sealed_at ~= nil, placement_backed = backed == 1,
        expires_at = expires_at, attempt_state = bounds.text(row.attempt_state, 40),
        attempt_stopped = row.attempt_stopped == 1}
end
-- held is the rule without the passing of time: whether the binding can still
-- be used before its expiry, and why not.
function M.held(facts: Facts): (boolean, string)
    if facts.revoked then return false, "binding is revoked" end
    if facts.expires_at ~= nil and not clock.parse(facts.expires_at) then return false, "binding expiry is corrupt" end
    if facts.placement_backed then
        if facts.attempt_stopped or not bounds.member(facts.attempt_state or "", CONNECTED) then return false, "the attempt of this binding ended" end
    elseif facts.expires_at == nil then
        return false, "binding names no attempt and no expiry"
    end
    return true, ""
end
function M.live(facts: Facts, now: time.Time): (boolean, string)
    local held, reason = M.held(facts)
    if not held then return false, reason end
    if facts.expires_at == nil then return true, "" end
    local expires = clock.parse(facts.expires_at)
    if not expires or not now:before(expires) then return false, "binding has expired" end
    return true, ""
end
return M

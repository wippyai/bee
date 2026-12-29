-- MIT. Binding liveness from recorded state: unrevoked, unexpired, and for a
-- placement binding a connected attempt never stopped, so a stopped attempt stays
-- dead. A binding without a placement attempt needs an expiry. A seal ends intake
-- and keeps credentials: taking anything new also requires no seal. condition and
-- live are the two forms of the rule; liveness_test proves they agree.
local time = require("time")
local bounds = require("bounds")
local clock = require("clock")
local M = {}
type Facts = {revoked: boolean, sealed: boolean, placement_backed: boolean, expires_at: string?, attempt_state: string?,
    attempt_stopped: boolean}
-- Recorded states with a standing connection.
local CONNECTED: {string} = {"intended", "starting", "running", "uncertain"}
-- On a bee_attempts row a: asked to stop or the agent ended.
M.stopped = "(a.stop_reason IS NOT NULL OR a.exit_source IS NOT NULL)"
M.connected = "a.execution_state IN ('" .. table.concat(CONNECTED, "', '") .. "') AND NOT " .. M.stopped
-- SQLite echoes a time value only when it already has the store's format.
local EXPIRY = "(b.expires_at IS NULL OR (b.expires_at IS strftime('%Y-%m-%dT%H:%M:%fZ', julianday(b.expires_at)) AND b.expires_at > ?))"
-- On a bindings row b; one parameter, the present time. Always boolean, so negatable.
M.condition = "b.revoked_at IS NULL AND " .. EXPIRY .. " AND CASE b.placement_backed " ..
    "WHEN 1 THEN EXISTS (SELECT 1 FROM bee_attempts a WHERE a.attempt_id = b.attempt_id AND " .. M.connected .. ") " ..
    "WHEN 0 THEN b.expires_at IS NOT NULL ELSE 0 END"
M.intake = M.condition .. " AND b.sealed_at IS NULL"
-- Facts from a binding row with attempt_state and attempt_stopped; nil without
-- recorded provenance.
function M.facts(row: {[string]: unknown}): Facts?
    local backed = bounds.count(row.placement_backed)
    if backed ~= 0 and backed ~= 1 then return nil end
    local expires_at = row.expires_at
    if expires_at ~= nil and type(expires_at) ~= "string" then return nil end
    return {revoked = row.revoked_at ~= nil, sealed = row.sealed_at ~= nil, placement_backed = backed == 1,
        expires_at = expires_at, attempt_state = bounds.text(row.attempt_state, 40),
        attempt_stopped = row.attempt_stopped == 1}
end
-- Usable before expiry, or why not.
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

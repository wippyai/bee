-- MIT. The shown appearance: the confirmed one, or the latest choice in flight.
-- Announcements replace only the confirmed value.
local appearance = require("appearance")
type Choice = {confirmed: appearance.Preferences, pending: appearance.Preferences?, sequence: integer}
local M = {}

function M.new(confirmed: appearance.Preferences): Choice
    return {confirmed = confirmed, pending = nil, sequence = 0}
end

-- Returns the request sequence.
function M.request(choice: Choice, value: appearance.Preferences): integer
    choice.sequence = choice.sequence + 1
    choice.pending = value
    return choice.sequence
end

function M.announced(choice: Choice, value: appearance.Preferences)
    choice.confirmed = value
end

-- Ending the latest request restores the confirmed appearance.
function M.settled(choice: Choice, sequence: integer, applied: boolean)
    if sequence ~= choice.sequence then return end
    if applied and choice.pending then choice.confirmed = choice.pending end
    choice.pending = nil
end

function M.shown(choice: Choice): appearance.Preferences
    return choice.pending or choice.confirmed
end
return M

-- MIT. The attempt spec: digest and stored form.
local hash = require("hash")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
local configuration = require("configuration")
local types = require("types")
local M = {}
-- Covers everything but the executable measurement's version; its content digest is in.
function M.digest(spec: types.Spec): (string?, string?)
    local covered: {[string]: unknown} = {}
    for key, value in pairs(spec) do covered[key] = value end
    covered.delivery = nil
    if spec.executable then covered.executable = {revision = spec.executable.revision, kind = spec.executable.kind, digest = spec.executable.digest} end
    local encoded, encode_error = canonical.encode(covered)
    if not encoded then return nil, encode_error end
    local sum, hash_error = hash.sha256(encoded)
    if hash_error or not sum then return nil, "digest the launch spec" end
    return sum, nil
end
function M.encode(spec: types.Spec): (string?, string?)
    local stored: {[string]: unknown} = {}
    for key, value in pairs(spec) do if key ~= "configuration" then stored[key] = value end end
    local encoded, encode_error = json.encode(stored)
    if not encoded or encode_error then return nil, "spec is not encodable" end
    return encoded, nil
end
-- Answers only for the row naming the same attempt.
function M.decode(encoded: unknown, row: {[string]: unknown}): (types.Spec?, string?)
    if type(encoded) ~= "string" then return nil, "attempt spec is missing" end
    local stored = bounds.object(json.decode(encoded))
    if not stored or not bounds.object(stored.launch) or not bounds.array(stored.resources) then return nil, "attempt spec is unreadable" end
    if stored.attempt_id ~= row.attempt_id or stored.owner_id ~= row.owner_id or stored.action_id ~= row.action_id then
        return nil, "attempt spec identity differs from its row"
    end
    local delivery, delivery_error = configuration.decode_stored_delivery(stored.delivery)
    if not delivery then return nil, "attempt delivery: " .. tostring(delivery_error) end
    stored.delivery = delivery
    return stored :: types.Spec, nil
end
-- Every folder the attempt may reach, working and profile, with grant ids.
type Held = {grant_id: string, place: types.Place, file: types.ProfileGrant?}
function M.held(spec: types.Spec): {Held}
    local found: {Held} = {}
    for index, folder in ipairs(spec.resources) do found[#found + 1] = {grant_id = spec.attempt_id .. ":folder:" .. tostring(index), place = folder} end
    for index, file in ipairs(spec.profile_grants) do found[#found + 1] = {grant_id = spec.attempt_id .. ":file:" .. tostring(index), place = file, file = file} end
    return found
end
return M

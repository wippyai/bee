-- MIT. The spec of one attempt as its row keeps it: its digest and its
-- stored form.
local hash = require("hash")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
local configuration = require("configuration")
local types = require("types")
local M = {}
-- The digest covers everything the spec fixes except which version of the
-- executable file was measured; its content digest is covered.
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
    local encoded, encode_error = json.encode(spec)
    if not encoded or encode_error then return nil, "spec is not encodable" end
    return encoded, nil
end
-- The stored spec is placement's own record; it answers only for the row
-- that names the same attempt.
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
-- name says which grants a spec's folders will be, before they are written
-- with its attempt.
function M.name(spec: types.Spec)
    for index, folder in ipairs(spec.resources) do folder.grant_ref = spec.attempt_id .. ":folder:" .. tostring(index) end
    for index, file in ipairs(spec.profile_grants) do file.grant_ref = spec.attempt_id .. ":file:" .. tostring(index) end
end
return M

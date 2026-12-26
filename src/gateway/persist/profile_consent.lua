-- MIT. A saved profile revision's consent outlives the revision's replacement
-- for as long as a live binding's surface rests on it.
local json = require("json")
local grants = require("grants")
local bounds = require("bounds")
local clock = require("clock")
local binding_store = require("binding_store")
local M = {}

-- in_use reports whether a live binding's surface names the grant as its
-- authority.
function M.in_use(db: sql.DB | sql.Transaction, grant_id: string, now: integer): (boolean?, string?)
    local rows, err = db:query([[SELECT 1 AS found FROM bee_gateway_bindings b JOIN bee_gateway_surfaces s ON s.binding_id = b.binding_id
        WHERE json_extract(s.surface_json, '$.authority_grant_id') = ? AND ]] .. binding_store.LIVE .. " LIMIT 1",
        {grant_id, clock.stamp(now)})
    if not rows or err then return nil, "read binding consent use: " .. tostring(err) end
    return #rows > 0, nil
end

-- authorities lists the profile consent grants the bindings' surfaces name.
function M.authorities(db: sql.DB | sql.Transaction, binding_ids: {string}): ({string}?, string?)
    local found: {string} = {}
    for _, binding_id in ipairs(binding_ids) do
        local rows, err = db:query("SELECT surface_json FROM bee_gateway_surfaces WHERE binding_id = ?", {binding_id})
        if not rows or err then return nil, "read binding surface: " .. tostring(err) end
        local row = rows[1] and bounds.object(rows[1])
        local surface = row and type(row.surface_json) == "string" and bounds.object((json.decode(row.surface_json))) or nil
        local id = surface and bounds.id(surface.authority_grant_id)
        if id and not bounds.member(id, found) then found[#found + 1] = id end
    end
    return found, nil
end

local function revision(grant: grants.Grant): integer
    return bounds.integer(grant.metadata.profile_revision) or 0
end

-- release retires each named profile consent that a newer revision of the same
-- profile has replaced and no live binding rests on any more.
function M.release(db: sql.DB | sql.Transaction, grant_ids: {string}, actor: string): string?
    local now = clock.milliseconds()
    for _, id in ipairs(grant_ids) do
        local grant, read_error = grants.read(db, id)
        if read_error then return read_error end
        local profile = grant and bounds.id(grant.metadata.profile_id)
        if grant and profile and grant.domain == "profile_choices" and grants.state(grant, now) == "active" then
            local used, use_error = M.in_use(db, id, now)
            if used == nil then return use_error end
            if not used then
                local siblings, find_error = grants.find(db, {domain = "profile_choices", owner_node = grant.owner_node,
                    workspace_id = grant.workspace_id, metadata_key = "profile_id", metadata_value = profile, active = true})
                if not siblings then return find_error end
                local replaced = false
                for _, other in ipairs(siblings) do
                    if other.grant_id ~= id and revision(other) > revision(grant) then replaced = true end
                end
                if replaced then
                    local revoke_error = grants.revoke(db, grant, grant.revision, actor, now)
                    if revoke_error then return revoke_error end
                end
            end
        end
    end
    return nil
end
return M

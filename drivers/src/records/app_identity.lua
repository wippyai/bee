-- MIT. The application identity behind thread membership: definition within a
-- workspace, plus the overlay owner for governed apps. Every instance of the app
-- is that member, so a reopened app keeps its threads.
local hash = require("hash")
local bounds = require("bounds")
local M = {}
M.PREFIX = "bee.application:"
M.MAX_DEFINITION_BYTES = 160
M.READABLE_BYTES = 48
M.DIGEST_BYTES = 24
type Stable = {id: string, workspace_id: string, definition_id: string, overlay_owner: string?}

local function workspace(value: unknown): string?
    if type(value) ~= "string" or #value ~= 32 or value:find("[^0-9a-f]") then return nil end
    return value
end

local function definition(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > M.MAX_DEFINITION_BYTES or value:find("%c") then return nil end
    return value
end

local function readable(definition_id: string): string
    local text = definition_id:gsub("[^A-Za-z0-9_.-]", "-"):sub(1, M.READABLE_BYTES)
    if text == "" then return "app" end
    return text
end

function M.stable(workspace_id: unknown, definition_id: unknown, overlay_owner: unknown?): Stable?
    local workspace = workspace(workspace_id)
    local definition = definition(definition_id)
    if not workspace or not definition then return nil end
    local owner = overlay_owner ~= nil and bounds.id(overlay_owner) or nil
    if overlay_owner ~= nil and not owner then return nil end
    local digest, digest_error = hash.sha256(workspace .. "\0" .. definition .. "\0" .. (owner or ""))
    if not digest or digest_error then return nil end
    local id = M.PREFIX .. workspace .. ":" .. readable(definition) .. "-" .. digest:sub(1, M.DIGEST_BYTES)
    if not bounds.id(id) or #id > bounds.MAX_ID_BYTES then return nil end
    return {id = id, workspace_id = workspace, definition_id = definition, overlay_owner = owner}
end

function M.trait(workspace_id: string, definition_id: string, overlay_owner: string?): string?
    local identity = M.stable(workspace_id, definition_id, overlay_owner)
    if not identity then return nil end
    local digest = hash.sha256(identity.id)
    if not digest then return nil end
    return "bee.application.trait:" .. readable(definition_id) .. "-" .. digest:sub(1, M.DIGEST_BYTES)
end

return M

-- SPDX-License-Identifier: MIT
-- Where paths stand to this node's private folders, answered under this
-- function's own policies so a caller needs no access to the state itself.
local bounds = require("bounds")
local system = require("system")
local private_paths = require("private_paths")

local function handle(raw: unknown): {[string]: unknown}
    local request = bounds.object(raw)
    local paths = request and bounds.dense_list(request.paths, 128, "paths") or nil
    if not request or not paths or bounds.fields(request, {"paths", "mask"})
        or (request.mask ~= nil and type(request.mask) ~= "boolean") then
        return {ok = false, error = "private state request is malformed"}
    end
    local cwd, cwd_error = system.process.cwd()
    if cwd_error or type(cwd) ~= "string" then return {ok = false, error = "the node's working folder is unavailable"} end
    local private, private_error = private_paths.node()
    if not private then return {ok = false, error = private_error} end
    local relations: {private_paths.Relation} = {}
    for index, item in ipairs(paths) do
        if type(item) ~= "string" or item == "" then return {ok = false, error = "private state request is malformed"} end
        local path = private_paths.absolute(item, cwd)
        local relation, relation_error = private_paths.relation(path, private, private_paths.EXECUTOR)
        if not relation then return {ok = false, error = relation_error} end
        if request.mask == true and not relation.inside and #relation.contains > 0 then
            local held, hold_error = private_paths.hold(path, relation.contains, private_paths.EXECUTOR)
            if not held then return {ok = false, error = hold_error} end
            relation.contains = held
        end
        relations[index] = relation
    end
    return {ok = true, relations = relations}
end

return {handle = handle}

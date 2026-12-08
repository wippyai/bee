-- MIT
local security = require("security")
local machines = require("machines")
local listing = require("listing")
local M = {}
type Object = {[string]: unknown}
-- list reads the other bees' Sessions the node's holder keeps, for the bees
-- the caller may reach, named by the machines the hive advertises.
function M.list(_raw: unknown): Object
    local names = machines.read()
    local read, read_error = listing.read()
    if not read then return {ok = false, error = tostring(read_error)} end
    local found: {Object} = {}
    for _, entry in ipairs(read) do
        if security.can("bee.sessions.remote", entry.node) then
            found[#found + 1] = {node = entry.node, machine = names[entry.node], workspace_id = entry.workspace_id, scope = entry.scope}
        end
    end
    table.sort(found, function(a: Object, b: Object): boolean return tostring(a.node) < tostring(b.node) end)
    return {ok = true, value = {items = found}}
end
return M

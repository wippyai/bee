-- SPDX-License-Identifier: MIT
-- Route entries map prefixes to node-local services.
local registry = require("registry")
local protocol = require("protocol")
local M = {}

type Found = {[string]: unknown}
type Find = (selector: {[string]: string}) -> ({Found}?, string?)

-- Prefix to service and prefixes claimed twice, which none serve.
function M.routes(find: Find?): ({[string]: string}?, string?, {string})
    local found: {[string]: string} = {}
    local claims: {[string]: {string}} = {}
    local entries, problem = (find or registry.find)({["meta.type"] = protocol.ROUTE})
    if not entries then return nil, tostring(problem or "registry find returned no entries"), {} end
    for _, entry in ipairs(entries) do
        local data: unknown = entry.data
        if type(data) == "table" and type(data.prefix) == "string" and type(data.name) == "string" then
            found[data.prefix] = data.name
            local claimed = claims[data.prefix] or {}
            claimed[#claimed + 1] = tostring(entry.id)
            claims[data.prefix] = claimed
        end
    end
    local conflicts: {string} = {}
    for prefix, claimed in pairs(claims) do
        if #claimed > 1 then
            found[prefix] = nil
            table.sort(claimed)
            conflicts[#conflicts + 1] = "Hive route prefix " .. prefix .. " is claimed by " .. table.concat(claimed, " and ")
        end
    end
    table.sort(conflicts)
    return found, nil, conflicts
end

return M

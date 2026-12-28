-- SPDX-License-Identifier: MIT
-- Searches every table of the node database, where thread records, session
-- projections, gateway state that tool replies are built from and sync events
-- are kept.
local sql = require("sql")
local M = {}
-- holding names the first table and column whose text contains part.
function M.holding(part: string): string?
    local db = assert(sql.get("bee:db"))
    local tables = assert(db:query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"))
    local found: string? = nil
    for _, item in ipairs(tables) do
        local name = tostring(item.name)
        for _, row in ipairs(assert(db:query("SELECT * FROM \"" .. name .. "\""))) do
            for column, value in pairs(row) do
                if not found and type(value) == "string" and value:find(part, 1, true) then found = name .. "." .. tostring(column) end
            end
        end
    end
    db:release()
    return found
end
return M

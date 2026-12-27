-- MIT. Creates the fresh baseline placement store; refuses any
-- pre-existing placement tables plainly without modifying or deleting files.
local schema = require("schema")

return require("migration").define(function()
    migration("Create the placement store", function()
        database("sqlite", function()
            up(function(db)
                local rows, query_error = db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND (name = 'bee_attempts' OR name GLOB 'bee_attempt_*' OR name GLOB 'bee_placement_*') ORDER BY name LIMIT 1")
                if query_error then error(query_error) end
                if rows and #rows > 0 then
                    error("Incompatible placement schema: table " .. tostring(rows[1].name) .. " already exists; the fresh baseline does not upgrade legacy placement stores or delete database files. Start fresh with a new state folder.")
                end
                for _, statement in ipairs(schema.STATEMENTS) do
                    local _, err = db:execute(statement)
                    if err then error(err) end
                end
            end)
            down(function(db)
                for _, name in ipairs(schema.TABLES) do
                    local _, err = db:execute("DROP TABLE IF EXISTS " .. name)
                    if err then error(err) end
                end
            end)
        end)
    end)
end)

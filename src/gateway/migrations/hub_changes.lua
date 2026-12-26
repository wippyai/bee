return require("migration").define(function()
    migration("Record approved Hub changes the gateway carries out", function()
        database("sqlite", function()
            up(function(db)
                local _, err = db:execute("CREATE TABLE bee_gateway_hub_changes (approval_id TEXT PRIMARY KEY, binding_id TEXT NOT NULL, kind TEXT NOT NULL CHECK (kind IN ('installation', 'publication')))")
                if err then error(err) end
            end)
            down(function(db)
                local _, err = db:execute("DROP TABLE bee_gateway_hub_changes")
                if err then error(err) end
            end)
        end)
    end)
end)

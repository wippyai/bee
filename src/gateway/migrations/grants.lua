return require("migration").define(function()
    migration("Reference the approval grant a gateway access receipt executes",function()
        database("sqlite",function()
            up(function(db)
                for _, statement in ipairs({
                    "ALTER TABLE bee_gateway_access_grants RENAME TO bee_gateway_access_receipts",
                    "ALTER TABLE bee_gateway_access_receipts ADD COLUMN grant_id TEXT REFERENCES bee_approval_grants(grant_id)",
                }) do
                    local _, err = db:execute(statement)
                    if err then error(err) end
                end
            end)
        end)
    end)
end)

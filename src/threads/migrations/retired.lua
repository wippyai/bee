-- MIT. Drop the thread tables no Threads operation uses: the cross-node
-- forwarding outbox.
local TABLES = {"bee_thread_inbox_outbox"}

return require("migration").define(function()
    migration("Drop the retired thread tables", function()
        database("sqlite", function()
            up(function(db)
                for _, name in ipairs(TABLES) do
                    local _, err = db:execute("DROP TABLE IF EXISTS " .. name)
                    if err then error(err) end
                end
            end)
        end)
    end)
end)

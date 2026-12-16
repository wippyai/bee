-- MIT. A desktop or window an agent asked for keeps who asked (opener) and the
-- key of the request, so the same request finds what the first one made, and
-- only that agent closes the window it opened.
return require("migration").define(function()
    migration("Desktops and kept instances name the agent request that made them", function()
        database("sqlite", function()
            up(function(db)
                for _, statement in ipairs({
                    "ALTER TABLE bee_node_desktops ADD COLUMN opener TEXT",
                    "ALTER TABLE bee_node_desktops ADD COLUMN request TEXT",
                    "CREATE UNIQUE INDEX bee_node_desktops_request ON bee_node_desktops (opener, request) WHERE request IS NOT NULL",
                    "ALTER TABLE bee_node_instances ADD COLUMN opener TEXT",
                    "ALTER TABLE bee_node_instances ADD COLUMN request TEXT",
                }) do
                    local _, err = db:execute(statement)
                    if err then error(err) end
                end
            end)
        end)
    end)
end)

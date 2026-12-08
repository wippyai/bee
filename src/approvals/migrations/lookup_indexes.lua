return require("migration").define(function()
    migration("Index the lookups a request's view makes of its decisions and grants", function()
        database("sqlite", function()
            up(function(db)
                for _, statement in ipairs({
                    "CREATE INDEX IF NOT EXISTS bee_approval_decisions_request ON bee_approval_decisions(approval_id, revision)",
                    "CREATE INDEX IF NOT EXISTS bee_approval_grants_request ON bee_approval_grants(approval_id)",
                    "CREATE INDEX IF NOT EXISTS bee_approval_grants_requester ON bee_approval_grants(owner_node, workspace_id, requester_id, domain)",
                }) do
                    local _, err = db:execute(statement)
                    if err then error(err) end
                end
            end)
        end)
    end)
end)

-- MIT. A remote test run stores the peer node it runs as. Runs an earlier
-- release stored name this node in that place instead, so they cannot be
-- authorised as their peer and are removed, completed ones and their results
-- included.
return require("migration").define(function()
    migration("Remove remote test runs that name no peer", function()
        database("sqlite", function()
            up(function(db)
                local _, err = db:execute([[
                    DELETE FROM bee_node_test_runs WHERE EXISTS (
                        SELECT 1 FROM json_each(bee_node_test_runs.plan_json)
                        WHERE json_extract(json_each.value, '$.hive.node') IS NOT NULL)
                ]])
                if err then error(err) end
            end)
        end)
    end)
end)

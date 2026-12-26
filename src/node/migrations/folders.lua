-- MIT. What each workspace calls its folders. The resource authority's
-- associations, grants and epochs are dropped with their data.
return require("migration").define(function()
    migration("Name workspace folders", function()
        database("sqlite", function()
            up(function(db)
                for _, name in ipairs({"bee_resource_grants", "bee_resource_epochs", "bee_resource_associations"}) do assert(db:execute("DROP TABLE IF EXISTS " .. name)) end
                assert(db:execute([[CREATE TABLE bee_node_folders (
                    workspace_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    root_ref TEXT NOT NULL,
                    subpath TEXT NOT NULL,
                    access TEXT NOT NULL CHECK (access IN ('read', 'write')),
                    PRIMARY KEY (workspace_id, name)
                )]]))
            end)
            down(function(db) assert(db:execute("DROP TABLE IF EXISTS bee_node_folders")) end)
        end)
    end)
end)

-- MIT. What each workspace calls its folders.
return require("migration").define(function()
    migration("Name workspace folders", function()
        database("sqlite", function()
            up(function(db)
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

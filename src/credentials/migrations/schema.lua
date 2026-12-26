-- MIT. The workspace's named credential sources, the values a person entered,
-- sealed by the node encryption key, and the configuration files a person
-- admitted. No table holds a secret in the clear.
return require("migration").define(function()
    migration("Create the credential schema", function()
        database("sqlite", function()
            up(function(db)
                assert(db:execute([[CREATE TABLE bee_secret_sources (
                    workspace_id TEXT NOT NULL,
                    name TEXT NOT NULL,
                    revision INTEGER NOT NULL CHECK (revision > 0),
                    provider TEXT NOT NULL,
                    form TEXT NOT NULL CHECK (form IN ('environment', 'file')),
                    source_ref TEXT NOT NULL,
                    destination TEXT NOT NULL,
                    optional INTEGER NOT NULL CHECK (optional IN (0, 1)),
                    digest TEXT NOT NULL,
                    PRIMARY KEY (workspace_id, name)
                )]]))
                assert(db:execute("CREATE TABLE bee_secret_values (workspace_id TEXT NOT NULL, source_ref TEXT NOT NULL, ciphertext TEXT NOT NULL, PRIMARY KEY (workspace_id, source_ref))"))
                assert(db:execute([[CREATE TABLE bee_configuration_admissions (
                    workspace_id TEXT NOT NULL, provider TEXT NOT NULL, base_path TEXT NOT NULL,
                    source_path TEXT NOT NULL, digest TEXT NOT NULL, approval_id TEXT NOT NULL,
                    PRIMARY KEY (workspace_id, provider, base_path))]]))
            end)
            down(function(db)
                for _, name in ipairs({"bee_configuration_admissions", "bee_secret_values", "bee_secret_sources"}) do assert(db:execute("DROP TABLE IF EXISTS " .. name)) end
            end)
        end)
    end)
end)

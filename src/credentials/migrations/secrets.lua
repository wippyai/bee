-- MIT. The workspace's named credential sources and the values a person
-- entered, sealed by the node encryption key. Neither table holds a secret in
-- the clear. The tables of the credential projections are dropped.
local DROPPED = {"bee_credential_generations", "bee_credential_projections", "bee_credential_epochs", "bee_credential_definitions", "bee_credential_values"}
return require("migration").define(function()
    migration("Name credential sources and hold entered values", function()
        database("sqlite", function()
            up(function(db)
                for _, name in ipairs(DROPPED) do assert(db:execute("DROP TABLE IF EXISTS " .. name)) end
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
            end)
            down(function(db)
                for _, name in ipairs({"bee_secret_values", "bee_secret_sources"}) do assert(db:execute("DROP TABLE IF EXISTS " .. name)) end
            end)
        end)
    end)
end)

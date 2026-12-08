-- MIT. Person-entered key values, one sealed value per credential source. The
-- stored text is the encrypted value; no plaintext column exists.
return require("migration").define(function()
    migration("Hold person-entered credential values sealed by the node encryption key", function()
        database("sqlite", function()
            up(function(db)
                local _, err = db:execute([[CREATE TABLE bee_credential_values (
  source_ref TEXT PRIMARY KEY,
  sealed TEXT NOT NULL,
  updated_at TEXT NOT NULL
)]])
                if err then error(err) end
            end)
            down(function(db)
                local _, err = db:execute("DROP TABLE bee_credential_values")
                if err then error(err) end
            end)
        end)
    end)
end)

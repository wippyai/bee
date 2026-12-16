-- MIT. Why boot recovery left an installed application out of this start, so
-- the Library names the reason until a later start restores it.
return require("migration").define(function()
    migration("Record applications recovery left out", function()
        database("sqlite", function()
            up(function(db)
                local _, err = db:execute([[CREATE TABLE bee_governance_activation_left_out (
                    owner_node TEXT NOT NULL, workspace_id TEXT NOT NULL, overlay_owner TEXT NOT NULL,
                    intent_id TEXT NOT NULL, reason TEXT NOT NULL CHECK(length(CAST(reason AS BLOB)) BETWEEN 1 AND 8192),
                    PRIMARY KEY(owner_node, workspace_id, overlay_owner))]])
                if err then error(err) end
            end)
        end)
    end)
end)

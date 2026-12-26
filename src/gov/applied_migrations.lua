-- SPDX-License-Identifier: MIT
-- The body each application migration ran with. It outlives the installation,
-- as the application's database does.
local mig = require("migration")

local function define()
    return mig.define(function()
        migration("gov_applied_migrations", function()
            database("sqlite", function()
                up(function(db)
                    db:execute([[
CREATE TABLE IF NOT EXISTS gov_applied_migration (
    workspace TEXT NOT NULL,
    slot TEXT NOT NULL,
    id TEXT NOT NULL,
    checksum TEXT NOT NULL,
    PRIMARY KEY (workspace, slot, id)
)]])
                end)
                down(function(db) db:execute("DROP TABLE IF EXISTS gov_applied_migration") end)
            end)
        end)
    end)
end

return {run = define()}

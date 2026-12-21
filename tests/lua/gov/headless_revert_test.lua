-- SPDX-License-Identifier: MIT
-- Going back (G4) and headless revert: goes back when older artifact covers
-- applied migrations; refuses plainly when newer version ran migrations the
-- older artifact does not know.
local test = require("test")
local fixtures = require("fixtures")
local uuid = require("uuid")
local artifact = require("artifact")
local admission = require("admission")
local install = require("install")
local store = require("store")
local materialize = require("materialize")
local migrate = require("migrate")

local WS = string.rep("f", 32)

local function app_with_migrations(slot: string, version: string, migs: {{id: string, ordinal: integer, sql: string}}): artifact.Artifact
    local entries: {{[string]: unknown}} = {
        {id = "app." .. slot .. ":app", kind = "process.lua", meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "Back Demo", revision = version,
            instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"},
            capabilities = {{capability = "app.database", parameters = {name = "notes"}, reason = "Keep notes"}},
        }}, data = {source = "return {main = function() end}", method = "main", modules = {"funcs", "sql"}}},
    }
    for _, m in ipairs(migs) do
        entries[#entries + 1] = {
            id = "app." .. slot .. ":" .. m.id, kind = "function.lua",
            meta = {type = "migration", target_db = "notes", ordinal = m.ordinal, timestamp = "2026-12-16T00:00:0" .. tostring(m.ordinal) .. "Z"},
            data = {
                source = [[return require("migration").define(function()
                    migration("m", function()
                        database("sqlite", function()
                            up(function(db) assert(db:execute(]] .. string.format("%q", m.sql) .. [[)) end)
                        end)
                    end)
                end)]],
                method = "run", imports = {migration = "wippy.migration:migration"},
            },
        }
    end
    return assert((artifact.create(entries, {node = "local", component = "app." .. slot, version = version, maker = "test"})))
end

local function define_tests()
    test.describe("Back and headless revert migration guard", function()
        test.after_all(fixtures.registry_cleanup(true))
        test.it("goes back when older version covers every applied migration and refuses when newer added one", function()
            local slot_name = "hrev" .. assert(uuid.v4()):gsub("-", ""):sub(1, 8)
            local slot: admission.Slot = {workspace = WS, name = slot_name}
            local profile = assert((admission.profile_for(WS, slot_name, "local", {local_node = "local"})))
            local m1 = {id = "m1", ordinal = 1, sql = "CREATE TABLE IF NOT EXISTS items (id INTEGER PRIMARY KEY)"}
            local m2 = {id = "m2", ordinal = 2, sql = "ALTER TABLE items ADD COLUMN tag TEXT"}
            local v1 = app_with_migrations(slot_name, "1.0.0", {m1})
            local v2 = app_with_migrations(slot_name, "2.0.0", {m1})
            local v3 = app_with_migrations(slot_name, "3.0.0", {m1, m2})
            assert((artifact.save(v1))); assert((artifact.save(v2))); assert((artifact.save(v3)))
            local r1 = assert((admission.admission(v1, profile)))
            local r2 = assert((admission.admission(v2, profile)))
            local r3 = assert((admission.admission(v3, profile)))

            -- Apply v1 then v2 (same migration set): back succeeds.
            local ok_run, run_err = pcall(function()
                assert((materialize.provide_databases(profile.owner, r1.databases)))
                assert((store.save_databases(slot, r1.databases)))
                assert((migrate.run(v1, r1)))
                assert((materialize.apply(v1, r1, 1, "appr-1")))
                assert((store.cas_install(slot, 0, {
                    wanted_digest = v1.digest, set_wanted = true,
                    review = r1, set_review = true,
                    applied_digest = v1.digest, set_applied = true,
                    applied_review = r1, set_applied_review = true,
                })))
                assert((materialize.apply(v2, r2, 2, "appr-2")))
                assert((store.cas_install(slot, 1, {
                    wanted_digest = v2.digest, set_wanted = true,
                    review = r2, set_review = true,
                    applied_digest = v2.digest, set_applied = true,
                    applied_review = r2, set_applied_review = true,
                    previous_digest = v1.digest, set_previous = true,
                    previous_review = r1, set_previous_review = true,
                })))
                local back_ok, berr = install.choose({slot = slot, expected_generation = 2, operation = "back"})
                test.not_nil(back_ok, tostring(berr and berr.message))
                test.eq(assert(back_ok).install.applied_digest, v1.digest)

                -- Apply v3 (adds m2): going back to v1 must be refused plainly.
                assert((migrate.run(v3, r3)))
                assert((materialize.apply(v3, r3, 4, "appr-3")))
                assert((store.cas_install(slot, 3, {
                    wanted_digest = v3.digest, set_wanted = true,
                    review = r3, set_review = true,
                    applied_digest = v3.digest, set_applied = true,
                    applied_review = r3, set_applied_review = true,
                    previous_digest = v1.digest, set_previous = true,
                    previous_review = r1, set_previous_review = true,
                })))
                local refused, rerr = install.choose({slot = slot, expected_generation = 4, operation = "back"})
                test.is_nil(refused)
                test.eq(assert(rerr).code, "BLOCKED")
                test.contains(assert(rerr).message, "m2")
            end)
            assert((materialize.clear(profile.owner)))
            assert(ok_run, tostring(run_err))
        end)
    end)
end

return test.run_cases(define_tests)

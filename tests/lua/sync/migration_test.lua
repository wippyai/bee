-- MIT. Verifies the fresh sync baseline schema and plain refusal of
-- a database that holds sync tables without modifying or deleting them.
local test = require("test")
local sql = require("sql")
local funcs = require("funcs")
local schema = require("schema")
local DATABASE = "bee.tests.sync:migration_test_db"
local BASELINE = "bee.sync.migrations:sync"
local TABLES: {string} = {
    "bee_sync_distribution_cursors",
    "bee_sync_events",
    "bee_sync_feeds",
    "bee_sync_projection_migrations",
    "bee_sync_projections",
    "bee_sync_receipts",
    "bee_sync_replica_chunks",
    "bee_sync_replica_sources",
    "bee_sync_replica_transfers",
    "bee_sync_replica_versions",
}
local INDEXES: {string} = {
    "bee_sync_events_window",
    "bee_sync_projection_snapshot",
    "bee_sync_replica_chunks_order",
}
local function reset(): sql.DB
    local db = assert(sql.get(DATABASE))
    for _, name in ipairs(schema.TABLES) do assert(db:execute("DROP TABLE IF EXISTS " .. name)) end
    local rows = assert(db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'"))
    for _, row in ipairs(rows) do assert(db:execute("DROP TABLE " .. tostring(row.name))) end
    return db
end
local function run_baseline(): (unknown, unknown)
    return funcs.call(BASELINE, {target_db = "bee:db", database_id = DATABASE, direction = "up", id = BASELINE})
end
local function names(db: sql.DB, kind: string): {string}
    local rows = assert(db:query("SELECT name FROM sqlite_master WHERE type = ? AND name NOT LIKE 'sqlite_%' AND tbl_name <> '_migrations' ORDER BY name", {kind}))
    local found: {string} = {}
    for _, row in ipairs(rows) do found[#found + 1] = tostring(row.name) end
    return found
end
local function define_tests()
    test.describe("sync baseline migration", function()
        test.it("creates the baseline tables and indexes on a fresh database", function()
            local db = reset()
            db:release()
            local reply, err = run_baseline()
            assert(not err, tostring(err))
            assert(type(reply) == "table" and reply.status ~= "error", tostring(type(reply) == "table" and reply.error))
            db = assert(sql.get(DATABASE))
            test.eq(table.concat(names(db, "table"), " "), table.concat(TABLES, " "))
            test.eq(table.concat(names(db, "index"), " "), table.concat(INDEXES, " "))
            test.eq(assert(db:query("PRAGMA foreign_key_check"))[1], nil)
            db:release()
        end)
        test.it("refuses a database that holds sync tables and leaves it untouched", function()
            local db = reset()
            assert(db:execute("CREATE TABLE bee_sync_feeds (id TEXT PRIMARY KEY)"))
            assert(db:execute("INSERT INTO bee_sync_feeds VALUES ('keep-me')"))
            db:release()
            local reply, err = run_baseline()
            local failed = err ~= nil or (type(reply) == "table" and reply.status == "error")
            test.is_true(failed, "expected refusal")
            local detail = tostring(err or (type(reply) == "table" and reply.error))
            test.contains(detail, "Incompatible sync schema")
            test.contains(detail, "bee_sync_feeds")
            test.contains(detail, "Start fresh")
            db = assert(sql.get(DATABASE))
            test.eq(table.concat(names(db, "table"), " "), "bee_sync_feeds")
            test.eq(#names(db, "index"), 0)
            test.eq(assert(db:query("SELECT id FROM bee_sync_feeds"))[1].id, "keep-me")
            db:release()
        end)
        test.it("creates the baseline beside tables that only resemble its names", function()
            local db = reset()
            local lookalikes: {string} = {"beeXsync_x"}
            for _, name in ipairs(lookalikes) do assert(db:execute("CREATE TABLE " .. name .. " (id TEXT PRIMARY KEY)")) end
            db:release()
            local reply, err = run_baseline()
            assert(not err, tostring(err))
            assert(type(reply) == "table" and reply.status ~= "error", tostring(type(reply) == "table" and reply.error))
            db = assert(sql.get(DATABASE))
            for _, name in ipairs(lookalikes) do
                test.eq(#assert(db:query("SELECT name FROM sqlite_master WHERE name = ?", {name})), 1)
            end
            for _, name in ipairs(schema.TABLES) do
                test.eq(#assert(db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", {name})), 1)
            end
            db:release()
        end)
        test.it("down leaves no table or index of the baseline", function()
            local db = reset()
            db:release()
            for _, direction in ipairs({"up", "down"}) do
                local reply, err = funcs.call(BASELINE, {target_db = "bee:db", database_id = DATABASE, direction = direction, id = BASELINE})
                assert(not err, tostring(err))
                assert(type(reply) == "table" and reply.status ~= "error", tostring(type(reply) == "table" and reply.error))
            end
            db = assert(sql.get(DATABASE))
            test.eq(table.concat(names(db, "table"), " "), "")
            test.eq(table.concat(names(db, "index"), " "), "")
            db:release()
        end)
    end)
end
return test.run_cases(define_tests)

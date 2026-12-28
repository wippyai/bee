-- MIT. Verifies the fresh gateway baseline schema and plain refusal of
-- a database that holds gateway tables without modifying or deleting them.
local test = require("test")
local sql = require("sql")
local funcs = require("funcs")
local schema = require("schema")
local DATABASE = "bee.tests.gateway:migration_test_db"
local BASELINE = "bee.gateway.migrations:gateway"
local TABLES: {string} = {
    "bee_gateway_access_receipts",
    "bee_gateway_bindings",
    "bee_gateway_credentials",
    "bee_gateway_external_clients",
    "bee_gateway_hooks",
    "bee_gateway_hub_changes",
    "bee_gateway_listener",
    "bee_gateway_surfaces",
}
local INDEXES: {string} = {
    "bee_gateway_bindings_attempt",
    "bee_gateway_bindings_replay",
    "bee_gateway_bindings_workspace_live",
    "bee_gateway_bindings_workspace_name",
    "bee_gateway_external_workspace",
    "bee_gateway_hooks_occurrence",
    "bee_gateway_hooks_status",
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
    test.describe("gateway baseline migration", function()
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
            local provenance = assert(db:query("SELECT \"notnull\" AS required, dflt_value FROM pragma_table_info('bee_gateway_bindings') WHERE name = 'placement_backed'"))
            test.eq(#provenance, 1)
            test.eq(provenance[1].required, 1)
            test.is_nil(provenance[1].dflt_value)
            db:release()
        end)
        test.it("stores no binding that names neither a placement attempt nor an expiry", function()
            local db = reset()
            db:release()
            local reply, err = run_baseline()
            assert(not err, tostring(err))
            assert(type(reply) == "table" and reply.status ~= "error", tostring(type(reply) == "table" and reply.error))
            db = assert(sql.get(DATABASE))
            local function insert(id: string, backed: integer, expires_at: unknown): boolean
                local _, problem = db:execute("INSERT INTO bee_gateway_bindings (binding_id, subject, action_id, attempt_id, placement_backed, thread_id, owner_incarnation, carrier_epoch, tools_json, epoch, credential_generation, expires_at, created_at) " ..
                    "VALUES (?, 's', 'a', 't', ?, 'th', 1, 1, '[]', 1, 0, ?, '2026-10-01T00:00:00.000Z')", {id, backed, expires_at})
                return problem == nil
            end
            test.is_false(insert("unbounded", 0, sql.NULL))
            test.is_true(insert("expiring", 0, "2099-01-01T00:00:00.000Z"))
            test.is_true(insert("backed", 1, sql.NULL))
            db:release()
        end)
        test.it("refuses a database that holds gateway tables and leaves it untouched", function()
            local db = reset()
            assert(db:execute("CREATE TABLE bee_gateway_bindings (id TEXT PRIMARY KEY)"))
            assert(db:execute("INSERT INTO bee_gateway_bindings VALUES ('keep-me')"))
            db:release()
            local reply, err = run_baseline()
            local failed = err ~= nil or (type(reply) == "table" and reply.status == "error")
            test.is_true(failed, "expected refusal")
            local detail = tostring(err or (type(reply) == "table" and reply.error))
            test.contains(detail, "Incompatible gateway schema")
            test.contains(detail, "bee_gateway_bindings")
            test.contains(detail, "Start fresh")
            db = assert(sql.get(DATABASE))
            test.eq(table.concat(names(db, "table"), " "), "bee_gateway_bindings")
            test.eq(#names(db, "index"), 0)
            test.eq(assert(db:query("SELECT id FROM bee_gateway_bindings"))[1].id, "keep-me")
            db:release()
        end)
        test.it("creates the baseline beside tables that only resemble its names", function()
            local db = reset()
            local lookalikes: {string} = {"beeXgateway_x"}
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

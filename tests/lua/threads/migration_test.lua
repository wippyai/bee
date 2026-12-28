-- MIT. Verifies the fresh threads baseline schema and plain refusal of
-- a database that holds threads tables without modifying or deleting them.
local test = require("test")
local sql = require("sql")
local funcs = require("funcs")
local schema = require("schema")
local DATABASE = "bee.tests.threads:migration_test_db"
local BASELINE = "bee.threads.migrations:threads"
local TABLES: {string} = {
    "bee_session_hook_invocations",
    "bee_session_hook_originals",
    "bee_session_operations",
    "bee_session_trait_intervals",
    "bee_session_traits",
    "bee_session_turns",
    "bee_session_waits",
    "bee_session_work",
    "bee_session_work_cancellations",
    "bee_sessions",
    "bee_thread_actions",
    "bee_thread_app_alias",
    "bee_thread_app_alias_retirements",
    "bee_thread_carrier_events",
    "bee_thread_claim_batches",
    "bee_thread_commands",
    "bee_thread_deliveries",
    "bee_thread_dispatches",
    "bee_thread_heads",
    "bee_thread_inbox_epochs",
    "bee_thread_inbox_items",
    "bee_thread_members",
    "bee_thread_notices",
    "bee_thread_obligations",
    "bee_thread_owner",
    "bee_thread_projections",
    "bee_thread_records",
    "bee_thread_settlements",
    "bee_thread_subscription_pages",
    "bee_thread_subscriptions",
    "bee_thread_turns",
}
local INDEXES: {string} = {
    "bee_session_live_turn",
    "bee_session_operations_ref",
    "bee_session_trait_live",
    "bee_session_waits_session",
    "bee_session_work_queue",
    "bee_sessions_thread",
    "bee_sessions_workspace",
    "bee_thread_action_receipt",
    "bee_thread_app_alias_instance",
    "bee_thread_attempt_receipt",
    "bee_thread_heads_workspace",
    "bee_thread_inbox_sender",
    "bee_thread_live_delivery",
    "bee_thread_live_turn",
    "bee_thread_member_list",
    "bee_thread_notices_attempt",
    "bee_thread_notices_target",
    "bee_thread_notices_watcher",
    "bee_thread_obligations_recipient",
    "bee_thread_one_owner",
    "bee_thread_outstanding_page",
    "bee_thread_records_action",
    "bee_thread_records_kind",
    "bee_thread_subscription_identity",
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
    test.describe("threads baseline migration", function()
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
        test.it("gives sessions, their work and inbox items exactly their columns", function()
            local db = reset()
            db:release()
            local reply, err = run_baseline()
            assert(not err, tostring(err))
            assert(type(reply) == "table" and reply.status ~= "error", tostring(type(reply) == "table" and reply.error))
            db = assert(sql.get(DATABASE))
            local function columns(name: string): string
                local found: {string} = {}
                for _, row in ipairs(assert(db:query("SELECT name FROM pragma_table_info(?) ORDER BY cid", {name}))) do
                    found[#found + 1] = tostring(row.name)
                end
                return table.concat(found, " ")
            end
            test.eq(columns("bee_sessions"), "session_ref thread_id workspace_id owner_actor title state revision created_at updated_at "
                .. "route_json budget_started_at_ms provider_steps tool_calls tokens name")
            test.eq(columns("bee_session_work"), "work_ref session_ref workspace_id sequence revision phase input_json input_digest "
                .. "output_schema result_json operation_ref created_at sender_kind sender_id uncertainty_json")
            test.eq(columns("bee_thread_inbox_items"), "thread_id action_id inbox_sequence record_id payload_digest sender_actor "
                .. "sender_action_id sender_node_id sender_thread_id message_id state reply_thread_id reply_record_id")
            local created = assert(db:query("SELECT sql FROM sqlite_master WHERE name = 'bee_thread_inbox_items'"))
            test.contains(tostring(created[1].sql), "CHECK(state IN ('committed','replied'))")
            db:release()
        end)
        test.it("refuses a database that holds threads tables and leaves it untouched", function()
            for _, legacy in ipairs({"bee_thread_heads", "bee_sessions"}) do
                local db = reset()
                assert(db:execute("CREATE TABLE " .. legacy .. " (id TEXT PRIMARY KEY)"))
                assert(db:execute("INSERT INTO " .. legacy .. " VALUES ('keep-me')"))
                db:release()
                local reply, err = run_baseline()
                local failed = err ~= nil or (type(reply) == "table" and reply.status == "error")
                test.is_true(failed, "expected refusal for " .. legacy)
                local detail = tostring(err or (type(reply) == "table" and reply.error))
                test.contains(detail, "Incompatible threads schema")
                test.contains(detail, legacy)
                test.contains(detail, "Start fresh")
                db = assert(sql.get(DATABASE))
                test.eq(table.concat(names(db, "table"), " "), legacy)
                test.eq(#names(db, "index"), 0)
                test.eq(assert(db:query("SELECT id FROM " .. legacy))[1].id, "keep-me")
                db:release()
            end
        end)
        test.it("creates the baseline beside tables that only resemble its names", function()
            local db = reset()
            local lookalikes: {string} = {"beeXthread_x", "bee_sessionX"}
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

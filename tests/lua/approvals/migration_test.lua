-- MIT. Verifies the fresh approvals baseline schema and plain refusal of
-- incompatible approval stores without modifying or deleting them.
local test = require("test")
local sql = require("sql")
local funcs = require("funcs")
local guard = require("guard")
local schema = require("schema")
local DATABASE = "bee.tests.approvals:migration_test_db"
local BASELINE = "bee.approvals.migrations:approvals"
local TABLES: {string} = {
    "bee_approval_grant_uses",
    "bee_approval_grants",
    "bee_approval_requests",
}
local INDEXES: {string} = {
    "bee_approval_grants_request",
    "bee_approval_grants_requester",
    "bee_approval_grants_scope",
    "bee_approval_requests_changes",
    "bee_approval_requests_notices",
    "bee_approval_requests_pending",
    "bee_approval_requests_unannounced",
    "bee_approval_requests_workspace",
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
    test.describe("approvals baseline migration", function()
        test.it("creates the fresh baseline without bee_approval_decisions and enforces embedded decision constraints", function()
            local db = reset()
            db:release()
            local reply, err = run_baseline()
            assert(not err, tostring(err))
            assert(type(reply) == "table" and reply.status ~= "error", tostring(type(reply) == "table" and reply.error))
            db = assert(sql.get(DATABASE))
            test.eq(#assert(db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'bee_approval_decisions'")), 0)
            local indexed = assert(db:query("SELECT name FROM sqlite_master WHERE type = 'index' AND name IN ('bee_approval_grants_request','bee_approval_grants_requester')"))
            test.eq(#indexed, 2)
            test.eq(table.concat(names(db, "table"), " "), table.concat(TABLES, " "))
            test.eq(table.concat(names(db, "index"), " "), table.concat(INDEXES, " "))
            test.eq(assert(db:query("PRAGMA foreign_key_check"))[1], nil)
            local _, bad_version = db:execute([[INSERT INTO bee_approval_requests
                (approval_id,owner_node,workspace_id,requester_id,requester_key,request_digest,
                request_kind,policy,proposal_json,proposal_digest,prompt_json,response_schema_json,revision,state,
                expires_ms,expires_at,created_at,updated_at,contract_version,contract_json,reviewed_digest,effect_admission_ms,seq)
                VALUES ('v1','n','w','r','k1',?,'permission','p','{}',?,'{}','{}',1,'pending',1,'2026-10-01T00:00:00Z',
                '2026-10-01T00:00:00Z','2026-10-01T00:00:00Z',1,'{}',?,1,1)]],
                {string.rep("a", 64), string.rep("b", 64), string.rep("c", 64)})
            test.not_nil(bad_version)
            local _, pending_with_decision = db:execute([[INSERT INTO bee_approval_requests
                (approval_id,owner_node,workspace_id,requester_id,requester_key,request_digest,
                request_kind,policy,proposal_json,proposal_digest,prompt_json,response_schema_json,revision,state,
                decision_json,expires_ms,expires_at,created_at,updated_at,contract_version,contract_json,reviewed_digest,effect_admission_ms,seq)
                VALUES ('pd','n','w','r','k2',?,'permission','p','{}',?,'{}','{}',1,'pending','{}',1,'2026-10-01T00:00:00Z',
                '2026-10-01T00:00:00Z','2026-10-01T00:00:00Z',2,'{}',?,1,1)]],
                {string.rep("a", 64), string.rep("b", 64), string.rep("c", 64)})
            test.not_nil(pending_with_decision)
            local _, decided_without_decision = db:execute([[INSERT INTO bee_approval_requests
                (approval_id,owner_node,workspace_id,requester_id,requester_key,request_digest,
                request_kind,policy,proposal_json,proposal_digest,prompt_json,response_schema_json,revision,state,
                decision,decider_id,decided_at,expires_ms,expires_at,created_at,updated_at,contract_version,contract_json,reviewed_digest,effect_admission_ms,seq)
                VALUES ('dd','n','w','r','k3',?,'permission','p','{}',?,'{}','{}',2,'decided','approved','a',
                '2026-10-01T00:00:00Z',1,'2026-10-01T00:00:00Z','2026-10-01T00:00:00Z','2026-10-01T00:00:00Z',2,'{}',?,1,1)]],
                {string.rep("a", 64), string.rep("b", 64), string.rep("c", 64)})
            test.not_nil(decided_without_decision)
            db:release()
        end)
        test.it("refuses a legacy database with existing approval tables without deleting them", function()
            for _, legacy in ipairs({"bee_approval_decisions", "bee_approval_requests"}) do
                local db = reset()
                assert(db:execute("CREATE TABLE " .. legacy .. " (id TEXT PRIMARY KEY)"))
                assert(db:execute("INSERT INTO " .. legacy .. " VALUES ('keep-me')"))
                db:release()
                local reply, err = run_baseline()
                local failed = err ~= nil or (type(reply) == "table" and reply.status == "error")
                test.is_true(failed, "expected refusal for " .. legacy)
                local detail = tostring(err or (type(reply) == "table" and reply.error))
                test.contains(detail, "Incompatible approvals schema")
                test.contains(detail, legacy)
                test.contains(detail, "Start fresh with a new state folder.")
                db = assert(sql.get(DATABASE))
                test.eq(assert(db:query("SELECT id FROM " .. legacy))[1].id, "keep-me")
                db:release()
            end
        end)
        test.it("refuses a migration ledger referencing a retired approvals migration", function()
            local db = reset()
            assert(guard.record(db, "0.2.0", "old", {BASELINE, "bee.approvals.migrations:universal"}))
            assert(db:execute("INSERT INTO _migrations(id, description) VALUES ('bee.approvals.migrations:universal', 'retired')"))
            local problem = guard.check(db, "/isolated/person/bee", "0.3.0", {[BASELINE] = true})
            test.not_nil(problem)
            test.contains(tostring(problem), "bee.approvals.migrations:universal")
            test.contains(tostring(problem), "Bee refuses to start")
            db:release()
        end)
        test.it("creates the baseline beside tables that only resemble its names", function()
            local db = reset()
            local lookalikes: {string} = {"beeXapproval_x"}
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

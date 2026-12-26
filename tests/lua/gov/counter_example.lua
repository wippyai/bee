-- SPDX-License-Identifier: MIT
-- An application with a database, agent tools and a test, as an author writes
-- it from the guide.
local M = {}

type Object = {[string]: unknown}

M.DATABASE_NAME = "counts"
M.TITLE = "Counter"

M.MIGRATION_SOURCE = [[return require("migration").define(function()
    migration("Create counts", function()
        database("sqlite", function()
            up(function(db)
                local _, err = db:execute("CREATE TABLE counts (value INTEGER NOT NULL)")
                if err then error(err) end
            end)
            down(function(db)
                assert(db:execute("DROP TABLE IF EXISTS counts"))
            end)
        end)
    end)
end)]]

M.COUNTS_SOURCE = [[local funcs = require("funcs")
local sql = require("sql")
local function open_db()
    local raw, err = funcs.call("bee.gov:granted_resources", {})
    if err or type(raw) ~= "table" or raw.ok ~= true then error(tostring(err or "database grant unavailable")) end
    return assert(sql.get(raw.value.databases.counts))
end
local function record(args)
    local db = open_db()
    local v = tonumber(args and args.value) or 0
    local _, err = db:execute("INSERT INTO counts (value) VALUES (?)", {v})
    db:release()
    if err then return {ok = false, error = {code = "FAILED", message = tostring(err)}} end
    return {ok = true, value = {recorded = v}}
end
local function list()
    local db = open_db()
    local rows, err = db:query("SELECT value FROM counts ORDER BY rowid")
    db:release()
    if err then return {ok = false, error = {code = "FAILED", message = tostring(err)}} end
    local values = {}
    for index, row in ipairs(rows or {}) do values[index] = row.value end
    return {ok = true, value = {counts = values}}
end
return {record = record, list = list}]]

function M.database_example(): {Object}
    return {
        {
            id = "app.hello:app", kind = "process.lua",
            meta = {type = "bee.application", application = {
                api_version = 1, lifetime = "view", title = M.TITLE, revision = "1",
                instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                capabilities = {
                    {capability = "app.database", parameters = {name = M.DATABASE_NAME}, reason = "Store counts"},
                    {capability = "agent.tools", parameters = {tools = {"app.hello:count_record", "app.hello:count_list"}}, reason = "Offer counter tools"},
                },
            }},
            data = {source = "return {main = function() end}", method = "main", modules = {"funcs", "sql"}},
        },
        {
            id = "app.hello:create_counts", kind = "function.lua",
            meta = {type = "migration", target_db = M.DATABASE_NAME, ordinal = 1, timestamp = "2026-12-16T00:00:00Z"},
            data = {source = M.MIGRATION_SOURCE, method = "run", imports = {migration = "wippy.migration:migration"}},
        },
        {
            id = "app.hello:count_record", kind = "function.lua",
            meta = {type = "tool", llm_alias = "counter_record", llm_description = "Record one count",
                input_schema = '{"type":"object","properties":{"value":{"type":"integer"}},"required":["value"]}',
                output_schema = '{"type":"object"}'},
            data = {source = M.COUNTS_SOURCE, method = "record", modules = {"funcs", "sql"}},
        },
        {
            id = "app.hello:count_list", kind = "function.lua",
            meta = {type = "tool", llm_alias = "counter_list", llm_description = "List counts",
                input_schema = '{"type":"object","additionalProperties":false}',
                output_schema = '{"type":"object"}'},
            data = {source = M.COUNTS_SOURCE, method = "list", modules = {"funcs", "sql"}},
        },
    }
end

function M.test_example(): {Object}
    return {
        {
            id = "app.hello:counter_test", kind = "function.lua",
            meta = {type = "test", suite = "counter"},
            data = {source = "local test = require('test')\nreturn test.run_cases(function() test.describe('counter', function() test.it('ok', function() test.is_true(true) end) end) end)",
                method = "run", imports = {test = "wippy.test:test"}},
        },
    }
end

return M

-- MIT. The one liveness rule of a gateway binding, read through its SQL
-- condition and through its Lua predicate over every combination of its facts.
local test = require("test")
local sql = require("sql")
local time = require("time")
local liveness = require("liveness")
local clock = require("clock")
local DATABASE = "bee.tests.gateway:liveness_test_db"
local NOW = "2026-10-01T12:00:00.000Z"
local EXPIRIES: {{name: string, at: string?}} = {
    {name = "none"},
    {name = "future", at = "2026-10-01T12:00:00.001Z"},
    {name = "past", at = "2026-10-01T11:59:59.999Z"},
    {name = "now", at = NOW},
}
local MISSING = "row missing"
local STATES: {string} = {"intended", "starting", "running", "uncertain", "stopping", "exited", "start_failed", MISSING}
local CONNECTED: {[string]: boolean} = {intended = true, starting = true, running = true, uncertain = true}
-- What an attempt row records of a stop: the request to stop it, or the exit
-- of its agent.
local STOPS: {{name: string, reason: string?, exit: string?}} = {
    {name = "never stopped"},
    {name = "asked to stop", reason = "stop.requested: by the case"},
    {name = "agent ended", exit = "runner"},
}
local function open(): sql.DB
    local db = assert(sql.get(DATABASE))
    assert(db:execute("DROP TABLE IF EXISTS bee_gateway_bindings"))
    assert(db:execute("DROP TABLE IF EXISTS bee_attempts"))
    assert(db:execute("CREATE TABLE bee_gateway_bindings (binding_id TEXT PRIMARY KEY, attempt_id TEXT NOT NULL, placement_backed INTEGER NOT NULL, expires_at TEXT, revoked_at TEXT, sealed_at TEXT)"))
    assert(db:execute("CREATE TABLE bee_attempts (attempt_id TEXT PRIMARY KEY, execution_state TEXT NOT NULL, stop_reason TEXT, exit_source TEXT)"))
    for _, state in ipairs(STATES) do
        for _, stop in ipairs(STOPS) do
            if state ~= MISSING then
                assert(db:execute("INSERT INTO bee_attempts VALUES (?, ?, ?, ?)", {state .. ", " .. stop.name, state, stop.reason or sql.NULL, stop.exit or sql.NULL}))
            end
        end
    end
    return db
end
local function define_tests()
    test.describe("Gateway binding liveness", function()
        test.it("holds the same rule in its SQL condition and its Lua predicate", function()
            local db = open()
            local instant = assert(clock.parse(NOW))
            local expected: {[string]: boolean} = {}
            local open_for_intake: {[string]: boolean} = {}
            local cases = 0
            for _, expiry in ipairs(EXPIRIES) do
                for _, backed in ipairs({true, false}) do
                    for _, state in ipairs(STATES) do
                        for _, stop in ipairs(STOPS) do
                            for _, revoked in ipairs({false, true}) do
                                for _, sealed in ipairs({false, true}) do
                                    local attempt = state .. ", " .. stop.name
                                    local id = table.concat({expiry.name, backed and "placement" or "synthetic", attempt,
                                        revoked and "revoked" or "unrevoked", sealed and "sealed" or "unsealed"}, ", ")
                                    local unexpired = expiry.name == "future" or (expiry.name == "none" and backed)
                                    local connected = CONNECTED[state] == true and stop.name == "never stopped"
                                    expected[id] = not revoked and unexpired and (not backed or connected)
                                    open_for_intake[id] = expected[id] and not sealed
                                    assert(db:execute("INSERT INTO bee_gateway_bindings VALUES (?, ?, ?, ?, ?, ?)",
                                        {id, attempt, backed and 1 or 0, expiry.at or sql.NULL, revoked and NOW or sql.NULL, sealed and NOW or sql.NULL}))
                                    cases = cases + 1
                                end
                            end
                        end
                    end
                end
            end
            local selected: {[string]: boolean} = {}
            for _, row in ipairs(assert(db:query("SELECT b.binding_id FROM bee_gateway_bindings b WHERE " .. liveness.condition, {NOW}))) do
                selected[tostring(row.binding_id)] = true
            end
            local intake: {[string]: boolean} = {}
            for _, row in ipairs(assert(db:query("SELECT b.binding_id FROM bee_gateway_bindings b WHERE " .. liveness.intake, {NOW}))) do
                intake[tostring(row.binding_id)] = true
            end
            local rows = assert(db:query("SELECT b.*, a.execution_state AS attempt_state, (a.stop_reason IS NOT NULL OR a.exit_source IS NOT NULL) AS attempt_stopped FROM bee_gateway_bindings b LEFT JOIN bee_attempts a ON a.attempt_id = b.attempt_id"))
            test.eq(#rows, cases)
            for _, row in ipairs(rows) do
                local id = tostring(row.binding_id)
                local facts = assert(liveness.facts(row))
                local live, reason = liveness.live(facts, instant)
                test.eq(selected[id] == true, expected[id], "SQL: " .. id)
                test.eq(intake[id] == true, open_for_intake[id], "intake SQL: " .. id)
                test.eq(live and not facts.sealed, open_for_intake[id], "intake Lua: " .. id)
                test.eq(live, expected[id], "Lua: " .. id)
                test.eq(reason == "", expected[id], "reason: " .. id .. ": " .. reason)
            end
            db:release()
        end)
        test.it("reads no facts from a row without recorded provenance", function()
            test.is_nil(liveness.facts({binding_id = "b"}))
        end)
    end)
end
return test.run_cases(define_tests)

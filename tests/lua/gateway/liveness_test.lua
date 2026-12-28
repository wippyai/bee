-- MIT. The one liveness rule of a gateway binding, read through its SQL
-- conditions and through its Lua predicates over every combination of its
-- facts, the recorded values a binding can hold and those it must not.
local test = require("test")
local sql = require("sql")
local time = require("time")
local liveness = require("liveness")
local clock = require("clock")
local schema = require("schema")
local DATABASE = "bee.tests.gateway:liveness_test_db"
local NOW = "2026-10-01T12:00:00.000Z"
type Expiry = {name: string, at: string?, well_formed: boolean, ahead: boolean}
local EXPIRIES: {Expiry} = {
    {name = "none", well_formed = true, ahead = false},
    {name = "future", at = "2026-10-01T12:00:00.001Z", well_formed = true, ahead = true},
    {name = "past", at = "2026-10-01T11:59:59.999Z", well_formed = true, ahead = false},
    {name = "now", at = NOW, well_formed = true, ahead = false},
    {name = "empty", at = "", well_formed = false, ahead = false},
    {name = "not a time", at = "zzz", well_formed = false, ahead = false},
    {name = "over-long", at = "2999-01-01T00:00:00.000Z" .. string.rep("0", 64), well_formed = false, ahead = false},
    {name = "without milliseconds", at = "2999-01-01T00:00:00Z", well_formed = false, ahead = false},
    {name = "with an offset", at = "2999-01-01T00:00:00.000+01:00", well_formed = false, ahead = false},
    {name = "no such day", at = "2999-02-30T00:00:00.000Z", well_formed = false, ahead = false},
    {name = "no such hour", at = "2999-01-01T24:00:00.000Z", well_formed = false, ahead = false},
}
local MISSING = "row missing"
local STATES: {string} = {"intended", "starting", "running", "uncertain", "stopping", "exited", "start_failed",
    "paused", "Running", "running" .. string.rep("g", 40), MISSING}
local CONNECTED: {[string]: boolean} = {intended = true, starting = true, running = true, uncertain = true}
-- What an attempt row records of a stop: the request to stop it, or the exit
-- of its agent.
local STOPS: {{name: string, reason: string?, exit: string?}} = {
    {name = "never stopped"},
    {name = "asked to stop", reason = "stop.requested: by the case"},
    {name = "agent ended", exit = "runner"},
}
-- What a binding records of its provenance; only 1 and 0 say anything.
local PROVENANCE: {{name: string, value: unknown}} = {
    {name = "placement", value = 1},
    {name = "synthetic", value = 0},
    {name = "two", value = 2},
    {name = "text", value = "placement"},
}
local function open(): sql.DB
    local db = assert(sql.get(DATABASE))
    assert(db:execute("DROP TABLE IF EXISTS bee_gateway_bindings"))
    assert(db:execute("DROP TABLE IF EXISTS bee_attempts"))
    for _, statement in ipairs(schema.STATEMENTS) do
        if statement:find('CREATE TABLE "bee_gateway_bindings"', 1, true) then assert(db:execute(statement)) end
    end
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
local function selected(db: sql.DB, condition: string): {[string]: boolean}
    local found: {[string]: boolean} = {}
    for _, row in ipairs(assert(db:query("SELECT b.binding_id FROM bee_gateway_bindings b WHERE " .. condition, {NOW}))) do
        found[tostring(row.binding_id)] = true
    end
    return found
end
local function define_tests()
    test.describe("Gateway binding liveness", function()
        test.it("holds the same rule in its SQL conditions and its Lua predicates", function()
            local db = open()
            local instant = assert(clock.parse(NOW))
            local expected: {[string]: boolean} = {}
            local held: {[string]: boolean} = {}
            local open_for_intake: {[string]: boolean} = {}
            local cases = 0
            -- The rule also refuses what the store never accepts.
            assert(db:execute("PRAGMA ignore_check_constraints = ON"))
            local tx = assert(db:begin())
            for _, expiry in ipairs(EXPIRIES) do
                for _, provenance in ipairs(PROVENANCE) do
                    for _, state in ipairs(STATES) do
                        for _, stop in ipairs(STOPS) do
                            for _, revoked in ipairs({false, true}) do
                                for _, sealed in ipairs({false, true}) do
                                    local attempt = state .. ", " .. stop.name
                                    local id = table.concat({expiry.name, provenance.name, attempt,
                                        revoked and "revoked" or "unrevoked", sealed and "sealed" or "unsealed"}, ", ")
                                    local connected = CONNECTED[state] == true and stop.name == "never stopped"
                                    local backed = (provenance.name == "placement" and connected)
                                        or (provenance.name == "synthetic" and expiry.at ~= nil)
                                    held[id] = not revoked and expiry.well_formed and backed
                                    expected[id] = held[id] and (expiry.at == nil or expiry.ahead)
                                    open_for_intake[id] = expected[id] and not sealed
                                    assert(tx:execute("INSERT INTO bee_gateway_bindings (binding_id, subject, action_id, thread_id, owner_incarnation, carrier_epoch, tools_json, epoch, credential_generation, created_at, attempt_id, placement_backed, expires_at, revoked_at, sealed_at) " ..
                                        "VALUES (?, 's', 'a', 'th', 1, 1, '[]', 1, 0, '" .. NOW .. "', ?, ?, ?, ?, ?)",
                                        {id, attempt, provenance.value, expiry.at or sql.NULL, revoked and NOW or sql.NULL, sealed and NOW or sql.NULL}))
                                    cases = cases + 1
                                end
                            end
                        end
                    end
                end
            end
            assert(tx:commit())
            assert(db:execute("PRAGMA ignore_check_constraints = OFF"))
            local live_rows, intake_rows = selected(db, liveness.condition), selected(db, liveness.intake)
            local refused_rows = selected(db, "NOT (" .. liveness.intake .. ")")
            local rows = assert(db:query("SELECT b.*, a.execution_state AS attempt_state, (a.stop_reason IS NOT NULL OR a.exit_source IS NOT NULL) AS attempt_stopped FROM bee_gateway_bindings b LEFT JOIN bee_attempts a ON a.attempt_id = b.attempt_id"))
            test.eq(#rows, cases)
            for _, row in ipairs(rows) do
                local id = tostring(row.binding_id)
                local facts = liveness.facts(row)
                local live, usable, reason = false, false, "no facts"
                if facts then
                    live, reason = liveness.live(facts, instant)
                    usable = liveness.held(facts) == true
                end
                test.eq(live_rows[id] == true, expected[id], "SQL: " .. id)
                test.eq(intake_rows[id] == true, open_for_intake[id], "intake SQL: " .. id)
                test.eq(refused_rows[id] == true, not open_for_intake[id], "negated intake SQL: " .. id)
                test.eq(live, expected[id], "Lua: " .. id)
                test.eq(usable, held[id], "held: " .. id)
                test.eq(facts ~= nil and live and not facts.sealed, open_for_intake[id], "intake Lua: " .. id)
                test.eq(reason == "", expected[id], "reason: " .. id .. ": " .. reason)
            end
            db:release()
        end)
        test.it("holds a binding past its expiry, which live alone judges by time", function()
            local facts = assert(liveness.facts({placement_backed = 0, expires_at = "2026-10-01T11:00:00.000Z"}))
            test.is_true(liveness.held(facts) == true)
            local live, reason = liveness.live(facts, assert(clock.parse(NOW)))
            test.is_false(live)
            test.eq(reason, "binding has expired")
            facts.revoked = true
            local held, taken = liveness.held(facts)
            test.is_false(held)
            test.eq(taken, "binding is revoked")
        end)
        test.it("reads no facts from a row without recorded provenance or with an expiry that is no text", function()
            test.is_nil(liveness.facts({binding_id = "b"}))
            test.is_nil(liveness.facts({binding_id = "b", placement_backed = 1, expires_at = 4102444800}))
        end)
    end)
end
return test.run_cases(define_tests)

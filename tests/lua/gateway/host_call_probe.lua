-- MIT. One MCP call's reads of a stored surface: preparing it, its saved
-- consent and the call authority of one tool, under a scope that grants no
-- registry read.
local sql = require("sql")
local bounds = require("bounds")
local surface = require("surface")
local mcp = require("mcp")
local store = require("store")
local clock = require("clock")
local function run(input: {[string]: unknown}): {[string]: unknown}
    local stored = assert(bounds.object(input.surface))
    local tools = assert(bounds.ids(input.tools, true))
    local prepared, _, prepare_error = surface.prepare(stored, mcp.TOOLS, tools)
    local db = assert(sql.get("bee.tests.gateway:surface_test_db"))
    local tx = assert(db:begin())
    local consent = store.saved_consent(tx, "binding", string.rep("c", 32), stored, clock.milliseconds())
    local _, fault = store.call_authority(tx, "binding", string.rep("c", 32), stored, "docs", clock.milliseconds())
    tx:rollback()
    db:release()
    return {prepared = prepared ~= nil, prepare_error = prepare_error, consent = consent ~= nil, call = fault and fault.message}
end
return {run = run}

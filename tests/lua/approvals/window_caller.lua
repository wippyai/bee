-- MIT.
local schema = require("schema")
local service = require("service")
type Call = {actor: string, operation: string, request: unknown, at: integer}
local function run(call: Call): unknown
    local db = schema.open("bee.tests.approvals:test_db", "bee.approvals.migrations")
    local result = service.execute(db, call.actor, call.operation, call.request, call.at)
    db:release()
    return result
end
return {run = run}

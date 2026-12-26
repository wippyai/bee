-- MIT. Immutable fixture catalog with application metadata and capabilities.
local artifact = require("artifact")
local requirements = require("requirements")
local graph = require("graph")
local inspection = require("inspection")
local cases = require("cases")
local M = {}
type Object = {[string]: unknown}
local NS = "app.progress"
local ACCESS = [[
local funcs = require("funcs")
local sql = require("sql")
local M = {}
function M.open(): sql.DB
    local result, problem = funcs.call("bee.gov:granted_resources", {})
    assert(not problem, tostring(problem))
    assert(result.ok, "database grant is absent")
    return assert(sql.get(result.value.databases.progress))
end
return M
]]
local TOOL = [[
local access = require("access")
local function run(_arguments: unknown): {[string]: unknown}
    local db = access.open()
    local rows, problem = db:query("SELECT version FROM evidence ORDER BY version")
    db:release()
    assert(not problem, tostring(problem))
    return {ok = true, value = {migrations = rows}, error = nil}
end
return {run = run}
]]
local TEST = [[
local test = require("test")
local access = require("access")
local function define_tests()
    test.describe("progress database", function()
        test.it("sees both migrations under the application grant", function()
            local db = access.open()
            local rows, problem = db:query("SELECT version FROM evidence ORDER BY version")
            db:release()
            assert(not problem, tostring(problem))
            test.eq(#assert(rows), 2)
            test.eq(tonumber(rows[1].version), 1)
            test.eq(tonumber(rows[2].version), 2)
        end)
    end)
end
return test.run_cases(define_tests)
]]
local function migration(sql: string): string
    return [[return require("migration").define(function()
        migration("Progress schema", function()
            database("sqlite", function()
                up(function(db)
                    local _, problem = db:execute(]] .. string.format("%q", sql) .. [[)
                    assert(not problem, tostring(problem))
                end)
            end)
        end)
    end)]]
end
function M.entries(): {inspection.Entry}
    local entries: {inspection.Entry} = {
        {id = NS .. ":definition", kind = "ns.definition", meta = {title = "Progress"}, data = {}},
        {id = NS .. ":app", kind = "process.lua", meta = {type = "bee.application", application = {
            api_version = 1, title = "Progress", lifetime = "view", revision = "1", instance_policy = "singleton",
            restart_policy = "never", menus = {"bee.shell:apps_menu"}, capabilities = {
                {capability = "app.database", parameters = {name = "progress"}, reason = "Keep tasks"}}}},
            data = {source = 'local process = require("process")\nlocal function main() process.events():receive() end\nreturn {main = main}',
                method = "main", modules = {"process"}}},
        {id = NS .. ":title", kind = "ns.requirement", meta = {schema = {type = "string", minLength = 1, description = "Name in Apps"}},
            data = {default = "Progress", targets = {{entry = NS .. ":app", path = ".meta.application.title"}}}},
        {id = NS .. ":access", kind = "library.lua", meta = {}, data = {source = ACCESS, modules = {"funcs", "sql"}}},
    }
    local tools: {string} = {}
    for _, name in ipairs({"allocate", "assign", "create", "get", "report", "state", "tree", "updates"}) do
        local id = NS .. ":tool_" .. name
        tools[#tools + 1] = id
        entries[#entries + 1] = {id = id, kind = "function.lua", meta = {type = "tool", llm_alias = "progress_" .. name,
            llm_description = "Read progress migration evidence", input_schema = '{"type":"object","additionalProperties":false}'},
            data = {source = TOOL, method = "run", imports = {access = NS .. ":access"}}}
    end
    local listed = ((entries[2].meta :: {[string]: unknown}).application :: {[string]: unknown}).capabilities :: {unknown}
    listed[#listed + 1] = {capability = "agent.tools", parameters = {tools = tools}, reason = "Offer progress tools"}
    for ordinal, sql in ipairs({"CREATE TABLE evidence (version INTEGER NOT NULL)", "INSERT INTO evidence VALUES (1), (2)"}) do
        entries[#entries + 1] = {id = NS .. (ordinal == 1 and ":schema_migration" or ":evidence_migration"), kind = "function.lua",
            meta = {type = "migration", target_db = "progress", ordinal = ordinal,
                timestamp = "2026-10-0" .. tostring(ordinal) .. "T00:00:00Z"},
            data = {source = migration(sql), method = "run", imports = {migration = "wippy.migration:migration"}}}
    end
    for _, name in ipairs({"commands", "projection", "migration", "view"}) do
        entries[#entries + 1] = {id = NS .. ":" .. name .. "_test", kind = "function.lua",
            meta = {type = "app_test", suite = "progress"}, data = {source = TEST, method = "run",
                imports = {test = "wippy.test:test", access = NS .. ":access"}}}
    end
    return entries
end
local function package(component: string, version: string, content: {{[string]: unknown}}, metadata: Object?): (inspection.Inspection?, string?)
    local entries = content :: {inspection.Entry}
    local measured, problem = artifact.create(entries, {node = "hub", component = component, version = version, maker = "hub"})
    if not measured then return nil, problem and problem.message end
    local holes, invalid = requirements.read(entries, {})
    if not holes then return nil, invalid end
    return {component = component, version = version, digest = measured.digest, entries = entries, requirements = holes,
        next_offset = nil, eof = true, metadata = metadata}, nil
end
-- attacks serves each hostile application as one version of bee/attack and
-- each hostile library as one of acme/attack, whose 1.1.0 is
-- legitimate and whose 1.2.0 asks for broad authority.
local function attacks(): graph.Source
    return {versions = function(component: string, _page: integer): ({string}?, boolean?, string?)
        if component == "acme/dependency" then return {"1.0.0"}, false, nil end
        return nil, nil, "fixture catalog resolves exact versions of " .. component
    end, artifact = function(component: string, version: string): (inspection.Inspection?, string?)
        if component == "acme/dependency" then
            return package(component, version, {{id = "acme.dependency:main", kind = "registry.entry", meta = {}, data = {value = "x"}},
                {id = "acme.dependency:contract", kind = "contract.definition", meta = {}, data = {methods = {{name = "call"}}}}})
        end
        if component == "acme/attack" and version == "1.1.0" then return package(component, version, (cases.library())) end
        if component == "acme/attack" and version == "1.2.0" then return package(component, version, (cases.broad())) end
        local application = component == "bee/attack"
        local list = application and cases.applications("app.attack") or cases.libraries()
        local case = list[tonumber(version:match("^1%.0%.(%d+)$")) or 0]
        if not case then return nil, "fixture catalog has no " .. component .. "@" .. version end
        return package(component, version, case.entries, application and {type = "application"} or nil)
    end}
end
function M.source(target: string): graph.Source?
    if target == "bee/attack" or target == "acme/attack" then return attacks() end
    if target ~= "bee/progress" then return nil end
    return {versions = function(component: string, _page: integer): ({string}?, boolean?, string?)
        if component ~= "bee/progress" then return nil, nil, "fixture catalog has no module " .. component end
        return {"1.0.0"}, false, nil
    end, artifact = function(component: string, version: string): (inspection.Inspection?, string?)
        if component ~= "bee/progress" or (version ~= "1.0.0" and version ~= "2.0.0") then return nil, "fixture catalog has no version" end
        local entries = M.entries()
        if version == "2.0.0" then
            entries[#entries + 1] = {id = NS .. ":label", kind = "ns.requirement", meta = {schema = {type = "string"}}, data = {targets = {{entry = NS .. ":app", path = ".meta.description"}}}}
        end
        local measured = assert((artifact.create(entries, {node = "hub", component = component, version = version, maker = "hub"})))
        return {component = component, version = version, digest = measured.digest, entries = entries,
            requirements = assert(requirements.read(entries, {})), next_offset = nil, eof = true,
            metadata = {type = "application"}}, nil
    end}
end
return M

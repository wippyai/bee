-- SPDX-License-Identifier: MIT
-- A library keeps its data in one database the host provides for it alone: its
-- requirements take that database, its migrations run only there, and the
-- database outlives the library.
local test = require("test")
local json = require("json")
local bounds = require("bounds")
local registry = require("registry")
local security = require("security")
local funcs = require("funcs")
local sql = require("sql")
local uuid = require("uuid")
local libraries = require("libraries")
local requirements = require("requirements")
local graph = require("graph")
local plan = require("plan")
local admission = require("admission")
local store = require("store")
local installation = require("installation")
local own_data = require("own_data")
type Object = {[string]: unknown}

local function database_of(component: string): string return admission.library_database(component).id end

-- published serves the published definitions of Wippy's libraries.
local function published(): (graph.Source, {[string]: any})
    local packages: any = json.decode(libraries.encoded)
    local by_name: {[string]: any} = {}
    for _, item in ipairs(packages) do by_name[item.component] = item end
    return {versions = function(component: string, _page: integer): ({string}?, boolean?, string?)
        if component == "wippy/migration" then return {"0.3.21"}, false, nil end
        local found = by_name[component]
        if not found then return nil, nil, "no package " .. component end
        return {found.version}, false, nil
    end, artifact = function(component: string, version: string): (any, string?)
        local found = by_name[component]
        local entries = found and found.entries or {}
        return {component = component, version = version, digest = string.rep("a", 64), entries = entries,
            requirements = assert(requirements.read(entries, {})), next_offset = nil, eof = true}, nil
    end}, by_name
end

local function planned(component: string, parameters: {requirements.Parameter}): plan.Prepared
    local snapshot = assert(registry.snapshot())
    local source, by_name = published()
    local request = assert(plan.decode({action = "install", component = component, version = by_name[component].version,
        parameters = parameters, migration_policy = "up"}))
    local prepared, problem = plan.prepare(assert(snapshot:state()), math.floor(snapshot:version():id()), request, source, nil, database_of)
    if not prepared then error(tostring(problem)) end
    return prepared
end

local HOST: {requirements.Parameter} = {{name = "wippy.llm:process_host", value = "bee:workers"}}

-- judged admits what a plan installs beside the node's own entries.
local function judged(prepared: plan.Prepared, component: string): (string, string)
    local changes: {[string]: string} = {}
    for _, item in ipairs(prepared.plan.modules) do changes[item.component] = item.change end
    local broad, refusal = admission.libraries(assert(assert(registry.snapshot()):state()).entries :: {unknown}, prepared.resolved.packages :: any, changes, component)
    return broad and "admitted" or assert(refusal).code, refusal and refusal.message or ""
end

local function step(id: string, target: string, body: string, timestamp: string): Object
    return {id = id, kind = "function.lua", meta = {type = "migration", target_db = target, timestamp = timestamp},
        data = {method = "run", imports = {migration = "wippy.migration:migration"},
            source = 'return require("migration").define(function() migration("Step", function() database("sqlite", function() up(function(db) '
                .. body .. ' end) end) end) end)'}}
end

-- called asks for a library's data under the named policies alone.
local function called(policies: {string}, request: Object): Object
    local held: {security.Policy} = {}
    for _, id in ipairs(policies) do held[#held + 1] = assert(security.policy(id)) end
    local scope = security.new_scope(held)
    local raw, err = funcs.new():with_actor(assert(security.new_actor("bee.tests.gov.hub"))):with_scope(scope):call("bee.gov:library_data", request)
    if err then error(tostring(err)) end
    return assert(bounds.object(raw))
end

local function hub(request: Object): Object
    return called({"bee.hub.security:execution_policy", "bee.hub.security:library_data_policy"}, request)
end

local function tables(database: string): string
    local db = assert(sql.get(database))
    local rows = assert(db:query("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"))
    db:release()
    local names: {string} = {}
    for _, row in ipairs(rows) do names[#names + 1] = tostring(row.name) end
    return table.concat(names, ",")
end

local function define_tests()
    test.describe("A library's own database", function()
        test.it("binds the database of Wippy's own libraries, admits them and shows the person what they keep", function()
            for component, migrations in pairs({["wippy/embeddings"] = 1, ["wippy/usage"] = 3}) do
                local prepared = planned(component, HOST)
                local id = database_of(component)
                test.eq(#prepared.plan.missing, 0, component)
                test.eq(#prepared.plan.databases, 1)
                test.eq(prepared.plan.databases[1].id, id)
                test.eq(#prepared.plan.databases[1].migrations, migrations)
                test.eq(#prepared.plan.bound, 1)
                test.eq(prepared.plan.bound[1].value, id)
                for _, migration in ipairs(prepared.plan.migrations) do test.eq(migration.target_db, id) end
                local verdict, problem = judged(prepared, component)
                test.eq(verdict .. problem, "admitted")
                local proposal, prompt = installation.proposal(prepared.plan, {binding_id = "b", thread_id = "t", action_id = "a", attempt_id = "x"})
                local payload = assert(bounds.object(assert(proposal).payload))
                test.eq(#assert(own_data.items(payload.databases)), 1)
                test.eq(#(payload.migrations :: {unknown}), 0)
                test.contains(tostring(prompt), "Keeps its own database, which stays after removal (" .. tostring(migrations) .. (migrations == 1 and " migration)" or " migrations)"))
            end
            test.neq(database_of("wippy/usage"), database_of("wippy/embeddings"))
        end)

        test.it("refuses a value that names Bee's database or another library's", function()
            for _, value in ipairs({"bee:db", database_of("wippy/embeddings")}) do
                local prepared = planned("wippy/usage", {HOST[1], {name = "wippy.usage:target_db", value = value}})
                local code, message = judged(prepared, "wippy/usage")
                test.is_true(code == "MIGRATION_TARGET_DENIED" or code == "AUTHORITY_DENIED", code)
                test.contains(message, value)
            end
        end)

        test.it("runs a library's migrations in its database alone, once, and keeps the data", function()
            local name = "lib" .. (assert(uuid.v7()):gsub("%-", "")):sub(-8)
            local component, ns = "acme/" .. name, "acme." .. name
            local id = database_of(component)
            local before = tables("bee:db")
            local helper: Object = {id = ns .. ":rows", kind = "library.lua", meta = {}, data = {source = 'return {make = "CREATE TABLE kept (value TEXT)"}'}}
            local first = step(ns .. ":first", id, 'local _, problem = db:execute(require("rows").make) assert(not problem, tostring(problem))', "2026-01-01T00:00:00Z")
            assert(bounds.object(assert(bounds.object(first.data)).imports)).rows = ns .. ":rows"
            local entries: {Object} = {first, helper}
            local ran = hub({operation = "migrate", component = component, entries = entries})
            test.eq(ran.ok, true, json.encode(ran.error or {}))
            test.contains(tables(id), "kept")
            test.eq(tables("bee:db"), before)
            test.eq(table.concat(assert(bounds.object(hub({operation = "applied", component = component}).value)).migrations :: {string}, ","), ns .. ":first")
            -- The stage is gone, the database stays installed and holds its data.
            test.is_nil((registry.get(ns .. ":first")))
            test.not_nil((registry.get(id)))
            local db = assert(sql.get(id)); assert(db:execute("INSERT INTO kept VALUES ('one')")); db:release()
            test.eq(hub({operation = "migrate", component = component, entries = entries}).ok, true)
            db = assert(sql.get(id)); test.eq(#assert(db:query("SELECT value FROM kept")), 1); db:release()
            test.eq(assert(store.get_databases({workspace = admission.LIBRARY_WORKSPACE, name = "hub:" .. component}))[1].id, id)

            -- A failing migration says why and leaves no stage; one changed after
            -- it ran, or aimed elsewhere, does not run.
            entries[3] = step(ns .. ":second", id, 'error("no such luck")', "2026-01-02T00:00:00Z")
            local failed = hub({operation = "migrate", component = component, entries = entries})
            test.eq(failed.ok, false)
            test.contains(tostring(assert(bounds.object(failed.error)).message), "no such luck")
            test.is_nil((registry.get(ns .. ":second")))
            entries[3] = nil
            entries[1] = step(ns .. ":first", id, "return true", "2026-01-01T00:00:00Z")
            test.eq(assert(bounds.object(hub({operation = "migrate", component = component, entries = entries}).error)).code, "APPLIED_MIGRATION_CHANGED")
            for _, target in ipairs({"bee:db", database_of("acme/other")}) do
                local aimed = hub({operation = "migrate", component = component, entries = {step(ns .. ":third", target, "return true", "2026-01-03T00:00:00Z")}})
                test.eq(assert(bounds.object(aimed.error)).code, "DATABASE_DENIED")
            end
            -- The migration's scope opens no database but the library's.
            local reaching = step(ns .. ":reach", id, 'local other, refused = require("sql").get("bee:db") assert(not other, "opened Bee\'s database") error(tostring(refused))', "2026-01-04T00:00:00Z")
            assert(bounds.object(reaching.data)).modules = {"sql"}
            test.contains(tostring(assert(bounds.object(hub({operation = "migrate", component = component, entries = {entries[2], reaching}}).error)).message), "not allowed to access database: bee:db")
            test.eq(tables("bee:db"), before)
            local changes = assert(registry.snapshot()):changes()
            assert(changes:delete(id))
            assert(changes:apply())
        end)

        test.it("answers the Hub alone", function()
            local refused = called({"bee.hub.security:library_data_policy"}, {operation = "applied", component = "acme/any"})
            test.eq(refused.ok, false)
            test.eq(assert(bounds.object(refused.error)).code, "DENIED")
        end)
    end)
end
return test.run_cases(define_tests)

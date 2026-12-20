-- SPDX-License-Identifier: MIT
-- Destination authoring guide: index, focused sections, worked examples, and
-- human delivery steps.
local json = require("json")
local admission = require("admission")

local M = {}

type Object = {[string]: unknown}

M.OVERLAY_ID = "hello"
M.NAMESPACE = "app.hello"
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

local STARTER_EXAMPLE: {Object} = {
    {
        id = "app.hello:app", kind = "process.lua",
        meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "Hello", revision = "1",
            instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
        }},
        data = {source = "local tty = require('tty')\nlocal function main() tty.start() end\nreturn {main = main}", method = "main", modules = {"tty"}},
    },
}

local HIVE_SDK_MANIFEST: {Object} = {
    {id = "app.testsdk:app", kind = "process.lua", meta = {type = "bee.application", application = {
        api_version = 1, lifetime = "view", title = "Test SDK", revision = "1",
        instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
        capabilities = {
            {capability = "hive.expose", parameters = {operations = {"app.testsdk:run"}, mode = "open", audiences = {"peer"}}, reason = "Expose run"},
            {capability = "hive.call", parameters = {nodes = {"peer"}, workspaces = {"ws"}, applications = {"app.testsdk:app"}, services = {"testsdk"}, operations = {"run"}}, reason = "Call peer"},
            {capability = "agent.tools", parameters = {tools = {"app.testsdk:tool_run"}}, reason = "Offer tool"},
        },
    }}, data = {source = "return {main = function() end}", method = "main"}},
    {id = "app.testsdk:run", kind = "function.lua", meta = {application_ref = "app.testsdk:app", hive = "open", hive_service = "testsdk",
        hive_operation = {name = "run", revision = "1", effect = "read", input = {type = "object"}, output = {type = "object"}}},
        data = {source = "return {run = function() return {} end}", method = "run"}},
    {id = "app.testsdk:tool_run", kind = "function.lua", meta = {type = "tool", llm_alias = "testsdk_run",
        llm_description = "Run testsdk", input_schema = '{"type":"object"}', output_schema = '{"type":"object"}'},
        data = {source = "return {run = function() return {ok = true, value = {}} end}", method = "run"}},
    {id = "app.testsdk:helper", kind = "library.lua", meta = {}, data = {source = "return {version = 1}"}},
    {id = "app.testsdk:definition", kind = "ns.definition", meta = {title = "Test SDK"}, data = {}},
}

local SECTIONS: {[string]: {title: string, body: string}} = {
    overview = {
        title = "Overlay authoring overview",
        body = "Create a caller-owned overlay with overlay(create), write entries.json and Lua files with put/append, "
            .. "freeze it with overlay(freeze), verify admission with delivery(preflight), and propose installation with delivery(request). "
            .. "The person reviews and approves in Needs you; Bee reconciles the approved version into the workspace.",
    },
    applications = {
        title = "Application entries and namespaces",
        body = "Place all entries under app.<overlay> and its child namespaces. Declare one process.lua entry with meta.type bee.application, "
            .. "meta.application (api_version, lifetime: view, title, revision, instance_policy, menus), and optional capabilities list. "
            .. "Never declare meta.command, meta.application.role, security.actor, security.groups, or lifecycle.auto_start.",
    },
    capabilities = {
        title = "App capabilities and dedicated SQLite databases",
        body = "List {capability, parameters, reason} in meta.application.capabilities (read docs/app_capabilities). "
            .. "Use app.database for a dedicated per-app SQLite database; migrations (meta.type: migration) target that database name "
            .. "and run via wippy/migration strictly scoped to that database.",
    },
    drivers = {
        title = "Agent CLI drivers",
        body = "Name a driver overlay driver.<name> with entries under bee.driver.<name>.binding, .descriptor, .profiles, .security, .types, .credentials. "
            .. "Launch policies name exact executables instead of executable_env, and credentials declare bee.credential_format with write_back: false.",
    },
    tests = {
        title = "Application tests",
        body = "Declare function.lua entries with meta.type test and run them after installation via the tests tool (list, run, status). "
            .. "Tests run inside the node as the application under its exact approved scope.",
    },
    hive_sdk = {
        title = "Hive SDK peer calls and exposure",
        body = "Declare hive.call and hive.expose alongside agent.tools (exposed via app_tools) with an idempotency_key. "
            .. "Handle 'outcome unknown' deadlines cleanly; follow updates raise normal approval requests without standing code authority.\n\n"
            .. "entries.json (freeze this complete JSON list):\n" .. assert(json.encode(HIVE_SDK_MANIFEST)),
    },
    shapes = {
        title = "Configuration field shapes",
        body = "List fields (" .. (function(): string
            local names: {string} = {}
            for k in pairs(admission.CONFIG_LISTS["function.lua"] or {}) do names[#names + 1] = k end
            table.sort(names)
            return table.concat(names, ", ")
        end)() .. ") must be non-empty JSON arrays; object fields (imports, security, pool) must be non-empty JSON objects; omit empty fields.",
    },
}

function M.example(): {Object} return STARTER_EXAMPLE end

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

function M.section_text(id: string): string?
    local found = SECTIONS[id]
    return found and found.body or nil
end

function M.delivery_steps(slot_name: string?): ({string}, string)
    local is_driver = type(slot_name) == "string" and (slot_name :: string):sub(1, 7) == "driver."
    local opening = is_driver and "Agents" or "Start -> Apps"
    return {
        "approve it in Needs you, which opens on the person's desktop and lists the permissions and database migrations it adds",
        "Bee installs it once approved; Library shows installed versions and their history",
        "open it from " .. opening,
    }, opening
end

function M.read(section: string?, include_example: boolean?): Object
    if section then
        local found = SECTIONS[section]
        if not found then
            local keys: {string} = {}
            for k in pairs(SECTIONS) do keys[#keys + 1] = k end
            table.sort(keys)
            return {revision = 1, error = "unknown section " .. section, sections = keys}
        end
        local out: Object = {revision = 1, section = section, title = found.title, body = found.body}
        if include_example then out.example = {path = "entries.json", entries_json = assert(json.encode(STARTER_EXAMPLE))} end
        return out
    end
    local index: {Object} = {}
    local keys: {string} = {}
    for k in pairs(SECTIONS) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do index[#index + 1] = {id = k, title = SECTIONS[k].title} end
    local document = "Author an overlay holding entries.json (a JSON array of complete registry entries), "
        .. "freeze it, and request delivery. Pass section=<id> to read one section, or include_example=true for starter entries.json."
    local out: Object = {revision = 1, document = document, sections = index, note = document}
    if include_example then out.example = {path = "entries.json", entries_json = assert(json.encode(STARTER_EXAMPLE))} end
    return out
end

return M

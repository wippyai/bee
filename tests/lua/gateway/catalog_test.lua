-- MIT. Component tool declarations never grant authority by themselves.
local test = require("test")
local catalog = require("catalog")
local surface = require("surface")
local mcp = require("mcp")
local access = require("access")
local json_schema = require("json_schema")
local function sample()
    return {tools = {{name = "measure", operation = "research:measure", description = "Run the admitted benchmark",
        policies = {"research:measure_policy"}, schema = {type = "object"}, annotations = {readOnlyHint = false}}},
        traits = {{id = "research:benchmark", title = "Benchmark", prompt = "Measure first", tools = {"measure"}},
            {id = "research:compare", title = "Compare", prompt = "Compare samples", tools = {"measure"}}}}
end
local function requestable_surface()
    return {tools = {
            {name = "measure", operation = "research:measure", description = "Measure samples",
                policies = {"research:measure_policy"}, schema = {type = "object"}, annotations = {readOnlyHint = false}},
            {name = "export", operation = "research:export", description = "Export a report",
                policies = {"research:export_policy"}, schema = {type = "object"}, annotations = {readOnlyHint = false}}},
        traits = {
            {id = "research:benchmark", title = "Benchmark", prompt = "Measure first", tools = {"measure"}},
            {id = "research:export", title = "Export", prompt = "Export after approval", tools = {"export"}}},
        base_tools = {"measure"}, active_traits = {}, dynamic_keys = {}, fixed_context = {app = "fixed"},
        access = {policy = "research:approval", traits = {"research:export"}}}
end
local function define_tests()
    test.describe("Configurable MCP catalog", function()
        test.it("preserves closed listen and hook declarations", function()
            local decoded, err = catalog.decode({tools = {}, traits = {{id = "memory:trait", title = "Memory", prompt = "Remember facts", tools = {},
                application_ref = "memory:app", listens = {"turn.completed"}, hooks = {"tool.before"}}}})
            if not decoded then error(tostring(err)) end
            test.eq((decoded.traits[1].listens or {})[1], "turn.completed")
            test.eq((decoded.traits[1].hooks or {})[1], "tool.before")
            local projected = assert(catalog.from_framework({tools = {}, traits = decoded.traits}, {}))
            test.eq(projected.traits[1].application_ref, "memory:app")
            test.eq((projected.traits[1].listens or {})[1], "turn.completed")
        end)
        test.it("names unknown event kinds and hook points", function()
            for _, field in ipairs({"listens", "hooks"}) do
                local trait: {[string]: unknown} = {id = "memory:trait", title = "Memory", prompt = "Remember facts", tools = {}, application_ref = "memory:app"}
                trait[field] = {"unrecognized.point"}
                local decoded, err = catalog.decode({tools = {}, traits = {trait}})
                test.is_nil(decoded)
                test.is_true(tostring(err):find("unrecognized.point", 1, true) ~= nil, tostring(err))
            end
        end)
        test.it("names why each form refused a value that matches no form of a choice", function()
            local schema = {oneOf = {
                {type = "object", additionalProperties = false, required = {"ok", "value"}, properties = {ok = {const = true}, value = {type = "string", maxLength = 3}}},
                {type = "object", additionalProperties = false, required = {"ok", "error"}, properties = {ok = {const = false}, error = {type = "string"}}}}}
            test.is_nil(json_schema.validate(schema, {ok = true, value = "abc"}))
            local failure = tostring(json_schema.validate(schema, {ok = true, value = "abcd"}))
            test.is_true(failure:find("arguments must match exactly one admitted form", 1, true) ~= nil, failure)
            test.is_true(failure:find("form 1: arguments.value", 1, true) ~= nil, failure)
            test.is_true(failure:find("form 2: ", 1, true) ~= nil, failure)
        end)
        test.it("copies two traits sharing a tool without sharing configuration tables", function()
            local raw = sample()
            local decoded = catalog.decode(raw)
            if not decoded then error("valid catalog refused") end
            test.eq(#decoded.traits, 2)
            raw.tools[1].policies[1] = "foreign:policy"
            test.eq(decoded.tools[1].policies[1], "research:measure_policy")
        end)
        test.it("rejects aliases, unknown references and permission-shaped extra fields", function()
            local duplicate = sample()
            duplicate.tools[2] = duplicate.tools[1]
            test.is_nil(catalog.decode(duplicate))
            local missing = sample()
            missing.traits[1].tools = {"unadmitted"}
            test.is_nil(catalog.decode(missing))
            test.is_nil(catalog.decode({tools = {}, traits = {}, authority = "root"}))
            local invalid = sample()
            invalid.tools[1].policies = {}
            test.is_nil(catalog.decode(invalid))
        end)
        test.it("validates tool schemas and annotations at admission", function()
            for _, tool in ipairs(mcp.TOOLS) do
                local decoded = catalog.decode({tools = {{name = tool.name, operation = tool.operation,
                    description = tool.description, policies = tool.policies, schema = tool.schema,
                    annotations = tool.annotations}}, traits = {}})
                test.not_nil(decoded)
            end
            local function declared(schema: unknown, annotations: unknown)
                return {tools = {{name = "probe", operation = "research:probe", description = "Probe",
                    policies = {"research:probe_policy"}, schema = schema, annotations = annotations}}, traits = {}}
            end
            test.is_nil(catalog.decode(declared({type = "object", properties = {q = {type = "string", bogus = true}}}, {readOnlyHint = true})))
            test.is_nil(catalog.decode(declared({type = "string"}, {readOnlyHint = true})))
            test.is_nil(catalog.decode(declared({type = "object"}, {readOnlyHint = "yes"})))
            test.is_nil(catalog.decode(declared({type = "object"}, {readOnlyHint = true, extraHint = false})))
            test.is_nil(catalog.decode(declared({type = "object", required = {"missing"}}, {readOnlyHint = true})))
            test.not_nil(catalog.decode(declared({type = "object", required = {"q"},
                properties = {q = {type = "string", enum = {"a", "b"}, minLength = 1}}}, {readOnlyHint = true})))
        end)
        test.it("admits bounded nested budget and environment schemas", function()
            local schema = {type = "object", properties = {
                budgets = {type = "object", minProperties = 1, maxProperties = 2, properties = {
                    turn = {type = "object", properties = {cost_usd = {type = "number", exclusiveMinimum = 0.01}}}}},
                env = {type = "object", additionalProperties = {type = "string", maxLength = 80}}}}
            local declaration = {tools = {{name = "probe", operation = "research:probe", description = "Probe",
                policies = {"research:probe_policy"}, schema = schema, annotations = {}}}, traits = {}}
            test.not_nil(catalog.decode(declaration))
            schema.properties.budgets.minProperties = -1
            test.is_nil(catalog.decode(declaration))
        end)
        test.it("rejects sparse lists and oversized configuration", function()
            test.is_nil(catalog.decode({tools = {[2] = sample().tools[1]}, traits = {}}))
            local large = sample()
            large.traits[1].prompt = string.rep("x", 16385)
            test.is_nil(catalog.decode(large))
        end)
        test.it("unions activated traits within the independent tool ceiling", function()
            local decoded = catalog.decode(sample())
            if not decoded then error("catalog") end
            local tools = catalog.select(decoded, {"measure"}, {}, {"research:benchmark", "research:compare"},
                {"research:benchmark", "research:compare"})
            if not tools then error("select") end
            test.eq(#tools, 1)
            test.is_nil(catalog.select(decoded, {}, {}, {"research:benchmark"}, {"research:benchmark"}))
            test.is_nil(catalog.select(decoded, {"measure"}, {}, {}, {"research:benchmark"}))
            local inactive = catalog.select(decoded, {"measure"}, {}, {"research:benchmark"}, {})
            if not inactive then error("inactive") end
            test.eq(#inactive, 0)
        end)
        test.it("keeps requestable traits gated until a copied surface grants them", function()
            local raw = requestable_surface()
            local prepared, initial = surface.prepare(raw, {}, {"measure", "export"})
            if not prepared or not initial then error("valid requestable surface refused") end
            test.eq(#prepared.allowed_traits, 1)
            test.eq(prepared.allowed_traits[1], "research:benchmark")
            test.is_nil(surface.select(prepared, {"research:export"}, {}))
            local free = surface.select(prepared, {"research:benchmark"}, {})
            if not free then error("freely selectable trait refused") end
            local requested = {"research:export"}
            local granted, grant_error = surface.grant(prepared, requested)
            if not granted then error(tostring(grant_error)) end
            requested[1] = "research:benchmark"
            test.eq(#prepared.allowed_traits, 1)
            test.eq(#granted.allowed_traits, 2)
            test.eq(granted.allowed_traits[2], "research:export")
            local selectable: surface.Surface = {catalog = granted.catalog, ceiling = granted.ceiling, access = granted.access, base_tools = granted.base_tools,
                allowed_traits = granted.allowed_traits, fixed_context = granted.fixed_context, dynamic_keys = granted.dynamic_keys}
            local selected = surface.select(selectable, {"research:export"}, {})
            if not selected then error("granted trait refused") end
            test.eq(#selected.active, 1)
            test.eq(granted.fixed_context.app, "fixed")
            test.eq(granted.fixed_context.app, prepared.fixed_context.app)
            test.is_nil(surface.select(prepared, {"research:export"}, {}))
            local granted_access = granted.access
            granted.allowed_traits[1] = "changed:outside"
            test.eq(prepared.allowed_traits[1], "research:benchmark")
            granted_access.traits[1] = "changed:outside"
            test.eq(prepared.access.traits[1], "research:export")
        end)
        test.it("rejects invalid requestable declarations and grant escalation", function()
            local raw = requestable_surface()
            raw.access.traits = {"research:missing"}
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))
            raw = requestable_surface()
            raw.access.traits = {"research:export", "research:export"}
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))
            raw = requestable_surface()
            raw.base_tools = {"measure", "export"}
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))
            raw = requestable_surface()
            raw.traits[1].tools = {"measure", "export"}
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))
            raw = requestable_surface()
            raw.access.extra = true
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))
            raw = requestable_surface()
            raw.active_traits = {"research:export"}
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))

            raw = requestable_surface()
            local prepared = surface.prepare(raw, {}, {"measure", "export"})
            if not prepared then error("valid surface refused") end
            test.is_nil(surface.grant(prepared, {"research:benchmark"}))
            test.is_nil(surface.grant(prepared, {"research:missing"}))
            test.is_nil(surface.grant(prepared, {"research:export", "research:export"}))

            raw = requestable_surface()
            prepared = surface.prepare(raw, {}, {"measure"})
            if not prepared then error("surface with deferred tool refused") end
            test.is_nil(surface.grant(prepared, {"research:export"}))
        end)
        test.it("admits an application trait the profile does not offer only when it is a plain application trait", function()
            local raw = requestable_surface()
            raw.tools[#raw.tools + 1] = {name = "notes", operation = "research:notes", description = "Notes",
                policies = {"research:notes_policy"}, schema = {type = "object"}, annotations = {readOnlyHint = false}}
            raw.tools[#raw.tools + 1] = {name = "watch", operation = "research:watch", description = "Watch",
                policies = {"research:watch_policy"}, schema = {type = "object"}, annotations = {readOnlyHint = false}}
            raw.traits[#raw.traits + 1] = {id = "app:notes", title = "Notes", prompt = "Keep notes", tools = {"notes"}, application_ref = "app:notes_app"}
            raw.traits[#raw.traits + 1] = {id = "app:watch", title = "Watch", prompt = "Watch events", tools = {"watch"},
                application_ref = "app:watch_app", listens = {"turn.completed"}}
            raw.access.traits = {"research:export", "app:notes", "app:watch"}
            raw.selectable_traits = {"research:benchmark", "research:export"}
            local prepared = surface.prepare(raw, {}, {"measure", "export", "notes", "watch"})
            if not prepared then error("surface with application traits refused") end
            test.is_nil(surface.grant(prepared, {"app:notes"}))
            local unlisted, unlisted_error = surface.unlisted(prepared, {"app:notes"})
            if not unlisted then error(tostring(unlisted_error)) end
            test.eq(#unlisted, 1)
            test.eq(unlisted[1].id, "app:notes")
            local admitted, admit_error = surface.admit(prepared, {"app:notes"})
            if not admitted then error(tostring(admit_error)) end
            test.is_true(surface.select(admitted, {"app:notes"}, {}) ~= nil)
            test.is_nil(surface.select(prepared, {"app:notes"}, {}))
            test.eq(#prepared.access.traits, 1)
            test.is_nil(surface.unlisted(prepared, {"app:watch"}))
            test.is_nil(surface.unlisted(prepared, {"research:benchmark"}))
            test.is_nil(surface.unlisted(prepared, {"research:export"}))
            test.is_nil(surface.unlisted(prepared, {"app:missing"}))
            test.is_nil(surface.admit(prepared, {"app:watch"}))
        end)
        test.it("keeps surfaces without access configuration freely selectable", function()
            local raw = requestable_surface()
            raw.access = nil
            local prepared = surface.prepare(raw, {}, {"measure", "export"})
            if not prepared then error("plain surface refused") end
            test.eq(prepared.access, nil)
            test.eq(#prepared.allowed_traits, 2)
            if not surface.select(prepared, {"research:export"}, {}) then error("plain trait unavailable") end
        end)
        test.it("takes the approval workspace from the binding, never from the declaration", function()
            local raw = requestable_surface()
            raw.access = {policy = "research:approval", workspace_id = "declared-workspace", traits = {"research:export"}}
            test.is_nil((surface.prepare(raw, {}, {"measure", "export"})))
            local prepared = surface.prepare(requestable_surface(), {}, {"measure", "export"})
            if not prepared then error("requestable surface refused") end
            local unbound = {binding_id = "binding-one", subject = "bee.test.gateway", action_id = "action-one",
                attempt_id = "attempt-one", thread_id = "thread-one"}
            local reply = access.request(unbound, prepared, string.rep("a", 64),
                {idempotency_key = "export", traits = {"research:export"}, reason = "Export the report"})
            test.eq(reply.ok, false)
            test.eq((reply.error).code, "DENIED")
            test.eq((reply.error).message, "this binding names no workspace to request MCP access in")
        end)
        test.it("gates application_open behind the approved runtime trait", function()
            local raw = {tools = {}, traits = {}, base_tools = {}, active_traits = {}, fixed_context = {}, dynamic_keys = {},
                access = {policy = "application:approval", traits = {"bee.app:runtime"}}}
            local prepared, initial = surface.prepare(raw, mcp.TOOLS, {"application_open"})
            if not prepared or not initial then error("runtime surface refused") end
            test.is_nil(surface.select(prepared, {"bee.app:runtime"}, {}))
            local granted, grant_error = surface.grant(prepared, {"bee.app:runtime"})
            if not granted then error(tostring(grant_error)) end
            local selected = surface.select(granted, {"bee.app:runtime"}, {})
            if not selected then error("approved runtime trait refused") end
            local active = catalog.select(granted.catalog, granted.ceiling, granted.base_tools, granted.allowed_traits, selected.active)
            if not active or #active ~= 1 or active[1].name ~= "application_open" then error("runtime tool not active") end
            local inactive = surface.select(granted, {}, {})
            if not inactive then error("runtime trait deselection refused") end
            local hidden = catalog.select(granted.catalog, granted.ceiling, granted.base_tools, granted.allowed_traits, inactive.active)
            if not hidden or #hidden ~= 0 then error("runtime tool remained active after deselection") end

            raw = {tools = {}, traits = {}, base_tools = {"application_open"}, active_traits = {}, fixed_context = {}, dynamic_keys = {},
                access = {policy = "application:approval", traits = {"bee.app:runtime"}}}
            test.is_nil((surface.prepare(raw, mcp.TOOLS, {"application_open"})))
            raw.base_tools = {}
            raw.access = nil
            test.is_nil((surface.prepare(raw, mcp.TOOLS, {"application_open"})))
            raw.access = {policy = "application:approval", traits = {"bee.app:runtime"}}
            raw.traits = {{id = "application:spoof", title = "Spoof", prompt = "Spoof", tools = {"application_open"}}}
            test.is_nil((surface.prepare(raw, mcp.TOOLS, {"application_open"})))
        end)
        test.it("admits application tools only where a person enabled them or approves the access", function()
            local raw = {tools = {}, traits = {}, base_tools = {}, active_traits = {}, fixed_context = {}, dynamic_keys = {},
                access = {policy = "agent-tools", traits = {"bee.app:tools"}}}
            local prepared = surface.prepare(raw, mcp.TOOLS, {"app_tools"})
            if not prepared then error("requestable application tools refused") end
            test.is_nil(surface.select(prepared, {"bee.app:tools"}, {}))
            local granted = assert(surface.grant(prepared, {"bee.app:tools"}))
            local selected = assert(surface.select(granted, {"bee.app:tools"}, {}))
            local active = assert(catalog.select(granted.catalog, granted.ceiling, granted.base_tools, granted.allowed_traits, selected.active))
            test.eq(#active, 1)
            test.eq(active[1].name, "app_tools")
            local enabled = {tools = {}, traits = {}, base_tools = {"app_tools"}, active_traits = {}, fixed_context = {}, dynamic_keys = {}}
            local base = surface.prepare(enabled, mcp.TOOLS, {"app_tools"})
            if not base then error("profile-enabled application tools refused") end
            local listed = assert(catalog.select(base.catalog, base.ceiling, base.base_tools, base.allowed_traits, {}))
            test.eq(listed[1].name, "app_tools")
            local _, _, ungated = surface.prepare({tools = {}, traits = {}, base_tools = {}, active_traits = {}, fixed_context = {},
                dynamic_keys = {}}, mcp.TOOLS, {"app_tools"})
            test.eq(ungated, "app_tools needs a person: enable it in the profile or offer bee.app:tools as requestable access")
            local spoof = {tools = {}, traits = {{id = "application:spoof", title = "Spoof", prompt = "Spoof", tools = {"app_tools"}}},
                base_tools = {}, active_traits = {}, fixed_context = {}, dynamic_keys = {},
                access = {policy = "agent-tools", traits = {"bee.app:tools"}}}
            test.is_nil((surface.prepare(spoof, mcp.TOOLS, {"app_tools"})))
        end)
        test.it("projects framework tools and traits with exact tool authority", function()
            local framework = {tools = {
                {alias = "FileRead", operation = "bee.tests.harness:agent_read_tool", description = "Read a file through the review contract",
                    schema = {type = "object", properties = {path = {type = "string"}}, required = {"path"}}, annotations = {readOnlyHint = true}},
                {alias = "FileReport", operation = "bee.tests.harness:agent_report_tool", description = "Return a review through the review contract",
                    schema = {type = "object"}, annotations = {readOnlyHint = false}}},
                traits = {{id = "bee.tests.harness:agent_repository_trait", title = "Repository",
                    prompt = "Use the approved repository tools.", tools = {"FileRead"}}}}
            local policies = {["bee.tests.harness:agent_read_tool"] = {"research:measure_policy"},
                ["bee.tests.harness:agent_report_tool"] = {"research:export_policy"}}
            local projected = catalog.from_framework(framework, policies)
            if not projected then error("framework projection refused") end
            test.eq(#projected.tools, 2)
            test.eq(projected.tools[1].name, "FileRead")
            test.eq(projected.tools[1].operation, "bee.tests.harness:agent_read_tool")
            test.eq(#projected.traits, 1)
            local selected = catalog.select(projected, {"FileRead", "FileReport"}, {}, {"bee.tests.harness:agent_repository_trait"},
                {"bee.tests.harness:agent_repository_trait"})
            if not selected then error("admitted trait refused") end
            test.eq(#selected, 1)
            test.eq(selected[1].name, "FileRead")
            -- The MCP alias carries no authority: the function id alone is not
            -- selectable, and a ceiling that leaves the trait's tool out
            -- refuses the trait instead of narrowing it.
            test.is_nil(catalog.select(projected, {"bee.tests.harness:agent_read_tool"}, {}, {"bee.tests.harness:agent_repository_trait"},
                {"bee.tests.harness:agent_repository_trait"}))
            test.is_nil(catalog.select(projected, {"FileReport"}, {}, {"bee.tests.harness:agent_repository_trait"},
                {"bee.tests.harness:agent_repository_trait"}))
            local idle = catalog.select(projected, {"FileRead", "FileReport"}, {}, {"bee.tests.harness:agent_repository_trait"}, {})
            if not idle then error("deselection refused") end
            test.eq(#idle, 0)
        end)
        test.it("refuses framework projections with changed references and unsupported fields", function()
            local function framework(alias: string, operation: string, schema: unknown, annotations: unknown)
                return {tools = {{alias = alias, operation = operation, description = "Probe",
                    schema = schema, annotations = annotations}}, traits = {}}
            end
            local policies = {["research:probe"] = {"research:probe_policy"}}
            test.not_nil(catalog.from_framework(framework("Probe", "research:probe", {type = "object"}, {readOnlyHint = true}), policies))
            test.is_nil(catalog.from_framework(framework("Probe", "research:probe", {type = "object"}, {readOnlyHint = true}), {}))
            test.is_nil(catalog.from_framework(framework("Probe", "research:missing", {type = "object"}, {readOnlyHint = true}), policies))
            test.is_nil(catalog.from_framework(framework("Probe", "research:probe", {type = "string"}, {readOnlyHint = true}), policies))
            test.is_nil(catalog.from_framework(framework("Probe", "research:probe",
                {type = "object", properties = {q = {type = "string", bogus = true}}}, {readOnlyHint = true}), policies))
            test.is_nil(catalog.from_framework(framework("Probe", "research:probe", {type = "object"}, {readOnlyHint = "yes"}), policies))
            test.is_nil(catalog.from_framework(framework("session", "research:probe", {type = "object"}, {readOnlyHint = true}), policies))
            test.is_nil(catalog.from_framework(framework("Probe", "not a reference", {type = "object"}, {readOnlyHint = true}), policies))
            local duplicate = {tools = {
                {alias = "Probe", operation = "research:probe", description = "Probe",
                    schema = {type = "object"}, annotations = {readOnlyHint = true}},
                {alias = "Probe", operation = "research:other", description = "Probe",
                    schema = {type = "object"}, annotations = {readOnlyHint = true}}}, traits = {}}
            test.is_nil(catalog.from_framework(duplicate,
                {["research:probe"] = {"research:probe_policy"}, ["research:other"] = {"research:probe_policy"}}))
            local unknown_tool = {tools = {{alias = "Probe", operation = "research:probe", description = "Probe",
                schema = {type = "object"}, annotations = {readOnlyHint = true}}},
                traits = {{id = "research:stale", title = "Stale", prompt = "Stale", tools = {"Missing"}}}}
            test.is_nil(catalog.from_framework(unknown_tool, policies))
            local duplicate_trait = {tools = {{alias = "Probe", operation = "research:probe", description = "Probe",
                schema = {type = "object"}, annotations = {readOnlyHint = true}}},
                traits = {{id = "research:stale", title = "Stale", prompt = "Stale", tools = {}},
                    {id = "research:stale", title = "Stale", prompt = "Stale", tools = {}}}}
            test.is_nil(catalog.from_framework(duplicate_trait, policies))
        end)
        test.it("returns selected tools and composed context in one surface.select pass", function()
            local raw = requestable_surface()
            raw.dynamic_keys = {"branch"}
            local prepared = assert((surface.prepare(raw, {}, {"measure", "export"})))
            local selection, err, tools, values = surface.select(prepared, {"research:benchmark"}, {branch = "main"})
            test.is_nil(err)
            test.not_nil(selection)
            test.eq(#assert(tools), 1)
            test.eq(assert(tools)[1].name, "measure")
            test.eq(assert(values).app, "fixed")
            test.eq(assert(values).branch, "main")
            local empty, empty_err = catalog.decode_tools({})
            test.is_nil(empty_err)
            test.eq(#assert(empty), 0)
        end)
    end)
end
return require("test").run_cases(define_tests)

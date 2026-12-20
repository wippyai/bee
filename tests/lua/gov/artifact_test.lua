-- SPDX-License-Identifier: MIT
-- Artifact tests cover exact full-definition measurements only; no registry,
-- filesystem, authority or overlay operation is involved.
local test = require("test")
local artifact = require("artifact")

local ORIGIN: artifact.Origin = {node = "node-a", component = "app.demo", version = "1.0.0", maker = "test"}

local function entries(): {{[string]: unknown}}
    return {
        {id = "demo:service", kind = "process.service", meta = {title = "Demo"},
            data = {dependencies = {"demo:database"}, lifecycle = {auto_start = true}}},
        {id = "demo:database", kind = "db.sql.sqlite", meta = {}, data = {file = ".wippy/demo.db",
            lifecycle = {auto_start = true}, security = {scope = "demo"}}},
    }
end

local function sdk(): {{[string]: unknown}}
    return {
        {id = "private.sdk:app", kind = "process.lua", meta = {type = "bee.application",
            application = {title = "Project SDK", revision = "1", menus = {"bee.shell:apps_menu"}}},
            data = {source = "return {main = function() end}", method = "main"}},
        {id = "unrelated.tools:execute", kind = "function.lua", meta = {application_ref = "private.sdk:app",
            hive = "policy", hive_service = "test-sdk", hive_operation = {name = "run", revision = "1",
                input = {type = "object", properties = {configuration = {type = "string"}}, required = {"configuration"}},
                output = {type = "object"}}},
            data = {source = "return {run = function() return {} end}", method = "run"}},
    }
end

local function msg(err: unknown): string
    if type(err) == "table" and (err :: {[string]: unknown}).message then return tostring((err :: {[string]: unknown}).message) end
    return tostring(err)
end

local function create_ok(items: unknown): artifact.Artifact
    local art, err = artifact.create(items, ORIGIN)
    assert(art, msg(err))
    return art
end

local function decode_entries(bytes: string, dig: string): {artifact.Entry}
    local art, err = artifact.decode(bytes, dig, ORIGIN)
    assert(art, msg(err))
    local list, lerr = artifact.entries(art)
    assert(list, msg(lerr))
    return list
end

local function define_tests()
    test.describe("Governance resolved registry artifact", function()
        test.it("keeps authored Hive names and explicit application associations across namespaces", function()
            local made = create_ok(sdk())
            local decoded = decode_entries(made.bytes, made.digest)
            local operation = decoded[2].meta
            test.eq(operation.hive_service, "test-sdk")
            test.eq((operation.hive_operation :: {[string]: unknown}).name, "run")
            test.eq(operation.application_ref, "private.sdk:app")
        end)
        test.it("carries content of any type exactly, leaving what a host admits to admission", function()
            for _, declared in ipairs({"bee.node.application_admission", "bee.hive.application_address", "bee.hive.route"}) do
                local input = sdk()
                input[#input + 1] = {id = "private.sdk:planted", kind = "registry.entry", meta = {type = declared}, data = {}}
                local made = create_ok(input)
                local planted: artifact.Entry? = nil
                for _, entry in ipairs(decode_entries(made.bytes, made.digest)) do
                    if entry.id == "private.sdk:planted" then planted = entry end
                end
                local meta = assert(planted).meta
                test.eq(meta.type, declared)
            end
        end)
        test.it("keeps the types applications and drivers ship", function()
            for _, shipped in ipairs({"agent.trait", "tool", "bee.menu", "bee.ui.theme", "bee.app_command", "bee.launch_definition",
                "bee.session.hook", "bee.driver_hooks", "bee.credential_source", "test"}) do
                local input = sdk()
                input[#input + 1] = {id = "private.sdk:shipped", kind = "registry.entry", meta = {type = shipped}, data = {}}
                local made, err = artifact.create(input, ORIGIN)
                test.not_nil(made, shipped .. ": " .. msg(err))
            end
        end)
        test.it("refuses partial, malformed or unnamed Hive declarations", function()
            local invalid: {unknown} = {false, "run", {}, {name = "run", revision = "1", input = false, output = {}},
                {name = "run", revision = "1", input = {}, output = "object"},
                {name = "run", revision = "", input = {}, output = {}},
                {name = "run\n", revision = "1", input = {}, output = {}},
                {revision = "1", input = {}, output = {}}}
            for _, value in ipairs(invalid) do
                local input = sdk()
                local meta = input[2].meta :: {[string]: unknown}
                meta.hive_operation = value
                local made, err = artifact.create(input, ORIGIN)
                test.is_nil(made)
                test.contains(msg(err), "Hive")
            end
            for _, field in ipairs({"hive", "hive_service", "hive_operation"}) do
                local input = sdk()
                local meta = input[2].meta :: {[string]: unknown}
                meta[field] = nil
                test.is_nil((artifact.create(input, ORIGIN)))
            end
            local input = sdk()
            local meta2 = input[2].meta :: {[string]: unknown}
            meta2.hive = "public"
            test.is_nil((artifact.create(input, ORIGIN)))
            input = sdk()
            input[2].kind = "library.lua"
            test.is_nil((artifact.create(input, ORIGIN)))
        end)
        test.it("refuses duplicate authored operations within one application's service", function()
            local input = sdk()
            local duplicate = sdk()[2]
            duplicate.id = "third.namespace:other"
            input[#input + 1] = duplicate
            local made, err = artifact.create(input, ORIGIN)
            test.is_nil(made)
            test.contains(msg(err), "duplicate Hive operation")
        end)
        test.it("refuses malformed schema definitions before measuring a Hive operation", function()
            for _, schema in ipairs({{type = "unsupported"}, {properties = {configuration = {type = 7}}}}) do
                local input = sdk()
                local meta = input[2].meta :: {[string]: unknown}
                local op = meta.hive_operation :: {[string]: unknown}
                op.input = schema
                local made, err = artifact.create(input, ORIGIN)
                test.is_nil(made)
                test.contains(msg(err), "valid input/output schemas")
            end
        end)
        test.it("requires the explicit Hive application association to name an app in the measured artifact", function()
            for _, target in ipairs({"absent:app", "unrelated.tools:execute", ""}) do
                local input = sdk()
                local meta = input[2].meta :: {[string]: unknown}
                meta.application_ref = target
                local made, err = artifact.create(input, ORIGIN)
                test.is_nil(made)
                test.contains(msg(err), "Hive application")
            end
            local input = sdk()
            local meta = input[2].meta :: {[string]: unknown}
            meta.application_ref = nil
            test.is_nil((artifact.create(input, ORIGIN)))
        end)
        test.it("reads the title its application declares", function()
            test.eq(artifact.title_of(sdk() :: any), "Project SDK")
            test.is_nil(artifact.title_of(entries() :: any))
            local untitled = sdk()
            local m1 = untitled[1].meta :: {[string]: unknown}
            local a1 = m1.application :: {[string]: unknown}
            a1.title = nil
            test.is_nil(artifact.title_of(untitled :: any))
            local long = sdk()
            local m2 = long[1].meta :: {[string]: unknown}
            local a2 = m2.application :: {[string]: unknown}
            a2.title = string.rep("x", 81)
            test.is_nil(artifact.title_of(long :: any))
        end)
        test.it("names the meta.application field the desktop cannot open an application with", function()
            local function problem(restart: unknown, schema: unknown): string?
                return artifact.application_problem({id = "demo:app", kind = "process.lua", meta = {type = "bee.application",
                    application = {api_version = 1, lifetime = "view", title = "Demo", revision = "1",
                        instance_policy = "multiple", restart_policy = restart, resume_schema = schema}}, data = {}})
            end
            test.is_nil(problem(nil, nil))
            test.is_nil(problem("never", nil))
            test.is_nil(problem("automatic", "demo.v1"))
            test.is_nil(problem("manual", "demo.v1"))
            test.contains(tostring(problem("automatic", nil)), "needs a nonempty meta.application.resume_schema")
            test.contains(tostring(problem("manual", "")), "needs a nonempty meta.application.resume_schema")
            test.contains(tostring(problem("invalid", "demo.v1")), "meta.application.restart_policy must be never, automatic or manual")
            test.contains(tostring(problem("automatic", 1)), "meta.application.resume_schema must be at most 80 characters")
            test.contains(tostring(problem("automatic", string.rep("s", 81))), "meta.application.resume_schema")
            test.contains(tostring(problem("automatic", "schema\n")), "meta.application.resume_schema")
            test.eq(artifact.application_problem({id = "demo:app", kind = "process.lua", meta = {type = "bee.application", application = {api_version = 1}}, data = {}}),
                "meta.application.lifetime must be view")
            test.eq(artifact.application_problem({id = "demo:app", kind = "process.lua", meta = {type = "bee.application", application = {api_version = 1,
                lifetime = "view", title = "Demo", revision = "1", instance_policy = "one"}}, data = {}}),
                "meta.application.instance_policy must be singleton or multiple")
            test.is_nil(artifact.application_problem({id = "demo:other", kind = "registry.entry", meta = {type = "other"}, data = {}}))
        end)
        test.it("requires native configuration data rather than YAML shorthand", function()
            local flat, flat_error = artifact.create({{id = "demo:run", kind = "function.lua", source = "return true"}}, ORIGIN)
            test.is_nil(flat)
            test.contains(msg(flat_error), "configuration belongs in data")
            test.is_nil((artifact.create({{id = "demo:run", kind = "function.lua"}}, ORIGIN)))
            test.is_nil((artifact.create({{id = "demo:run", kind = "function.lua", data = "not an object"}}, ORIGIN)))
            test.not_nil((artifact.create({{id = "demo:run", kind = "function.lua", data = {source = "return true"}}}, ORIGIN)))
        end)
        test.it("sorts IDs and preserves complete definitions in measured bytes", function()
            local input = entries()
            local reversed = {input[2], input[1]}
            local first = create_ok(input)
            local second = create_ok(reversed)
            test.eq(first.digest, second.digest)
            local first_entries = assert((artifact.entries(first)))
            test.eq(first_entries[1].id, "demo:database")
            test.eq((first_entries[2].data.lifecycle :: {[string]: unknown}).auto_start, true)
            test.eq((first_entries[1].data.security :: {[string]: unknown}).scope, "demo")
            test.is_true((artifact.verify(first)))
            local decoded = decode_entries(first.bytes, first.digest)
            test.eq(decoded[1].id, "demo:database")
            test.eq((decoded[2].data.dependencies :: {string})[1], "demo:database")
            local d1 = input[1].data :: {[string]: unknown}
            d1.lifecycle = {auto_start = false}
            test.is_true((artifact.verify(first)))
        end)
        test.it("rejects duplicate IDs, malformed IDs or kinds, and unsupported values", function()
            local duplicate = entries()
            duplicate[2].id = duplicate[1].id
            test.is_nil((artifact.create(duplicate, ORIGIN)))
            local malformed = entries()
            malformed[1].id = "demo service"
            test.is_nil((artifact.create(malformed, ORIGIN)))
            malformed = entries()
            malformed[1].kind = ""
            test.is_nil((artifact.create(malformed, ORIGIN)))
            malformed = entries()
            malformed[1].data = {callback = function() end}
            test.is_nil((artifact.create(malformed, ORIGIN)))
        end)
        test.it("verifies exact bytes and digest, including tampering and limits", function()
            local made = create_ok(entries())
            local padded = made.bytes .. " "
            test.is_nil((artifact.decode(padded, assert(artifact.digest(padded)), ORIGIN)))
            test.is_nil((artifact.decode(made.bytes, string.rep("b", 64), ORIGIN)))
            local extra = '{"entries":[],"extra":true,"schema_revision":"' .. artifact.SCHEMA .. '"}'
            test.is_nil((artifact.decode(extra, assert(artifact.digest(extra)), ORIGIN)))
            local tampered: artifact.Artifact = {digest = made.digest, bytes = made.bytes .. " ", title = made.title, origin = made.origin}
            test.is_false((artifact.verify(tampered)))
            test.is_nil((artifact.create({}, ORIGIN)))
            local too_many: {{[string]: unknown}} = {}
            for index = 1, artifact.MAX_ENTRIES + 1 do
                too_many[index] = {id = "demo:item" .. tostring(index), kind = "library.lua", data = {}}
            end
            test.is_nil((artifact.create(too_many, ORIGIN)))
        end)
        test.it("measures a definition near the 256 KiB artifact limit", function()
            local made = create_ok({{id = "demo:large", kind = "function.lua",
                data = {source = string.rep("x", artifact.MAX_BYTES - 1024)}}})
            test.is_true(#made.bytes > 128 * 1024)
            test.is_true(#made.bytes <= artifact.MAX_BYTES)
            test.is_true((artifact.verify(made)))
        end)
    end)
end

return test.run_cases(define_tests)

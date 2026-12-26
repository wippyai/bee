-- MIT. Hub requirement inspection is pure: it displays declared holes and
-- supplied configuration without resolving a dependency or modifying a target.
local test = require("test")
local requirements = require("requirements")
local root_pack = require("root_pack")

local function package_entries(): {unknown}
    return {
        {id = "demo:required", kind = "ns.requirement", data = {targets = {{entry = "demo:service", path = ".resource_ref"}}}},
        {id = "demo:empty", kind = "ns.requirement", data = {default = "", targets = {{entry = "demo:service", path = ".empty"}}}},
        {id = "demo:false", kind = "ns.requirement", data = {default = false, targets = {{entry = "demo:service", path = "meta.enabled"}}}},
        {id = "demo:selected", kind = "ns.requirement", data = {default = "kept", targets = {{entry = "demo:service", path = ".selected"}}}},
        {id = "demo:ordinary", kind = "library.lua", data = "ignored"},
    }
end

local function parameters(value: unknown): {requirements.Parameter}
    local decoded, err = requirements.parameters(value)
    if not decoded then error(tostring(err)) end
    return decoded
end

local function define_tests()
    test.describe("Hub requirements", function()
        test.it("reads every entry and requirement of the published Bee root pack", function()
            local entries = root_pack.entries()
            local declared = 0
            for _, entry in ipairs(entries) do
                if entry.kind == "ns.requirement" then declared = declared + 1 end
            end
            local selected, problem = requirements.read(entries, {})
            test.is_nil(problem); test.not_nil(selected)
            if selected then
                test.eq(#selected.requirements, declared)
                local projected, projection_error = requirements.linked(entries, selected)
                test.is_nil(projection_error); test.not_nil(projected)
                if projected then test.eq(#projected, #entries) end
            end
        end)
        test.it("accepts the planning envelope and rejects one extra package entry", function()
            local entries = root_pack.entries()
            for index = #entries + 1, requirements.MAX_PACKAGE_ENTRIES do
                entries[index] = {id = "growth:entry_" .. tostring(index), kind = "registry.entry", meta = {}, data = {}}
            end
            local selected, problem = requirements.read(entries, {})
            test.is_nil(problem); test.not_nil(selected)
            if selected then test.not_nil(requirements.linked(entries, selected)) end
            entries[#entries + 1] = {id = "growth:overflow", kind = "registry.entry", meta = {}, data = {}}
            local oversized, overflow = requirements.read(entries, {})
            test.is_nil(oversized)
            test.eq(overflow, "package entries exceeds " .. tostring(requirements.MAX_PACKAGE_ENTRIES) .. " items")
            if selected then test.is_nil(requirements.linked(entries, selected)) end
        end)
        test.it("validates declared field types, enum values and nested required properties", function()
            local entries: {unknown} = {{id = "demo:options", kind = "ns.requirement",
                meta = {schema = {type = "object", additionalProperties = false,
                    properties = {workers = {type = "integer", minimum = 1},
                        mode = {type = "string", enum = {"quiet", "verbose"}}}, required = {"workers", "mode"}}},
                data = {default = {workers = 2, mode = "quiet"}, targets = {{entry = "demo:config", path = ".options"}}}}}
            test.not_nil(requirements.read(entries, parameters({{name = "demo:options", value = {workers = 3, mode = "verbose"}}})))
            for _, value in ipairs({{workers = "3", mode = "quiet"}, {workers = 0, mode = "quiet"},
                {workers = 3, mode = "other"}, {workers = 3}}) do
                local result, problem = requirements.read(entries, parameters({{name = "demo:options", value = value}}))
                test.is_nil(result)
                test.is_true(tostring(problem):find("demo:options", 1, true) ~= nil)
            end
        end)
        test.it("refuses a capability on a requirement and names the application declaration", function()
            local result, problem = requirements.read({
                {id = "app.progress:database", kind = "ns.requirement",
                    meta = {capability = "app.database", parameters = {name = "progress"}, reason = "Keep tasks"},
                    data = {targets = {{entry = "app.progress:app", path = ".x"}}}},
            }, {})
            test.is_nil(result)
            test.contains(tostring(problem), "app.progress:database")
            test.contains(tostring(problem), "meta.application.capabilities")
        end)

        test.it("writes requirement values into their targets as the native linker does without changing artifact entries", function()
            local entries: {requirements.Entry} = {
                {id = "demo:first", kind = "function.lua", meta = {type = "migration", target_db = "demo:raw"}, data = {}},
                {id = "demo:ordinary", kind = "library.lua", meta = {target_db = "demo:raw"}, data = {}},
            }
            local hole: requirements.Requirement = {id = "demo:target_db", default = "demo:default", has_default = true,
                has_selected = false, targets = {{entry = "demo:first", path = ".meta.target_db"},
                    {entry = "demo:ordinary", path = ".meta.target_db"}}}
            local resolved: requirements.Result = {requirements = {hole}, missing = {}}
            local defaults, problem = requirements.linked(entries, resolved)
            test.is_nil(problem); test.not_nil(defaults)
            if defaults then test.eq(defaults[1].meta.target_db, "demo:default"); test.eq(defaults[2].meta.target_db, "demo:default") end
            hole.selected, hole.has_selected = "host:database", true
            local chosen, chosen_problem = requirements.linked(entries, resolved)
            test.is_nil(chosen_problem); test.not_nil(chosen)
            if chosen then test.eq(chosen[1].meta.target_db, "host:database") end
            test.eq(entries[1].meta.target_db, "demo:raw")
            hole.targets[2].path = ".modules +="
            hole.selected = "json"
            local appended = assert((requirements.linked(assert((requirements.linked(entries, resolved))), resolved)))
            test.eq(table.concat((appended[2].data :: {[string]: unknown}).modules :: {string}, ","), "json")
            hole.targets[2].path = ".meta"
            test.is_nil(requirements.linked(entries, resolved))
            hole.targets[2].path = ".meta.target_db.deep"
            test.is_nil(requirements.linked(entries, resolved))
            hole.targets[2].path = ".meta.other"
            hole.selected = "host:database"
            resolved.requirements[2] = {id = "demo:other", default = "host:other", has_default = true,
                has_selected = false, targets = {{entry = "demo:first", path = "meta.target_db"}}}
            test.is_nil(requirements.linked(entries, resolved))
            resolved.requirements[2].targets[1].path = ".data.target_db"
            test.not_nil(requirements.linked(entries, resolved))
        end)
        test.it("writes in the linker's order and refuses what it cannot write", function()
            local function linked(rows: {any}, entries: {any}): (string?, string?)
                local list: {any} = {{id = "demo:target", kind = "function.lua", meta = {}, data = {}}}
                for _, entry in ipairs(entries) do list[#list + 1] = entry end
                local out, problem = requirements.linked(list, {requirements = rows, missing = {}} :: any)
                return out and tostring((out[1].data :: any).security.policies[1]) or nil, problem
            end
            local function row(id: string, path: string, value: unknown, entry: string?): any
                return {id = id, targets = {{entry = entry or "demo:target", path = path}}, has_selected = false, has_default = true, default = value}
            end
            test.eq((linked({row("demo:b", ".security.policies", {"demo:late"}), row("demo:a", ".security", {policies = {"demo:early"}})}, {})), "demo:late")
            for name, bad in pairs({
                ["unqualified id"] = row("demo", ".security.policies", {"x"}, "target"), ["function value"] = row("demo:a", ".security.policies", function() end),
                ["infinite value"] = row("demo:a", ".security.policies", math.huge), ["selector past a list"] = row("demo:a", ".security..policies", {"x"}),
                ["wide space"] = row("demo:a", ".security.policies\194\160", {"x"}), ["whole section"] = row("demo:a", ".meta", {}),
            } :: {[string]: any}) do
                local out, problem = linked({bad}, {})
                test.is_nil(out, name)
                test.not_nil(problem, name)
            end
            local out, problem = linked({row("demo:a", ".x", "y", "demo:odd")}, {{id = "demo:odd", kind = "function.lua", meta = {}, data = {run = function() end}}})
            test.is_nil(out)
            test.contains(assert(problem), "demo:odd")
        end)
        test.it("keeps declared defaults apart from supplied values and lists missing requirements", function()
            local result, err = requirements.read(package_entries(), parameters({{name = "demo:selected", value = "provided"}}))
            if not result then error(tostring(err)) end
            test.eq(#result.requirements, 4)
            test.eq(result.requirements[2].default, "")
            test.is_true(result.requirements[2].has_default)
            test.eq(result.requirements[3].default, false)
            test.is_true(result.requirements[3].has_default)
            test.eq(result.requirements[4].default, "kept")
            test.eq(result.requirements[4].selected, "provided")
            test.is_true(result.requirements[4].has_selected)
            test.eq(#result.missing, 1)
            test.eq(result.missing[1], "demo:required")
        end)
        test.it("refuses unknown configuration before it can be treated as transitive input", function()
            local decoded = parameters({{name = "other:configuration", value = "value"}})
            local result, err = requirements.read(package_entries(), decoded)
            test.is_nil(result)
            test.eq(err, "parameter names no requirement other:configuration")
        end)
        test.it("addresses owned requirements by bare name the way the native linker does", function()
            local result, err = requirements.read(package_entries(), parameters({{name = "selected", value = "provided"}}))
            if not result then error(tostring(err)) end
            test.eq(result.requirements[4].selected, "provided")
            test.is_true(result.requirements[4].has_selected)
            local unknown, unknown_error = requirements.read(package_entries(), parameters({{name = "configuration", value = "value"}}))
            test.is_nil(unknown)
            test.eq(unknown_error, "parameter names no requirement configuration")
            local malformed, malformed_error = requirements.parameters({{name = "demo:selected:extra", value = "value"}})
            test.is_nil(malformed)
            test.eq(malformed_error, "parameters[1].name must be a requirement name or a qualified identifier")
            test.is_nil(requirements.parameters({{name = "has space", value = "value"}}))
        end)
        test.it("refuses duplicate requirement and parameter names", function()
            local entries = package_entries()
            entries[6] = {id = "demo:required", kind = "ns.requirement", data = {targets = {{entry = "demo:service", path = ".other"}}}}
            local result, err = requirements.read(entries, parameters({}))
            test.is_nil(result)
            test.eq(err, "requirement id demo:required twice")
            local duplicate, duplicate_error = requirements.parameters({{name = "demo:selected", value = "one"}, {name = "demo:selected", value = "two"}})
            test.is_nil(duplicate)
            test.eq(duplicate_error, "parameters name demo:selected twice")
        end)
        test.it("refuses malformed declarations, targets, and bounded collections", function()
            local malformed = package_entries()
            malformed[1] = {id = "demo:required", kind = "ns.requirement", data = {targets = {{entry = "demo:service", path = "bad\npath"}}}}
            local target, target_error = requirements.read(malformed, parameters({}))
            test.is_nil(target)
            test.eq(target_error, "package entries[1].data.targets[1].path must be a bounded target path")
            local bad_data = package_entries()
            bad_data[1] = {id = "demo:required", kind = "ns.requirement", data = {targets = {}, value = "unrecognized"}}
            local declaration, declaration_error = requirements.read(bad_data, parameters({}))
            test.is_nil(declaration)
            test.eq(declaration_error, "package entries[1].data: unknown field value")
            local oversized: {unknown} = {}
            for index = 1, requirements.MAX_PACKAGE_ENTRIES + 1 do oversized[index] = {kind = "library.lua"} end
            local too_many, too_many_error = requirements.read(oversized, parameters({}))
            test.is_nil(too_many)
            test.eq(too_many_error, "package entries exceeds " .. tostring(requirements.MAX_PACKAGE_ENTRIES) .. " items")
            local sparse, sparse_error = requirements.parameters({[2] = {name = "demo:selected", value = "value"}})
            test.is_nil(sparse)
            test.eq(sparse_error, "parameters must be a dense list")
        end)
        test.it("bounds defaults and does not silently drop malformed package entries", function()
            test.is_nil(requirements.read({false}, {}))
            test.is_nil(requirements.read({{id = "bad", kind = "ns.requirement", data = {targets = {}}}}, {}))
            local entries = package_entries()
            entries[1] = {id = "demo:required", kind = "ns.requirement", data = {
                default = string.rep("a", requirements.MAX_PARAMETER_BYTES + 1),
                targets = {{entry = "demo:service", path = ".resource_ref"}},
            }}
            test.is_nil(requirements.read(entries, {}))
        end)
        test.it("preserves typed native dependency values", function()
            local input = parameters({{name = "demo:required", value = 8},
                {name = "demo:selected", value = {workers = 2, enabled = false, names = {"first", "second"}}}})
            local result, problem = requirements.read(package_entries(), input)
            if not result then error(tostring(problem)) end
            test.eq(result.requirements[1].selected, 8)
            test.eq(result.requirements[4].selected, input[2].value)
            test.eq(#result.missing, 0)
            test.is_nil(requirements.parameters({{name = "demo:required", value = function() end}}))
        end)
    end)
end
return test.run_cases(define_tests)

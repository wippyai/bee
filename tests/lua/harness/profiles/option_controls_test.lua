local test = require("test")
local controls = require("controls")
local bounds = require("bounds")
local function define_tests()
    test.describe("Typed driver option controls", function()
        test.it("edits structured entries and preserves explicit false", function()
            local schema = {type = "object", additionalProperties = {type = "object", properties = {
                endpoint = {type = "string"}, enabled = {type = "boolean"}, limit = {type = "integer", minimum = 1}}}}
            local values: {[string]: unknown} = {}
            local rows = controls.rows("providers", schema, nil)
            test.is_nil(controls.change(values, rows[1]))
            rows = controls.rows("providers", schema, values.providers)
            test.is_nil(controls.change(values, rows[1], "local"))
            for _, row in ipairs(controls.rows("providers", schema, values.providers)) do
                if row.label == "providers / local / enabled" then test.is_nil(controls.change(values, row)) end
                if row.label == "providers / local / endpoint" then test.is_nil(controls.change(values, row, "http://localhost:8080")) end
                if row.label == "providers / local / limit" then
                    test.not_nil(controls.change(values, row, "infinite"))
                    test.is_nil(controls.change(values, row, "3"))
                end
            end
            local provider = assert(bounds.object(assert(bounds.object(values.providers))["local"]))
            test.eq(provider.enabled, false)
            test.eq(provider.limit, 3)
            test.eq(provider.endpoint, "http://localhost:8080")
        end)
        test.it("lists arrays, open values and unset objects as the rows that change them", function()
            local function labels(schema: {[string]: unknown}, value: unknown): string
                local shown: {string} = {}
                for index, row in ipairs(controls.rows("x", schema, value)) do shown[index] = row.kind .. " " .. row.label end
                return table.concat(shown, ", ")
            end
            test.eq(labels({type = "array", items = {type = "string"}}, {"a", "b"}), "text x [1], remove x [1]: Remove, text x [2], remove x [2]: Remove, append x: Add item")
            test.eq(labels({type = {"string", "number"}}, nil), "choice x: Type")
            test.eq(labels({type = {"string", "number"}}, 3), "choice x: Type, text x")
            test.eq(labels({}, {k = true}), "choice x: Type, choice x / k: Type, choice x / k, remove x / k: Remove, key x: New entry name")
            test.eq(labels({type = "object", properties = {b = {enum = {"one"}}, a = {type = "boolean"}}}, {}), "choice x / a, choice x / b")
            test.eq(labels({type = "object"}, nil), "create x: Set")
            local values: {[string]: unknown} = {x = {"a", "b"}}
            test.is_nil(controls.change(values, controls.rows("x", {type = "array", items = {type = "string"}}, values.x)[2]))
            test.eq(table.concat(assert(bounds.ids(values.x)), ","), "b")
        end)
    end)
end
return test.run_cases(define_tests)

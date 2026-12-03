-- MIT. Driver overrides read only the host's nonsecret facts: a provider
-- config directory from the shell that started Bee never reaches an agent's
-- launch through the driver's variables.
local test = require("test")
local env = require("env")
local registry = require("registry")

local function define_tests()
    test.describe("driver host values", function()
        test.it("defaults entered credentials to empty Bee-owned memory", function()
            local variable = assert(registry.get("bee.drivers.codex.env:api_key"))
            local storage = assert(registry.get(tostring(variable.data.storage)))
            test.eq(tostring(storage.id), "bee.drivers:entered_values_storage")
            test.eq(storage.kind, "env.storage.memory")
            local value = env.get("bee.drivers.codex.env:api_key")
            test.eq(value or "", "")
        end)
        test.it("has a valid empty activation for consumers without selected drivers", function()
            local declaration = assert(registry.get("bee.drivers:activation"))
            local inactive = assert(registry.get(tostring(declaration.data.default)))
            test.eq(tostring(inactive.id), "bee.drivers:inactive")
            local activation, err = require("resolver").decode_activation(tostring(inactive.id), inactive)
            test.is_nil(err)
            test.eq(next(activation.bindings), nil)
        end)
        test.it("defaults CLI overrides to an empty static store", function()
            local variable = assert(registry.get("bee.drivers.claude.env:config_home"))
            local storage = assert(registry.get(tostring(variable.data.storage)))
            test.eq(tostring(storage.id), "bee.drivers:environment_defaults")
            test.eq(storage.kind, "env.storage.static")
            test.eq(next(storage.data.values or {}), nil)
        end)
        test.it("declares no Claude API key environment variable", function()
            local entry = registry.get("bee.drivers.claude.env:api_key")
            test.is_nil(entry)
        end)
        test.it("leaves provider variables of the starting shell out of the driver overrides", function()
            for _, id in ipairs({"bee.drivers.claude.env:config_home", "bee.drivers.codex.env:config_home"}) do
                local value = env.get(id)
                test.eq(value or "", "", id .. " reads the starting shell")
            end
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

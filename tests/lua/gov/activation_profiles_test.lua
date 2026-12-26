-- SPDX-License-Identifier: MIT
-- Shipped host activation ceilings in bee.gov:activation_profiles and profile
-- derivation for workspace apps, drivers, and Hub packages.
local test = require("test")
local bounds = require("bounds")
local registry = require("registry")
local admission = require("admission")

local WS = string.rep("e", 32)

local function contains(values: {string}, wanted: string): boolean
    for _, value in ipairs(values) do if value == wanted then return true end end
    return false
end

local function define_tests()
    test.describe("host activation ceilings and profiles", function()
        test.it("derives local Hub application profiles under the package ceiling and refuses remote Hub roots", function()
            local prof, err = admission.profile_for(WS, "hub:bee/progress", "local", {local_node = "local"})
            test.not_nil(prof, tostring(err and err.message))
            test.eq(assert(prof).component, "bee/progress")
            test.eq(assert(prof).owner, "bee.packages:" .. WS .. ".bee.progress")
            test.is_nil((admission.profile_for(WS, "hub:bee/progress", "remote", {local_node = "local"})))
        end)

        test.it("derives a local custom driver profile with bounded namespaces and refuses remote drivers", function()
            local prof, err = admission.profile_for(WS, "driver.stub", "local", {local_node = "local"})
            test.not_nil(prof, tostring(err and err.message))
            test.eq(assert(prof).component, "bee.driver.stub")
            test.is_true(contains(assert(prof).names, "bee.driver.stub.binding"))
            test.is_true(contains(assert(prof).names, "bee.driver.stub.security"))
            test.is_false(contains(assert(prof).names, "bee.harness.launch"))
            test.is_nil((admission.profile_for(WS, "driver.stub", "remote", {local_node = "local"})))
            test.is_nil((admission.profile_for(WS, "driver.stub_bad", "local", {local_node = "local"})))
        end)

        test.it("ships workspace_applications, workspace_drivers, and libraries ceilings as data in src/gov/_index.yaml", function()
            local entry = assert(registry.get("bee.gov:activation_profiles"))
            local data = assert(bounds.object(entry.data))
            local narrow = assert(bounds.object(data.workspace_applications))
            local narrow_kinds = assert(bounds.array(narrow.kinds, 64)) :: {string}
            test.is_true(contains(narrow_kinds, "process.lua"))
            test.is_true(contains(narrow_kinds, "function.lua"))
            test.is_false(contains(narrow_kinds, "security.policy"))
            local wide = assert(bounds.object(data.libraries))
            local wide_kinds = assert(bounds.array(wide.kinds, 64)) :: {string}
            for _, kind in ipairs({"process.lua", "function.lua", "library.lua", "ns.definition", "ns.requirement", "security.policy",
                "registry.entry", "contract.binding", "process.service", "http.endpoint", "db.sql.sqlite", "env.variable"}) do
                test.is_true(contains(wide_kinds, kind), kind)
            end
            for _, kind in ipairs({"exec.native", "fs.directory", "process.host"}) do test.is_false(contains(wide_kinds, kind), kind) end
            local wide_mods = assert(bounds.array(wide.modules, 64)) :: {string}
            for _, mod in ipairs({"tty", "process", "channel", "json", "time", "uuid", "system", "http"}) do
                test.is_true(contains(wide_mods, mod), mod)
            end
            for _, mod in ipairs({"registry", "security", "exec", "eval", "hub"}) do test.is_false(contains(wide_mods, mod), mod) end
        end)
    end)
end

return test.run_cases(define_tests)

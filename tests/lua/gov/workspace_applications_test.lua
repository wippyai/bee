-- SPDX-License-Identifier: MIT
-- Workspace application naming and profile ceilings.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local admission = require("admission")

local WS = string.rep("a", 32)

local function has(list: {string}, wanted: string): boolean
    for _, v in ipairs(list) do if v == wanted then return true end end
    return false
end

local function define_tests()
    test.describe("workspace application naming and profile", function()
        test.it("derives namespace and owner for valid lowercase names and refuses invalid ones", function()
            local owner, err = admission.overlay_owner(WS, "tally2")
            test.is_nil(err)
            test.eq(owner, "bee.gov.apps:" .. WS .. ".tally2")
            for _, bad in ipairs({"Tally", "2tally", "tally-app", "tally.app", "tally_2", "", string.rep("a", 49)}) do
                local bad_prof = admission.profile_for(WS, bad, "local", {local_node = "local"})
                test.is_nil(bad_prof, bad)
            end
        end)

        test.it("selects host ceilings for an eligible local or remote workspace app", function()
            local prof = assert((admission.profile_for(WS, "tally", "local", {local_node = "local"})))
            test.eq(prof.component, "app.tally")
            test.eq(prof.owner, "bee.gov.apps:" .. WS .. ".tally")
            test.is_true(has(prof.names, "app.tally"))
            test.is_true(has(prof.kinds, "process.lua") and has(prof.kinds, "function.lua") and has(prof.kinds, "library.lua"))
            test.is_false(has(prof.kinds, "security.policy"))
            test.is_true(has(prof.modules, "tty") and has(prof.modules, "funcs") and has(prof.modules, "sql"))
            local remote_prof = assert((admission.profile_for(WS, "tally", "peer-node", {local_node = "local"})))
            test.eq(remote_prof.owner, prof.owner)
            local shipped = assert(bounds.object(assert(bounds.object(assert(registry.get("bee.gov:activation_profiles")).data)).workspace_applications))
            test.eq(shipped.thread_access, "none")
        end)
    end)
end

return test.run_cases(define_tests)

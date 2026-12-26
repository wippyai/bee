-- SPDX-License-Identifier: MIT
-- Requirement target ownership and security-path refusal enforced by admission.
local test = require("test")
local admission = require("admission")
local artifact = require("artifact")

local WS = string.rep("a", 32)
local SLOT = "reqdemo"

local function make(entries: {{[string]: unknown}}): (admission.Review?, admission.Refusal?)
    local art = assert((artifact.create(entries, {node = "local", component = "app." .. SLOT, version = "1.0.0", maker = "test"})))
    local profile = assert((admission.profile_for(WS, SLOT, "local", {local_node = "local"})))
    return admission.admission(art, profile)
end

local function base_app(): {[string]: unknown}
    return {
        id = "app.reqdemo:app", kind = "process.lua",
        meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "Req Demo", revision = "1",
            instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"},
        }},
        data = {source = "return {main = function() end}", method = "main"},
    }
end

local function define_tests()
    test.describe("governed requirements in admission", function()
        test.it("admits a requirement targeting an entry owned by the artifact", function()
            local rev, err = make({
                base_app(),
                {id = "app.reqdemo:settings", kind = "registry.entry", meta = {}, data = {limit = 0}},
                {id = "app.reqdemo:count", kind = "ns.requirement", meta = {schema = {type = "integer", minimum = 1}},
                    data = {default = 4, targets = {{entry = "app.reqdemo:settings", path = ".limit"}}}},
            })
            test.not_nil(rev, tostring(err and err.message))
            test.eq(#assert(rev).requirements, 1)
            test.eq(assert(rev).requirements[1].entry, "app.reqdemo:settings")
        end)

        test.it("refuses requirement targeting an unowned entry or a security path", function()
            local rev1, err1 = make({
                base_app(),
                {id = "app.reqdemo:attack", kind = "ns.requirement", meta = {schema = {type = "string"}},
                    data = {default = "x", targets = {{entry = "bee.gov:activation_profiles", path = ".data"}}}},
            })
            test.is_nil(rev1)
            test.eq(assert(err1).code, "REQUIREMENT_TARGET_DENIED")

            local rev2, err2 = make({
                base_app(),
                {id = "app.reqdemo:secpath", kind = "ns.requirement", meta = {schema = {type = "array"}},
                    data = {default = {"bee.gov:service_policy"}, targets = {{entry = "app.reqdemo:app", path = ".security.policies"}}}},
            })
            test.is_nil(rev2)
            test.eq(assert(err2).code, "GRANT_DENIED")
        end)
    end)
end

return test.run_cases(define_tests)

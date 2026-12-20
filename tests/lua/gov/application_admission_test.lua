-- SPDX-License-Identifier: MIT
-- Governed application admission identity, binding validation, and forgery refusal.
local test = require("test")
local registry = require("registry")
local materialize = require("materialize")

local WS = string.rep("a", 32)
local OWNER = "bee.gov.apps:" .. WS .. ".admdemo"

local function define_tests()
    test.describe("governed application admission", function()
        test.it("derives one stable reserved identity from the overlay owner", function()
            local first = materialize.admission_id(OWNER)
            local second = materialize.admission_id(OWNER)
            local other = materialize.admission_id("bee.gov.apps:" .. WS .. ".other")
            test.eq(first, second)
            test.neq(first, other)
            test.is_true(materialize.admission_reserved(first))
            test.is_true(materialize.admission_reserved("bee.gov.admissions:forged"))
            test.is_false(materialize.admission_reserved("bee.gov:ordinary"))
        end)

        test.it("normalizes bindings, sorts policies, defaults thread_access to none, and rejects malformed ones", function()
            local bindings = assert(materialize.bindings({
                {definition_id = "app.b:main", policies = {"bee:p2", "bee:p1"}},
                {definition_id = "app.a:main", policies = {}},
            }))
            test.eq(#bindings, 2)
            test.eq(bindings[1].definition_id, "app.a:main")
            test.eq(bindings[1].thread_access, "none")
            test.eq(bindings[2].definition_id, "app.b:main")
            test.eq(bindings[2].policies[1], "bee:p1")
            test.eq(bindings[2].policies[2], "bee:p2")
            test.is_nil(materialize.bindings({{definition_id = "app.a:main", policies = {}, thread_access = "all"}}))
            test.is_nil(materialize.bindings("not-a-list"))
        end)

        test.it("ignores forged admissions outside the reserved admission ID", function()
            assert((materialize.clear(OWNER)))
            assert((materialize.reconcile_entries(OWNER, {
                {id = "app.admdemo:forged", kind = "registry.entry", meta = {type = materialize.ADMISSION_SCHEMA},
                    data = {schema_revision = materialize.ADMISSION_SCHEMA, workspace_id = WS, overlay_owner = OWNER,
                        source_node = "local", source_workspace = "admdemo", artifact_digest = string.rep("a", 64),
                        identity_generation = 1, bindings = {{definition_id = "app.admdemo:app", policies = {}}}}},
            })))
            local sel = assert(materialize.read_admissions(assert(registry.snapshot()), "1", WS, "local"))
            for _, item in ipairs(sel.governed) do
                test.neq(item.id, "app.admdemo:forged")
            end
            assert((materialize.clear(OWNER)))
        end)
    end)
end

return test.run_cases(define_tests)

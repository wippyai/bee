-- SPDX-License-Identifier: MIT
-- Owner-local overlay materialization: exact entry replacement, excluding
-- migrations, attaching generated grants and governed application admission,
-- and clean removal.
local test = require("test")
local registry = require("registry")
local bounds = require("bounds")
local materialize = require("materialize")
local artifact = require("artifact")
local admission = require("admission")

local WS = string.rep("a", 32)
local SLOT = "matdemo"
local OWNER = "bee.gov.apps:" .. WS .. "." .. SLOT

local function define_tests()
    test.describe("Governance overlay materializer", function()
        test.it("reconciles entries into the owner overlay, replaces stale ones, and clears cleanly", function()
            assert((materialize.clear(OWNER)))
            local first: {{[string]: unknown}} = {
                {id = "app.matdemo:a", kind = "library.lua", meta = {}, data = {source = "return 1"}},
                {id = "app.matdemo:b", kind = "library.lua", meta = {}, data = {source = "return 2"}},
            }
            local ok, err = materialize.reconcile_entries(OWNER, first)
            test.is_true(ok, tostring(err and err.message))
            test.is_true(materialize.matches(OWNER, first))
            local second: {{[string]: unknown}} = {
                {id = "app.matdemo:a", kind = "library.lua", meta = {}, data = {source = "return 10"}},
                {id = "app.matdemo:c", kind = "library.lua", meta = {}, data = {source = "return 3"}},
            }
            assert((materialize.reconcile_entries(OWNER, second)))
            local snap = assert(registry.overlay(OWNER))
            test.not_nil((snap:get("app.matdemo:a")))
            test.is_nil((snap:get("app.matdemo:b")))
            test.not_nil((snap:get("app.matdemo:c")))
            assert((materialize.clear(OWNER)))
            test.eq(#(assert(registry.overlay(OWNER)):entries() or {}), 0)
        end)

        test.it("excludes migration entries when applying an approved review and writes the governed admission", function()
            assert((materialize.clear(OWNER)))
            local art = assert((artifact.create({
                {id = "app.matdemo:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "Mat Demo", revision = "1",
                    instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"},
                    capabilities = {{capability = "app.database", parameters = {name = "notes"}, reason = "Keep notes"}},
                }}, data = {source = "return {main = function() end}", method = "main", modules = {"funcs", "sql"}}},
                {id = "app.matdemo:m1", kind = "function.lua", meta = {type = "migration", target_db = "notes", ordinal = 1, timestamp = "2026-12-16T00:00:00Z"},
                    data = {source = "return require('migration').define(function() end)", method = "run", imports = {migration = "wippy.migration:migration"}}},
            }, {node = "local", component = "app.matdemo", version = "1.0.0", maker = "test"})))
            local profile = assert((admission.profile_for(WS, SLOT, "local", {local_node = "local"})))
            local review = assert((admission.admission(art, profile)))
            local applied, aerr = materialize.apply(art, review, 1, "approval-mat-1")
            test.is_true(applied, tostring(aerr and aerr.message))
            local snap = assert(registry.overlay(OWNER))
            test.not_nil((snap:get("app.matdemo:app")))
            test.is_nil(snap:get("app.matdemo:m1"), "migrations must not be materialized into live overlay")
            test.not_nil((snap:get(materialize.admission_id(OWNER))))
            local full_snap = assert(registry.snapshot())
            local sel = assert(materialize.read_admissions(full_snap, "1", WS, "local"))
            local found = false
            for _, item in ipairs(sel.governed) do
                if item.record.overlay_owner == OWNER then found = true end
            end
            test.is_true(found)
            assert((materialize.clear(OWNER)))
        end)

        test.it("validates application admission bindings and reserves admission IDs", function()
            local id = materialize.admission_id(OWNER)
            test.is_true(materialize.admission_reserved(id))
            test.is_false(materialize.admission_reserved("app.matdemo:app"))
            local bindings = assert(materialize.bindings({{definition_id = "app.matdemo:app", policies = {"bee.gov.grants:policy.1"}}}))
            test.eq(#bindings, 1)
            test.eq(bindings[1].thread_access, "none")
            local bad = materialize.bindings({{definition_id = "app.matdemo:app", policies = {}, thread_access = "all"}})
            test.is_nil(bad)
        end)
    end)
end

return test.run_cases(define_tests)

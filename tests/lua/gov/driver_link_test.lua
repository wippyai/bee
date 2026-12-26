-- SPDX-License-Identifier: MIT
-- Approved driver host selection: only a live installed driver slot exposes
-- its harness binding and machine login through driver_bindings / driver_logins.
local test = require("test")
local fixtures = require("fixtures")
local registry = require("registry")
local bounds = require("bounds")
local system = require("system")
local uuid = require("uuid")
local artifact = require("artifact")
local admission = require("admission")
local materialize = require("materialize")
local store = require("store")

local WS = string.rep("d", 32)

local function define_tests()
    test.describe("Approved driver host selection", function()
        test.after_all(fixtures.registry_cleanup(true))
        test.it("exposes a driver's harness binding and login only while the driver slot is installed", function()
            local node = assert(system.node.id())
            local tag = "drv" .. assert(uuid.v4()):gsub("-", ""):sub(1, 6)
            local slot_name = "driver." .. tag
            local binding_id = "bee.driver." .. tag .. ".binding:binding"
            local login_id = "bee.driver." .. tag .. ".credentials:credential_format"
            local builtin = assert(registry.get("bee.drivers.claude.binding:binding"))
            local art = assert((artifact.create({
                {id = binding_id, kind = "contract.binding", meta = {type = "harness.driver"}, data = builtin.data},
                {id = login_id, kind = "registry.entry", meta = {type = "bee.credential_format", provider = tag},
                    data = {schema_revision = "bee.credential-format@2", environments = {},
                        file = {path = "." .. tag .. "/auth.json", content_format = "json", initialize = {}}}},
                {id = "bee.driver." .. tag .. ".descriptor:cli", kind = "registry.entry", meta = {type = "bee.driver.cli_descriptor"},
                    data = {provider = tag, executable = tag, provider_home = {variable = "TAG_HOME", directory = "." .. tag, files = {}},
                        hook_files = {"." .. tag .. "/turns"}}},
            }, {node = node, component = "bee." .. slot_name, version = "1.0.0", maker = "test"})))
            local profile = assert((admission.profile_for(WS, slot_name, node, {local_node = node})))
            local review, aerr = admission.admission(art, profile)
            test.not_nil(review, tostring(aerr and aerr.message))
            test.eq(table.concat(assert(assert(review).reads), "; "), "hook files under ~/." .. tag .. "/turns; the login ~/." .. tag .. "/auth.json")
            local slot: admission.Slot = {workspace = WS, name = slot_name}

            local function has_binding(): boolean
                for _, id in ipairs(materialize.driver_bindings()) do if id == binding_id then return true end end
                return false
            end
            local function has_login(): boolean
                for _, item in ipairs(materialize.driver_logins()) do
                    if item.provider == tag then return true end
                end
                return false
            end

            -- Materialized without an applied gov_install row: NOT admitted.
            assert((materialize.apply(art, assert(review), 1, "appr-drv-1")))
            test.is_false(has_binding())
            test.is_false(has_login())

            -- Recorded as applied in gov_install: BOTH binding and login admitted.
            assert((artifact.save(art)))
            assert((store.cas_install(slot, 0, {
                wanted_digest = art.digest, set_wanted = true,
                review = review, set_review = true,
                applied_digest = art.digest, set_applied = true,
                applied_review = review, set_applied_review = true,
            })))
            test.is_true(has_binding())
            test.is_true(has_login())

            -- Removed from gov_install and cleared: neither admitted.
            assert((store.cas_install(slot, 1, {
                wanted_digest = nil, set_wanted = true,
                review = nil, set_review = true,
                applied_digest = nil, set_applied = true,
                applied_review = nil, set_applied_review = true,
            })))
            assert((materialize.clear(profile.owner)))
            test.is_false(has_binding())
            test.is_false(has_login())
        end)
    end)
end

return test.run_cases(define_tests)

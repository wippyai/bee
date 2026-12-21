-- SPDX-License-Identifier: MIT
-- Admission checks: application descriptor & menu, capabilities, protected
-- kernel, auto_start, config shapes, migrations, and Lua syntax.
local test = require("test")
local admission = require("admission")
local artifact = require("artifact")

local WS = string.rep("a", 32)

local function make_art(slot: string, entries: {{[string]: unknown}}): (artifact.Artifact, admission.Profile)
    local art = assert((artifact.create(entries, {node = "local", component = "app." .. slot, version = "1.0.0", maker = "test"})))
    local profile = assert((admission.profile_for(WS, slot, "local", {local_node = "local"})))
    return art, profile
end

local function define_tests()
    test.describe("Governance admission checks", function()
        test.it("blocks an application with no menu or an invalid descriptor", function()
            local art, prof = make_art("nomenu", {
                {id = "app.nomenu:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "No Menu", revision = "1", instance_policy = "singleton", menus = {},
                }}, data = {source = "return {main = function() end}", method = "main"}},
            })
            local rev, err = admission.admission(art, prof)
            test.is_nil(rev)
            test.eq(assert(err).code, "APPLICATION_MENU")

            local bad_art, bad_prof = make_art("baddesc", {
                {id = "app.baddesc:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "background", title = "Bad", revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                }}, data = {source = "return {main = function() end}", method = "main"}},
            })
            local rev2, err2 = admission.admission(bad_art, bad_prof)
            test.is_nil(rev2)
            test.eq(assert(err2).code, "APPLICATION_DESCRIPTOR")
        end)

        test.it("refuses auto_start and protected kernel overrides", function()
            local art, prof = make_art("autostart", {
                {id = "app.autostart:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "Auto", revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                }}, data = {source = "return {main = function() end}", method = "main", lifecycle = {auto_start = true}}},
            })
            local rev, err = admission.admission(art, prof)
            test.is_nil(rev)
            test.eq(assert(err).code, "AUTO_START_DENIED")

            local kern_art, kern_prof = make_art("kernattack", {
                {id = "bee.gov:protected_kernel", kind = "registry.entry", meta = {}, data = {}},
            })
            local rev2, err2 = admission.admission(kern_art, kern_prof)
            test.is_nil(rev2)
            test.is_true(assert(err2).code == "PROTECTED_KERNEL" or assert(err2).code == "NAMESPACE_DENIED")
        end)

        test.it("refuses wrong config shapes and Lua syntax errors when source check is enabled", function()
            local bad_shape, prof = make_art("badshape", {
                {id = "app.badshape:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "Shape", revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                }}, data = {source = "return {main = function() end}", method = "main", modules = {tty = true}}},
            })
            local rev, err = admission.admission(bad_shape, prof)
            test.is_nil(rev)
            test.eq(assert(err).code, "CONFIG_SHAPE")

            local bad_lua, prof2 = make_art("badlua", {
                {id = "app.badlua:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "Lua", revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                }}, data = {source = "local x = (", method = "main"}},
            })
            local rev2, err2 = admission.admission(bad_lua, prof2, {check_source = true})
            test.is_nil(rev2)
            test.eq(assert(err2).code, "SOURCE_SYNTAX")
        end)

        test.it("refuses migrations targeting an ungranted database and admits migrations targeting the app's dedicated database", function()
            local bad_mig, prof = make_art("badmig", {
                {id = "app.badmig:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "BadMig", revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                }}, data = {source = "return {main = function() end}", method = "main"}},
                {id = "app.badmig:m1", kind = "function.lua", meta = {type = "migration", target_db = "bee:db", ordinal = 1},
                    data = {source = "return true", method = "run"}},
            })
            local rev, err = admission.admission(bad_mig, prof)
            test.is_nil(rev)
            test.eq(assert(err).code, "MIGRATION_TARGET_DENIED")

            local good_mig, prof2 = make_art("goodmig", {
                {id = "app.goodmig:app", kind = "process.lua", meta = {type = "bee.application", application = {
                    api_version = 1, lifetime = "view", title = "GoodMig", revision = "1", instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
                    capabilities = {{capability = "app.database", parameters = {name = "notes"}, reason = "Store notes"}},
                }}, data = {source = "return {main = function() end}", method = "main", modules = {"funcs", "sql"}}},
                {id = "app.goodmig:m1", kind = "function.lua", meta = {type = "migration", target_db = "notes", ordinal = 1, timestamp = "2026-12-16T00:00:00Z"},
                    data = {source = "return true", method = "run", imports = {migration = "wippy.migration:migration"}}},
            })
            local rev2, err2 = admission.admission(good_mig, prof2)
            test.not_nil(rev2, tostring(err2 and err2.message))
            test.eq(#assert(rev2).migrations, 1)
            test.eq(assert(rev2).migrations[1].database, "notes")
            test.eq(assert(rev2).migrations[1].database_id, assert(rev2).databases[1].id)
            test.neq(assert(rev2).migrations[1].database_id, "notes")
        end)
    end)
end

return test.run_cases(define_tests)

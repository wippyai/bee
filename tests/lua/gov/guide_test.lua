-- SPDX-License-Identifier: MIT
-- The authoring guide is a product surface: bounded, self-describing and
-- derived from the rules admission actually enforces.
local test = require("test")
local bounds = require("bounds")
local guide = require("guide")
local counter = require("counter")
local artifact = require("artifact")
local admission = require("admission")
local json = require("json")

local function define_tests()
    test.describe("Governance application guide", function()
        test.it("returns a concise index first, focused sections on request, and starter examples", function()
            local index = guide.read(nil, false)
            local sections = assert(bounds.array(index.sections, 32))
            test.is_true(#sections >= 5)
            test.is_nil(index.example)
            for _, raw in ipairs(sections) do
                local sec = assert(bounds.object(raw))
                local id = tostring(sec.id)
                local fetched = guide.read(id, false)
                test.eq(fetched.section, id)
                test.is_true(type(fetched.body) == "string" and #(fetched.body :: string) > 20)
            end
            local unknown = guide.read("no-such-section", false)
            test.not_nil(unknown.error)
            local with_ex = guide.read(nil, true)
            local example = assert(bounds.object(with_ex.example))
            test.eq(example.path, "entries.json")
            local decoded = assert(json.decode(tostring(example.entries_json)))
            local art = assert((artifact.create(decoded, {node = "local", component = "app.hello", version = "1.0.0", maker = "guide"})))
            local profile = assert((admission.profile_for(string.rep("a", 32), guide.OVERLAY_ID, "local", {local_node = "local"})))
            local review, err = admission.admission(art, profile)
            test.not_nil(review, tostring(err and err.message))
        end)

        test.it("provides valid starter, database, and test examples that pass artifact creation", function()
            for _, sample in ipairs({guide.example(), counter.database_example(), counter.test_example()}) do
                local art, err = artifact.create(sample, {node = "local", component = "app.hello", version = "1.0.0", maker = "guide"})
                test.not_nil(art, tostring(err and err.message))
            end
        end)

        test.it("names different opening steps for applications and drivers", function()
            local app_steps, app_open = guide.delivery_steps("hello")
            test.eq(app_open, "Start -> Apps")
            test.is_true(#app_steps >= 2)
            local drv_steps, drv_open = guide.delivery_steps("driver.stub")
            test.eq(drv_open, "Agents")
            test.is_true(#drv_steps >= 2)
        end)
    end)
end

return test.run_cases(define_tests)

-- SPDX-License-Identifier: MIT
-- A node whose diagnostics file cannot be used still runs: keeping and reading
-- a cause answer the fixed storage problem.
local test = require("test")
local funcs = require("funcs")
local bounds = require("bounds")

local function define_tests()
    test.describe("an unusable diagnostics file", function()
        test.it("answers keeping and reading with the storage problem, and no text of the cause", function()
            for _, request in ipairs({
                {target = "bee.diagnostics:record", value = {kind = "attempt", id = "unavailable-one", stage = "raise",
                    label = "Unavailable", reason = "it raised an unexpected error", cause = "sk-bee-sentinel-unavailable-6b1d"}},
                {target = "bee.diagnostics:recent", value = {}},
                {target = "bee.diagnostics:recent", value = {summary = true}},
            }) do
                local reply, problem = funcs.call(request.target, request.value)
                test.is_nil(problem, tostring(problem))
                local answered = assert(bounds.object(reply))
                test.eq(answered.ok, false)
                test.eq(answered.code, "STORAGE")
                for _, value in pairs(answered) do
                    test.is_nil((tostring(value):find("sentinel", 1, true)))
                end
            end
        end)
    end)
end

return {run = test.run_cases(define_tests)}

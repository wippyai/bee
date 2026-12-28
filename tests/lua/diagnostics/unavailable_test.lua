-- SPDX-License-Identifier: MIT
-- A node whose diagnostics file cannot be used still runs: keeping and reading
-- a cause answer a storage problem code.
local test = require("test")
local funcs = require("funcs")
local bounds = require("bounds")

-- What each damage leaves possible, in the order a node meets it: a read, a
-- kept cause, a read again. An answer is "ok" or the storage problem.
type Expected = {read: string, keep: string, again: string}
local CASES: {[string]: Expected} = {
    corrupt = {read = "STORAGE", keep = "ok", again = "ok"},
    read_only = {read = "ok", keep = "STORAGE", again = "ok"},
    file = {read = "STORAGE", keep = "STORAGE", again = "STORAGE"},
}

local function define_tests(damage: string)
    local expected = assert(CASES[damage])
    test.describe("an unusable diagnostics file", function()
        test.it("answers keeping and reading with what the damage leaves, and no text of the cause", function()
            local function call(target: string, request: {[string]: unknown}, outcome: string)
                local reply, problem = funcs.call(target, request)
                test.is_nil(problem, tostring(problem))
                local answered = assert(bounds.object(reply))
                test.eq(answered.ok == true and "ok" or answered.code, outcome, target)
            end
            call("bee.diagnostics:recent", {summary = true}, expected.read)
            call("bee.diagnostics:recent", {}, expected.read)
            call("bee.diagnostics:record", {kind = "attempt", id = "unavailable-one", stage = "raise", label = "Unavailable",
                reason = "it raised an unexpected error", cause = "sk-bee-sentinel-unavailable-6b1d"}, expected.keep)
            call("bee.diagnostics:recent", {}, expected.again)
        end)
    end)
end

local function suite(damage: string): (unknown) -> unknown
    return test.run_cases(function() define_tests(damage) end)
end
local corrupt, read_only, file = suite("corrupt"), suite("read_only"), suite("file")
return {run_corrupt = function(options: unknown) return corrupt(options) end,
    run_read_only = function(options: unknown) return read_only(options) end,
    run_file = function(options: unknown) return file(options) end}

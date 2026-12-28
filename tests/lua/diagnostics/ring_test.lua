-- SPDX-License-Identifier: MIT
local test = require("test")
local sql = require("sql")
local fs = require("fs")
local funcs = require("funcs")
local authority = require("authority")
local person = require("person")
local bounds = require("bounds")

local CAUSE = "refused sk-bee-sentinel-ring-51be BEE_SENTINEL=ring"

local function record(kind: string, id: string, stage: string, cause: string): {[string]: unknown}
    local reply, problem = funcs.call("bee.diagnostics:record", {kind = kind, id = id, stage = stage, label = "Ring · " .. id,
        reason = "it raised an unexpected error", cause = cause})
    assert(not problem, tostring(problem))
    return assert(bounds.object(reply))
end

local function read_as(policy: string): {[string]: unknown}
    local reply, problem = funcs.new():with_scope(authority.scope({policy})):call("bee.diagnostics:recent", {})
    assert(not problem, tostring(problem))
    return assert(bounds.object(reply))
end

local entry = person.entry

local function execute(statement: string, args: {unknown}?)
    local db = assert(sql.get("bee:diagnostics_db"))
    local _, err = db:execute(statement, args)
    db:release()
    assert(not err, tostring(err))
end

local function count(prefix: string): integer
    local db = assert(sql.get("bee:diagnostics_db"))
    local rows, err = db:query("SELECT COUNT(*) AS held FROM bee_diagnostics WHERE subject_id LIKE ?", {prefix .. "%"})
    db:release()
    assert(rows, tostring(err))
    return assert(bounds.count(rows[1].held))
end

local function define_tests()
    test.describe("the ring of raw failure causes", function()
        test.it("answers the newest cause of a subject, by kind and identity", function()
            test.eq(record("attempt", "ring-one", "raise", "first").ok, true)
            test.eq(record("attempt", "ring-one", "process_end", CAUSE).ok, true)
            local held = assert(entry("attempt", "ring-one"))
            test.eq(held.cause, CAUSE)
            test.eq(held.stage, "process_end")
            test.eq(held.truncated, false)
            test.eq(held.label, "Ring · ring-one")
            test.eq(held.reason, "it raised an unexpected error")
            test.is_true(held.recorded_at > 0)
            test.eq(entry("service", "ring-one"), nil)
            test.eq(entry("attempt", "ring-two"), nil)
        end)
        test.it("lists what it holds newest first", function()
            test.eq(record("app", "ring-older", "raise", CAUSE).ok, true)
            test.eq(record("app", "ring-newer", "raise", CAUSE).ok, true)
            local listed = person.recent()
            test.eq(listed[1].id, "ring-newer")
            test.eq(listed[2].id, "ring-older")
        end)
        test.it("refuses a label or reason that is not one bounded line", function()
            for _, bad in ipairs({"two\nlines", string.rep("x", 161), ""}) do
                local reply = assert(funcs.call("bee.diagnostics:record", {kind = "app", id = "ring-bad", stage = "raise",
                    label = bad, reason = "it raised an unexpected error", cause = CAUSE}))
                test.eq(assert(bounds.object(reply)).code, "INVALID")
            end
        end)
        test.it("tells a reader whether anything was kept since the person last opened the list", function()
            local function summary(request: {[string]: unknown}): {[string]: unknown}
                local reply, problem = funcs.new():with_scope(authority.scope({"bee.tests.diagnostics:reader_policy"}))
                    :call("bee.diagnostics:recent", request)
                assert(not problem, tostring(problem))
                return assert(bounds.object(reply))
            end
            test.eq(summary({seen = true}).ok, true)
            local unseen = summary({summary = true})
            test.eq(unseen.unseen, false)
            test.is_nil(unseen.entries)
            test.eq(record("attempt", "ring-unseen", "raise", CAUSE).ok, true)
            test.eq(summary({summary = true}).unseen, true)
            test.eq(summary({summary = true}).unseen, true)
            test.eq(summary({seen = true}).ok, true)
            test.eq(summary({summary = true}).unseen, false)
        end)
        test.it("refuses a reader who does not hold bee.diagnostics.read", function()
            test.eq(record("service", "ring-denied", "failed", CAUSE).ok, true)
            local reply = read_as("bee.tests.diagnostics:caller_policy")
            test.eq(reply.ok, false)
            test.eq(reply.code, "DENIED")
            test.eq(reply.entries, nil)
        end)
        test.it("keeps the newest 256 causes, each cut on a character boundary at 4 KiB", function()
            local long = "a" .. string.rep("€", 2000)
            for index = 1, 257 do
                test.eq(record("attempt", "full-" .. tostring(index), "raise", long).ok, true)
            end
            test.eq(count("full-"), 256)
            test.eq(entry("attempt", "full-1"), nil)
            local held = assert(entry("attempt", "full-2"))
            test.eq(held.truncated, true)
            test.eq(held.cause, "a" .. string.rep("€", 1365))
            test.not_nil(entry("attempt", "full-257"))
        end)
        test.it("keeps the causes in a file only its owner reads", function()
            test.eq(record("app", "ring-mode", "raise", CAUSE).ok, true)
            local volume = assert(fs.get("bee:diagnostics_files"))
            local info = assert(volume:stat("diagnostics.db"))
            test.eq((assert(bounds.count(info.mode))) % 512, 384)
        end)
        test.it("answers a refused write without any text of the cause", function()
            execute("CREATE TRIGGER ring_refusal BEFORE INSERT ON bee_diagnostics WHEN NEW.subject_id = 'ring-refused' BEGIN SELECT RAISE(ABORT, 'sk-bee-sentinel-ring-51be'); END")
            local reply = record("attempt", "ring-refused", "raise", CAUSE)
            execute("DROP TRIGGER ring_refusal")
            test.eq(reply.ok, false)
            test.eq(reply.code, "STORAGE")
            for _, value in pairs(reply) do
                test.is_nil((tostring(value):find("sentinel", 1, true)))
            end
            test.eq(entry("attempt", "ring-refused"), nil)
        end)
        test.it("refuses a subject outside its kinds", function()
            test.eq(record("thread", "ring-kind", "raise", CAUSE).code, "INVALID")
        end)
    end)
end

return {run = test.run_cases(define_tests)}

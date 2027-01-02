-- SPDX-License-Identifier: MIT
local test = require("test")
local channel = require("channel")
local json = require("json")
local store = require("store")
local funcs = require("funcs")
local authority = require("authority")
local person = require("person")
local ring_file = require("ring_file")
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

local function count(prefix: string): integer
    local held = 0
    for _, item in ipairs(person.recent()) do
        if item.id:sub(1, #prefix) == prefix then held = held + 1 end
    end
    return held
end

local function ask(request: {[string]: unknown}): {[string]: unknown}
    local reply, problem = funcs.new():with_scope(authority.scope({"bee.tests.diagnostics:reader_policy"}))
        :call("bee.diagnostics:recent", request)
    assert(not problem, tostring(problem))
    return assert(bounds.object(reply))
end

local function damaged(restore: () -> (), case: () -> ())
    local ok, failure = pcall(case)
    restore()
    if not ok then error(tostring(failure)) end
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
        test.it("lists and counts a ring written in the stored file format", function()
            local held = ring_file.content()
            ring_file.put([[{"last":7,"opened":7,"entries":[{"seq":7,"kind":"attempt","id":"ring-kept","stage":"raise",
                "label":"Kept","reason":"it raised an unexpected error","recorded_at":1798400000000,"cause":"kept cause","truncated":false}]}]])
            local ok, failure = pcall(function()
                local listed = person.recent()
                test.eq(#listed, 1)
                test.eq(listed[1].cause, "kept cause")
                test.eq(listed[1].recorded_at, 1798400000000)
            end)
            ring_file.put(held)
            if not ok then error(tostring(failure)) end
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
        test.it("keeps the causes in a file and a folder only their owner reads", function()
            test.eq(record("app", "ring-mode", "raise", CAUSE).ok, true)
            local files = ring_file.files()
            test.eq((assert(bounds.count(assert(files:stat(ring_file.FILE)).mode))) % 512, 384)
            test.eq((assert(bounds.count(assert(files:stat(".")).mode))) % 512, 448)
        end)
        test.it("opens the diagnostics folder alone, which holds the ring and nothing else of the node's state", function()
            test.eq(record("app", "ring-alone", "raise", CAUSE).ok, true)
            local names: {string} = {}
            for held in assert(ring_file.files():readdir(".")) do names[#names + 1] = held.name end
            test.eq(table.concat(names, ","), ring_file.FILE)
        end)
        test.it("stores text without control sequences, control bytes, invisible characters or bytes that are no text", function()
            local raw = "refused \255\254\0x\t\226\128\174after\194\155\226\130\r\n\27[31mred\27[0m next"
            local lost = "\239\191\189"
            local reply = assert(funcs.call("bee.diagnostics:record", {kind = "attempt", id = "ring-normal", stage = "raise",
                label = "A\226\128\174b\255\194\155c", reason = "it\255 failed", cause = raw}))
            test.eq(assert(bounds.object(reply)).ok, true)
            local held = assert(entry("attempt", "ring-normal"))
            test.eq(held.cause, "refused " .. lost .. lost .. " x after " .. lost .. lost .. " \nred next")
            test.eq(held.label, "Ab" .. lost .. " c")
            test.eq(held.reason, "it" .. lost .. " failed")
        end)
        test.it("keeps a cause holding bytes that are not text, and the ring stays readable", function()
            local raw = "refused \255\254 \0 \27[31m after \226\130"
            test.eq(record("attempt", "ring-bytes", "raise", raw).ok, true)
            local held = assert(entry("attempt", "ring-bytes"), "the ring is not readable")
            test.contains(held.cause, "refused ")
            test.contains(held.cause, " after ")
            test.eq(record("attempt", "ring-after-bytes", "raise", CAUSE).ok, true)
            test.not_nil(entry("attempt", "ring-bytes"))
        end)
        test.it("keeps every one of many causes recorded at once", function()
            local done: channel.Channel<boolean> = channel.new(40)
            for index = 1, 40 do
                coroutine.spawn(function()
                    done:send(record("attempt", "together-" .. tostring(index), "raise", CAUSE).ok == true)
                end)
            end
            for _ = 1, 40 do test.eq((done:receive()), true) end
            test.eq(count("together-"), 40)
        end)
        test.it("answers a refused write without any text of the cause", function()
            damaged(ring_file.obstruct(), function()
                local reply = record("attempt", "ring-refused", "raise", CAUSE)
                test.eq(reply.ok, false)
                test.eq(reply.code, "STORAGE")
                for _, value in pairs(reply) do
                    test.is_nil((tostring(value):find("sentinel", 1, true)))
                end
            end)
            test.eq(entry("attempt", "ring-refused"), nil)
        end)
        test.it("takes a missing file for an empty ring", function()
            local held = ring_file.content()
            damaged(function() ring_file.put(held) end, function()
                ring_file.put(nil)
                test.eq(#person.recent(), 0)
                test.eq(ask({summary = true}).unseen, false)
                test.eq(record("app", "ring-first", "raise", CAUSE).ok, true)
                test.eq(#person.recent(), 1)
            end)
        end)
        test.it("says an undecodable file is unavailable, and replaces it at the next cause", function()
            local held = ring_file.content()
            damaged(function() ring_file.put(held) end, function()
                for _, broken in ipairs({"not a ring sk-bee-sentinel-ring-51be", "{\"last\":1,\"opened\":0,\"entries\":[{}]}"}) do
                    ring_file.put(broken)
                    for _, request in ipairs({{}, {summary = true}, {seen = true}}) do
                        local reply = ask(request)
                        test.eq(reply.ok, false)
                        test.eq(reply.code, "STORAGE")
                        test.is_nil(reply.entries)
                    end
                    test.eq(record("app", "ring-replaced", "raise", CAUSE).ok, true)
                    local listed = person.recent()
                    test.eq(#listed, 1)
                    test.eq(listed[1].id, "ring-replaced")
                end
            end)
        end)
        test.it("reads the largest ring its bounds allow, and takes a larger file for corrupt", function()
            local rows: {{[string]: unknown}} = {}
            for index = 1, 256 do
                rows[index] = {seq = index, kind = "attempt", id = string.rep("<", 160), stage = string.rep("<", 64),
                    label = string.rep("<", 160), reason = string.rep("<", 160), recorded_at = 9007199254740991,
                    cause = string.rep("<", 4096), truncated = false}
            end
            local largest = assert(json.encode({last = 256, opened = 0, entries = rows}))
            local held = ring_file.content()
            damaged(function() ring_file.put(held) end, function()
                ring_file.put(largest)
                test.eq(#person.recent(), 256)
                test.eq(record("app", "ring-largest", "raise", CAUSE).ok, true)
                test.is_true(#largest <= store.MAX_FILE_BYTES, "the bound is below a full ring")
                ring_file.put(largest .. string.rep(" ", store.MAX_FILE_BYTES - #largest))
                test.eq(#person.recent(), 256)
                ring_file.put(largest .. string.rep(" ", store.MAX_FILE_BYTES + 1 - #largest))
                for _, request in ipairs({{}, {summary = true}, {seen = true}}) do
                    test.eq(ask(request).code, "STORAGE")
                end
                test.eq(record("app", "ring-oversize", "raise", CAUSE).ok, true)
                test.eq(#person.recent(), 1)
            end)
        end)
        test.it("lets only a reader of causes mark the list as opened", function()
            local reply, problem = funcs.new():with_scope(authority.scope({"bee.tests.diagnostics:caller_policy"}))
                :call("bee.diagnostics:record", {opened = 1})
            assert(not problem, tostring(problem))
            test.eq(assert(bounds.object(reply)).code, "DENIED")
        end)
        test.it("refuses a subject outside its kinds", function()
            test.eq(record("thread", "ring-kind", "raise", CAUSE).code, "INVALID")
        end)
    end)
end

return {run = test.run_cases(define_tests)}

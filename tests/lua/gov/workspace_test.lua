-- SPDX-License-Identifier: MIT
-- Overlay authoring and freezing: deterministic measurement, revision fencing,
-- and hostile path rejection.
local test = require("test")
local json = require("json")
local uuid = require("uuid")
local author = require("author")

local WS = string.rep("c", 32)
local OWNER = "author-unit"

local function sample_entries(): string
    return assert(json.encode({
        {id = "app.wsdemo:app", kind = "process.lua", meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "WS Demo", revision = "1",
            instance_policy = "singleton", menus = {"bee.tests.gov:unplaced_menu"},
        }}, data = {source = "file://main.lua", method = "main"}},
    }))
end

local function define_tests()
    test.describe("Governance overlay authoring and freeze", function()
        test.it("writes files with revision checks, replays idempotently, and freezes deterministically", function()
            local id = "wsdemo" .. assert(uuid.v4()):gsub("-", ""):sub(1, 8)
            local c = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "create", overlay_id = id, expected_revision = 0, idempotency_key = id .. "-c",
            })))
            test.is_true(c.ok, tostring(c.message))
            local p1 = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "put", overlay_id = id, expected_revision = 1, idempotency_key = id .. "-p1",
                path = "main.lua", content = "return {main = function() end}",
            })))
            test.is_true(p1.ok, tostring(p1.message))
            local p2 = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "put", overlay_id = id, expected_revision = 2, idempotency_key = id .. "-p2",
                path = "entries.json", content = sample_entries(),
            })))
            test.is_true(p2.ok, tostring(p2.message))
            local f1 = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "freeze", overlay_id = id, expected_revision = 3, idempotency_key = id .. "-f1",
            })))
            test.is_true(f1.ok, tostring(f1.message))
            local f1_replay = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "freeze", overlay_id = id, expected_revision = 3, idempotency_key = id .. "-f1",
            })))
            test.is_true(f1_replay.ok)
            test.is_true(f1_replay.replayed)
            local art, aerr = author.freeze(WS, id, 4, {owner_id = OWNER, node = "local", version = "1.0.0"})
            test.not_nil(art, tostring(aerr and aerr.message))
            test.eq(assert(art).title, "WS Demo")
        end)

        test.it("rejects hostile paths before touching storage", function()
            for _, bad in ipairs({"/absolute", "dir\\file", "C:drive", "../escape", "dir/../escape", "dir//file", "dir/", ""}) do
                local decoded = author.decode_overlay({
                    operation = "put", overlay_id = "badpath", expected_revision = 1,
                    idempotency_key = "k1", path = bad, content = "x",
                })
                test.is_nil(decoded, bad)
            end
        end)
    end)
end

return test.run_cases(define_tests)

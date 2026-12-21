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
            test.eq(f1.value and f1.value.revision, 3)
            local digest1 = f1.value and f1.value.digest
            test.not_nil(digest1)
            local f1_replay = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "freeze", overlay_id = id, expected_revision = 3, idempotency_key = id .. "-f1",
            })))
            test.is_true(f1_replay.ok)
            test.is_true(f1_replay.replayed)
            test.eq(f1_replay.value and f1_replay.value.digest, digest1)
            -- Reusing an idempotency_key for a different request conflicts.
            local idem_conflict = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "put", overlay_id = id, expected_revision = 3, idempotency_key = id .. "-f1",
                path = "main.lua", content = "return {main = function() return 2 end}",
            })))
            test.is_false(idem_conflict.ok)
            test.eq(idem_conflict.code, "CONFLICT")
            -- Freezing does not advance revision: rev 4 fails, rev 3 succeeds.
            local stale_art, stale_err = author.freeze(WS, id, 4, {owner_id = OWNER, node = "local", version = "1.0.0"})
            test.is_nil(stale_art)
            test.eq(stale_err and stale_err.code, "CONFLICT")
            local art, aerr = author.freeze(WS, id, 3, {owner_id = OWNER, node = "local", version = "1.0.0"})
            test.not_nil(art, tostring(aerr and aerr.message))
            test.eq(assert(art).title, "WS Demo")
            -- Mutating after freeze advances revision and changes snapshot digest
            -- while keeping the earlier frozen snapshot readable.
            local p3 = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "put", overlay_id = id, expected_revision = 3, idempotency_key = id .. "-p3",
                path = "main.lua", content = "return {main = function() return 2 end}",
            })))
            test.is_true(p3.ok, tostring(p3.message))
            test.eq(p3.value and p3.value.revision, 4)
            local f2 = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "freeze", overlay_id = id, expected_revision = 4, idempotency_key = id .. "-f2",
            })))
            test.is_true(f2.ok, tostring(f2.message))
            test.is_false((f2.value and f2.value.digest) == digest1)
            local snap_list = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "list", overlay_id = id, snapshot_digest = digest1,
            })))
            test.is_true(snap_list.ok, tostring(snap_list.message))
            test.eq(snap_list.value and snap_list.value.revision, 3)
            -- File/directory path collisions are refused atomically.
            local collision = author.execute(WS, OWNER, assert(author.decode_overlay({
                operation = "put", overlay_id = id, expected_revision = 4, idempotency_key = id .. "-col",
                path = "main.lua/child.lua", content = "return 1",
            })))
            test.is_false(collision.ok)
            test.eq(collision.code, "INVALID")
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

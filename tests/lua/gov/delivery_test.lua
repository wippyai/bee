-- SPDX-License-Identifier: MIT
-- Application versions remain inert and destination-independent through generic
-- Hive Sync replication via share.lua.
local test = require("test")
local share = require("share")
local artifact = require("artifact")

local function sample(version: string, maker: string?): artifact.Artifact
    return assert((artifact.create({
        {id = "app.sharedemo:app", kind = "process.lua", meta = {type = "bee.application", application = {
            api_version = 1, lifetime = "view", title = "Share Demo", revision = "1",
            instance_policy = "singleton", menus = {"bee.shell:apps_menu"},
        }}, data = {source = "return {main = function() end}", method = "main"}},
    }, {node = "node-share-source", component = "app.sharedemo", version = version, maker = maker or ""})))
end

local function define_tests()
    test.describe("Governance application sharing", function()
        test.it("publishes one destination-independent immutable version and reads it back", function()
            local art = sample("1.0.0", "Claude Code")
            local digest, err = share.send("node-share-source", art)
            test.not_nil(digest, tostring(err and err.message))
            local listed = share.available("any-workspace")
            local found: share.Available? = nil
            for _, item in ipairs(listed) do
                if item.digest == art.digest and item.origin.node == "node-share-source" and item.origin.version == "1.0.0" then
                    found = item
                end
            end
            local item = assert(found, "published version must appear in share.available")
            test.eq(item.title, "Share Demo")
            test.eq(item.origin.maker, "Claude Code")
            local fetched, rerr = share.read(item.origin.node, item.version_key, item.descriptor_digest)
            test.not_nil(fetched, tostring(rerr and rerr.message))
            test.eq(assert(fetched).digest, art.digest)
            test.eq(assert(fetched).bytes, art.bytes)
        end)

        test.it("refuses tampered descriptor digests when reading a shared version", function()
            local art = sample("1.0.1")
            assert((share.send("node-share-source", art)))
            local listed = share.available("any-workspace")
            local found: share.Available? = nil
            for _, item in ipairs(listed) do
                if item.digest == art.digest and item.origin.version == "1.0.1" then found = item end
            end
            local item = assert(found)
            local fetched, err = share.read(item.origin.node, item.version_key, string.rep("0", 64))
            test.is_nil(fetched)
            test.not_nil(err)
        end)
    end)
end

return test.run_cases(define_tests)

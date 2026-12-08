-- MIT. Application versions remain inert and destination-independent through generic Hive replication.
local test = require("test")
local delivery = require("delivery")
local artifact = require("artifact")
local version = require("version")

local function application(selected_version: string, author: string?): delivery.Delivery
    local exact = assert(artifact.create({{id = "sample.app:definition", kind = "registry.entry",
        data = {value = selected_version}}}))
    local result, result_error = delivery.create({schema_revision = delivery.SCHEMA,
        source_node = "node-source", source_workspace = "team/application",
        component = "sample/app", version = selected_version, author = author,
        artifact = {bytes = exact.bytes, digest = exact.digest}})
    if not result then error(tostring(result_error)) end
    return result
end

local function titled(declared: string?): delivery.Delivery
    local exact = assert(artifact.create({{id = "sample.app:definition", kind = "process.lua",
        meta = {type = "bee.application", application = {title = declared, revision = "1", menus = {"bee.shell:apps_menu"}}},
        data = {source = "return {main = function() end}", method = "main"}}}))
    return assert(delivery.create({schema_revision = delivery.SCHEMA, source_node = "node-source",
        source_workspace = "team/application", component = "sample/app", version = "v1",
        artifact = {bytes = exact.bytes, digest = exact.digest}}))
end

local function define_tests()
    test.describe("Governance application delivery", function()
        test.it("publishes one destination-independent immutable version", function()
            local item = application("v1")
            test.eq(delivery.SCHEMA, "bee.governance-application-version@2")
            local descriptor = assert(delivery.descriptor(item))
            local decoded = assert(delivery.decode(item.bytes, item.digest))
            local verified = assert(delivery.verify_descriptor(descriptor, decoded))
            test.eq(verified.owner_id, "node-source")
            test.eq(verified.feed, "governance.application_versions")
            test.eq(verified.object_id, "sample/app")
            test.eq(verified.version_id, "v1")
            test.eq(verified.key, item.key)
            test.eq(verified.content_kind, "bee.governance-application-version@2")
            test.eq(decoded.value.source_workspace, "team/application")
            test.eq(decoded.value.component, "sample/app")
            test.eq(decoded.value.artifact.bytes, item.value.artifact.bytes)
            test.is_nil(decoded.manifest.destination_node)
            test.is_nil(decoded.manifest.destination_workspace)
        end)

        test.it("names the authoring agent in the version and its manifest, and keeps older versions unchanged", function()
            local plain = application("v1")
            test.is_nil(plain.value.author)
            test.is_nil(plain.manifest.author)
            local named = application("v1", "Claude Code")
            test.eq(named.value.author, "Claude Code")
            test.eq(named.manifest.author, "Claude Code")
            test.eq(named.key, plain.key)
            test.eq(named.slot, plain.slot)
            test.is_false(named.digest == plain.digest)
            local decoded = assert(delivery.decode(named.bytes, named.digest))
            test.eq(decoded.manifest.author, "Claude Code")
            local descriptor = assert(delivery.descriptor(named))
            test.not_nil(delivery.verify_descriptor(descriptor, decoded))
            test.eq(descriptor.manifest.author, "Claude Code")
        end)

        test.it("carries the title its application declares in the manifest, so a receiver names the version before it holds the artifact", function()
            local item = titled("Hive Tasks")
            test.eq(item.manifest.title, "Hive Tasks")
            local descriptor = assert(delivery.descriptor(item))
            test.eq(descriptor.manifest.title, "Hive Tasks")
            test.is_nil(titled(nil).manifest.title)
            test.is_nil(application("v1").manifest.title)
        end)

        test.it("verifies a descriptor made before manifests carried titles, and refuses one with another title", function()
            local item = titled("Hive Tasks")
            local older = assert(delivery.descriptor(item))
            local manifest: {[string]: unknown} = {}
            for key, value in pairs(older.manifest) do manifest[key] = value end
            manifest.title = nil
            local untitled = assert(delivery.descriptor(titled(nil)))
            local rebuilt = assert(version.create(older.owner_id, older.feed, older.key, older.object_id, older.version_id,
                older.content_digest, older.content_kind, older.total_bytes, manifest))
            test.not_nil(delivery.verify_descriptor(rebuilt, item))
            manifest.title = "Another"
            local other = assert(version.create(older.owner_id, older.feed, older.key, older.object_id, older.version_id,
                older.content_digest, older.content_kind, older.total_bytes, manifest))
            test.is_nil(delivery.verify_descriptor(other, item))
            test.is_nil(untitled.manifest.title)
        end)

        test.it("refuses an author that is not one short line", function()
            local exact = assert(artifact.create({{id = "sample.app:definition", kind = "registry.entry", data = {value = "v1"}}}))
            for _, author in ipairs({"", "two\nlines", string.rep("x", 81)}) do
                local created = delivery.create({schema_revision = delivery.SCHEMA, source_node = "node-source",
                    source_workspace = "team/application", component = "sample/app", version = "v1", author = author,
                    artifact = {bytes = exact.bytes, digest = exact.digest}})
                test.is_nil(created)
            end
        end)

        test.it("refuses content, descriptor, manifest and logical-key substitution", function()
            local item = application("v1")
            test.is_nil(delivery.decode(item.bytes .. " ", item.digest))
            local descriptor = assert(delivery.descriptor(item))
            descriptor.manifest.component = "another/app"
            test.is_nil(delivery.verify_descriptor(descriptor, item))

            local second = application("v2")
            local wrong = assert(version.create("node-source", delivery.FEED, item.key,
                "sample/app", "v2", second.digest, delivery.CONTENT_KIND,
                #second.bytes, second.manifest))
            test.is_nil(delivery.verify_descriptor(wrong, second))
            test.is_false(item.key == second.key)
        end)
    end)
end

return test.run_cases(define_tests)

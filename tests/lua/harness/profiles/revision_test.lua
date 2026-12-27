-- SPDX-License-Identifier: MIT
-- A profile is read in the current schema revision only.
local test = require("test")
local bounds = require("bounds")
local funcs = require("funcs")
local hash = require("hash")
local system = require("system")
local uuid = require("uuid")
local form = require("form")
local protocol = require("protocol")
local sync = require("sync")
type Object = {[string]: unknown}
local function fresh(): string
    local id, err = uuid.v7()
    if not id then error(tostring(err)) end
    return id
end
local function other(revision: string?): Object
    return {schema_revision = revision, name = "Coding", definition_ref = "bee.driver.codex.profiles:research_batch",
        driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {}, bee = {mcp = {}}}
end
local function refusal(revision: string?): string
    local held = revision and "schema_revision " .. revision or "no readable schema_revision"
    return "profile has " .. held .. "; Bee reads bee.agent-profile@3. Create the profile again."
end
local function call(request: Object): Object
    local raw, err = funcs.call("bee.harness.binding:call", request)
    if err then error(tostring(err)) end
    local reply = assert(bounds.object(raw))
    if reply.ok ~= true then error(tostring(reply.code) .. ": " .. tostring(reply.message)) end
    return assert(bounds.object(reply.value))
end
-- record writes a stored value directly into the workspace feed, as a folder
-- written by another revision holds it.
local function record(workspace: string, profile_id: string, value: Object)
    local store = assert(sync.open({owner = assert(system.node.id())}))
    local written = store:append({feed = "harness.profiles:" .. assert(hash.sha256(workspace)), projection_key = profile_id,
        event_id = fresh(), idempotency_key = fresh(), event_type = "harness.profile.changed", expected_revision = 0,
        projection_value = value, payload = {}})
    assert(store:close())
    if not written.ok then error(tostring(written.message)) end
end
local function define_tests()
    test.describe("Profile schema revision", function()
        test.it("refuses every other revision naming the one it has and the one Bee reads", function()
            for _, revision in ipairs({"bee.agent-profile@1", "bee.agent-profile@2", "bee.agent-profile-migration@1", "bee.agent-profile@4"}) do
                local profile, err = protocol.profile(other(revision))
                test.is_nil(profile)
                test.eq(err, refusal(revision))
            end
            local profile, err = protocol.profile(other(nil))
            test.is_nil(profile)
            test.eq(err, refusal(nil))
        end)
        test.it("refuses a field the current schema does not declare", function()
            for _, field in ipairs({"presentation", "budgets", "supervision"}) do
                local value = other("bee.agent-profile@3")
                value[field] = {}
                test.is_nil(protocol.profile(value))
            end
        end)
        test.it("answers a stored profile of another revision with the refusal and leaves it as recorded", function()
            local workspace, profile_id = "profile-revision-" .. fresh(), fresh()
            record(workspace, profile_id, other("bee.agent-profile@2"))
            for _ = 1, 2 do
                local read = call({operation = "get", workspace_id = workspace, profile_id = profile_id})
                test.eq(read.revision, 1)
                test.is_nil(read.profile)
                local diagnostic = assert(bounds.object(read.diagnostic))
                test.eq(assert(bounds.array(diagnostic.reasons, 1))[1], refusal("bee.agent-profile@2"))
                test.is_nil(diagnostic.draft)
                test.eq(assert(bounds.object(diagnostic.source)).schema_revision, "bee.agent-profile@2")
            end
            local listed = call({operation = "list", workspace_id = workspace})
            test.eq(#assert(bounds.array(listed.items, 4)), 1)
        end)
        test.it("opens a stored profile of another revision only to show the refusal and remove it", function()
            local workspace, profile_id = "profile-revision-" .. fresh(), fresh()
            record(workspace, profile_id, other("bee.agent-profile@2"))
            for _, choice in ipairs({{title = "Coding"}, {title = "Coding", definition_ref = "bee.driver.codex.profiles:research_batch"}}) do
                local opened, err = form.load(workspace, {title = choice.title, definition_ref = choice.definition_ref,
                    saved_profile_id = profile_id, saved_profile_revision = 1}, false)
                if not opened then error(tostring(err)) end
                test.is_nil(opened.repair_json)
                local saved, save_error = form.save(opened)
                test.is_false(saved)
                test.eq(save_error, refusal("bee.agent-profile@2"))
            end
            local opened = assert(form.load(workspace, {title = "Coding", saved_profile_id = profile_id, saved_profile_revision = 1}, false))
            test.is_true(form.remove(opened))
        end)
    end)
end
return test.run_cases(define_tests)

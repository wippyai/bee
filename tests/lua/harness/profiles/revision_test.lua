-- SPDX-License-Identifier: MIT
-- A profile is read in the current schema revision only.
local test = require("test")
local bounds = require("bounds")
local funcs = require("funcs")
local hash = require("hash")
local system = require("system")
local uuid = require("uuid")
local form = require("form")
local view = require("view")
local appearance = require("appearance")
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
    return "profile has " .. held .. "; Bee reads bee.agent-profile@3"
end
-- stored_refusal is what a stored value of another revision answers: it can
-- only be removed.
local function stored_refusal(revision: string): string
    return refusal(revision) .. ". Remove it and create it again."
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
    test.describe("Profile names", function()
        test.it("shortens a long title at a character boundary and keeps the suffix", function()
            local suffix = " · local"
            local room = protocol.MAX_NAME_BYTES - #suffix
            for _, character in ipairs({"é", "€", "😀"}) do
                for offset = 0, #character - 1 do
                    local title = ("a"):rep(offset) .. character:rep(protocol.MAX_NAME_BYTES)
                    local kept = ("a"):rep(offset) .. character:rep(math.floor((room - offset) / #character))
                    test.eq(protocol.default_name(title, false), kept .. suffix)
                end
            end
        end)
    end)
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
                test.eq(assert(bounds.array(diagnostic.reasons, 1))[1], stored_refusal("bee.agent-profile@2"))
                test.eq(diagnostic.title, "Unreadable profile")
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
                test.eq(save_error, stored_refusal("bee.agent-profile@2"))
            end
            local opened = assert(form.load(workspace, {title = "Coding", saved_profile_id = profile_id, saved_profile_revision = 1}, false))
            test.is_true(form.remove(opened))
        end)
        test.it("keeps a stored profile of another revision unchanged through a driver change and a save", function()
            local workspace, profile_id = "profile-revision-" .. fresh(), fresh()
            record(workspace, profile_id, other("bee.agent-profile@2"))
            local opened = assert(form.load(workspace, {title = "Coding", saved_profile_id = profile_id, saved_profile_revision = 1}, false))
            local changed, change_error = form.change_driver(opened, {definition_ref = "bee.driver.claude.profiles:default_window", title = "Claude Code"})
            if not changed then error(tostring(change_error)) end
            local saved, save_error = form.save(changed)
            test.is_false(saved)
            test.eq(save_error, stored_refusal("bee.agent-profile@2"))
            local raw = assert(funcs.call("bee.harness.binding:call", {operation = "put", workspace_id = workspace, profile_id = profile_id,
                expected_revision = 1, idempotency_key = fresh(), profile = other("bee.agent-profile@3")}))
            local reply = assert(bounds.object(raw))
            test.eq(reply.ok, false)
            test.eq(reply.message, stored_refusal("bee.agent-profile@2"))
            local read = call({operation = "get", workspace_id = workspace, profile_id = profile_id})
            test.eq(read.revision, 1)
            test.eq(assert(bounds.object(assert(bounds.object(read.diagnostic)).source)).schema_revision, "bee.agent-profile@2")
        end)
        test.it("offers only removal on screen for a stored profile of another revision", function()
            local workspace, profile_id = "profile-revision-" .. fresh(), fresh()
            record(workspace, profile_id, other("bee.agent-profile@2"))
            local opened = assert(form.load(workspace, {title = "Coding", saved_profile_id = profile_id, saved_profile_revision = 1}, false))
            local state = view.new(opened, function(_: string, _: {[string]: unknown})
                return {ok = false, error = {code = "UNAVAILABLE", message = "No call expected"}, replayed = false}
            end, {{definition_ref = "bee.driver.claude.profiles:default_window", title = "Claude Code"}})
            local function screen(): string
                return (table.concat(view.draw(200, 60, appearance.defaults(), state).rows, "\n"):gsub("\27%[[0-9;]*m", ""))
            end
            for _ = 1, 2 do
                local shown = screen()
                test.contains(shown, "bee.agent-profile@2")
                test.contains(shown, "Remove")
                test.is_nil((shown:find("Driver:", 1, true)))
                test.is_nil((shown:find("Name:", 1, true)))
                test.is_nil((shown:find("Save", 1, true)))
                test.is_nil((shown:find("Advanced", 1, true)))
                test.is_nil(view.action(state, "save"))
                view.action(state, "advanced")
            end
        end)
        test.it("copies no profile from a stored value of another revision", function()
            local workspace, profile_id = "profile-revision-" .. fresh(), fresh()
            record(workspace, profile_id, other("bee.agent-profile@2"))
            local copied, reason = form.load(workspace, {title = "Coding", saved_profile_id = profile_id, saved_profile_revision = 1}, true)
            test.is_nil(copied)
            test.eq(reason, stored_refusal("bee.agent-profile@2"))
        end)
        test.it("refuses a schema revision that is not a readable line", function()
            for _, revision in ipairs({{}, 3, "bee.agent-profile@3\27[31m", string.rep("x", 200), ""}) do
                local value = other(nil)
                value.schema_revision = revision
                local profile, err = protocol.profile(value)
                test.is_nil(profile)
                test.eq(err, refusal(nil))
            end
        end)
        test.it("keeps an oversized invalid field intact and replaces the diagnosed profile with one compare-and-set", function()
            local workspace, profile_id = "profile-revision-" .. fresh(), fresh()
            local broken = other("bee.agent-profile@3")
            broken.provider = {system_prompt_append = string.rep("x", 8000)}
            record(workspace, profile_id, broken)
            local read = call({operation = "get", workspace_id = workspace, profile_id = profile_id})
            test.eq(read.revision, 1)
            local diagnostic = assert(bounds.object(read.diagnostic))
            local source = assert(bounds.object(assert(bounds.object(diagnostic.source)).provider))
            test.eq(source.system_prompt_append, string.rep("x", 8000))
            test.not_nil(diagnostic.draft)
            test.eq(diagnostic.title, "Coding")
            local repaired = other("bee.agent-profile@3")
            local put = {operation = "put", workspace_id = workspace, profile_id = profile_id, expected_revision = 1,
                idempotency_key = fresh(), profile = repaired}
            test.eq(call(put).revision, 2)
            put.idempotency_key = fresh()
            local stale = assert(bounds.object(assert(funcs.call("bee.harness.binding:call", put))))
            test.eq(stale.ok, false)
            test.eq(call({operation = "get", workspace_id = workspace, profile_id = profile_id}).revision, 2)
        end)
    end)
end
return test.run_cases(define_tests)

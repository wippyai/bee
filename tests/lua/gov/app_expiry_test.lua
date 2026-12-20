-- SPDX-License-Identifier: MIT
-- An install whose approval expires or is denied does not install; asking
-- again raises a fresh approval, approving installs, and sharing publishes.
local test = require("test")
local test_fixtures = require("test_fixtures")
local funcs = require("funcs")
local security = require("security")
local registry = require("registry")
local bounds = require("bounds")
local json = require("json")
local harness = require("harness")
local guide = require("guide")
local governed = require("governed")
local library = require("library")
local principals = require("principals")

local OVERLAY = "expiryapp"
local NAMESPACE = "app." .. OVERLAY
local MENU = "bee.tests.gov:unplaced_menu"
local POLICY = "workspace-application-delivery"
local clock = require("clock")
local TTL_MS = 1500
type Object = {[string]: unknown}

local function version(): {Object}
    local entries: {Object} = {}
    for _, entry in ipairs(guide.example()) do entries[#entries + 1] = entry end
    local renamed = assert(json.encode(entries)):gsub(guide.NAMESPACE:gsub("%p", "%%%0"), NAMESPACE)
        :gsub("bee%.shell:apps_menu", MENU)
    return assert(json.decode(renamed)) :: {Object}
end

local function short_window(): () -> ()
    local function window(ttl: integer?): integer?
        local entry = assert(registry.get("bee.security.approvals:approver_policies"))
        local data = assert(bounds.object(entry.data))
        local before: integer? = nil
        for _, raw in ipairs(principals.objects(data.policies)) do
            if raw.name == POLICY then
                before = math.floor(assert(tonumber(raw.max_ttl_ms)))
                if ttl then raw.max_ttl_ms = ttl end
            end
        end
        local changes = registry.snapshot():changes()
        changes:update(entry)
        assert(changes:apply())
        return before
    end
    local original = assert(window(TTL_MS))
    local restored = false
    return function()
        if not restored then window(original); restored = true end
    end
end

local function reconcile()
    local owner = funcs.new():with_actor(security.new_actor("bee.approvals.outbox"))
        :with_scope(security.new_scope({assert(security.policy("bee.security.approvals:approval_owner_policy"))}))
    harness.value(harness.reply(owner:call("bee.approvals.binding:reconcile", {})))
end

local function shown(workspace: string): library.State
    local state = library.new(workspace)
    local installs = harness.value(harness.library(workspace, {operation = "list"}))
    test.is_true(governed.apply_list(state.governed, governed.reply({ok = true, value = installs})))
    local available = harness.value(harness.library(workspace, {operation = "available"}))
    test.is_true(governed.apply_available(state.governed, governed.reply({ok = true, value = available})))
    return state
end

local function row_of(state: library.State, tab: library.Tab): library.Row?
    for _, row in ipairs(library.rows(state, tab)) do
        if row.app == OVERLAY then return row end
    end
    return nil
end

local function define_tests()
    test.describe("an install that ends without approval", function()
        test.after_all(test_fixtures.registry_cleanup(true))
        test.it("leaves out an expired or denied approval and installs when asked again", function()
            clock.with_clock(function(advance)
                local restore = short_window()
                local done, failure = pcall(function()
                    local workspace = harness.isolated("expiry")
                    local writer = harness.author(workspace, "expiry")
                    local before = harness.running()

                    local digest = harness.freeze(writer, OVERLAY, version(), "1.0.0")
                    local first = harness.value(harness.request(writer, OVERLAY, workspace, "1.0.0", digest))
                    test.eq(first.phase, "waiting for you")
                    advance(TTL_MS + 500)
                    reconcile()
                    restore()
                    harness.drain()
                    harness.close_presented(before)

                    local reported = harness.value(harness.reply(writer:call("bee.gov:delivery_call", {operation = "status",
                        workspace_id = workspace, source_overlay_id = OVERLAY, version = "1.0.0"})))
                    test.eq(reported.phase, "left out")
                    test.is_nil((registry.get(NAMESPACE .. ":app")))

                    -- Request again and deny: still not installed.
                    local second = harness.value(harness.request(writer, OVERLAY, workspace, "1.0.0", digest))
                    test.eq(second.phase, "waiting for you")
                    test.neq(second.approval_id, first.approval_id)
                    harness.answer(workspace, second.approval_id, "denied")
                    harness.drain()
                    harness.close_presented(before)
                    local denied_status = harness.value(harness.reply(writer:call("bee.gov:delivery_call", {operation = "status",
                        workspace_id = workspace, source_overlay_id = OVERLAY, version = "1.0.0"})))
                    test.eq(denied_status.phase, "left out")
                    test.is_nil((registry.get(NAMESPACE .. ":app")))

                    -- Request again and approve: installs cleanly and shares with the hive.
                    local again = harness.value(harness.request(writer, OVERLAY, workspace, "1.0.0", digest))
                    test.eq(again.phase, "waiting for you")
                    test.neq(again.approval_id, first.approval_id)
                    test.neq(again.approval_id, second.approval_id)
                    test.eq(harness.settle(writer, OVERLAY, workspace, again, "1.0.0").phase, "installed")
                    harness.close_presented(before)
                    local installed = shown(workspace)
                    local row = assert(row_of(installed, "installed"))
                    test.eq(row.status, "Installed")

                    test.is_true(library.can_share(row), "made here " .. tostring(row.made_here) .. " source " .. row.source)
                    local shared_request = governed.share_request(installed.governed, OVERLAY, "1.0.0")
                    test.eq(shared_request.operation, "publish")
                    local published = harness.value(harness.share(workspace, OVERLAY, "1.0.0"))
                    test.is_true(published.published == true, json.encode(published))
                    test.eq(published.version, "1.0.0")
                end)
                restore()
                if not done then error(tostring(failure)) end
            end)
        end)
    end)
end

return test.run_cases(define_tests)

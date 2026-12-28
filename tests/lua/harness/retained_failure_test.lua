-- SPDX-License-Identifier: MIT
-- A retained managed window whose terminal does not start keeps the cause for
-- the person under the authority its session owner and executor hold.
local test = require("test")
local registry = require("registry")
local application = require("application")
local security = require("security")
local process = require("process")
local channel = require("channel")
local time = require("time")
local tty = require("tty")
local uuid = require("uuid")
local eventbus = require("events")
local sql = require("sql")
local bounds = require("bounds")
local recovery = require("recovery")
local person = require("person")
local sentinels = require("sentinels")

local WORKSPACE = string.rep("c", 32)
local DEFINITION = "bee.tests.harness:window_ready_definition"
local EXECUTOR = "bee.harness.service:presentation_executor"

local function apply(entry: {[string]: unknown})
    local changes = assert(registry.snapshot()):changes()
    changes:update(entry)
    assert(changes:apply())
end

-- owner_scope is what the session owner holds: its named execution scope and
-- the policies its process entry declares.
local function owner_scope(): security.Scope
    local held = assert(security.named_scope("bee.harness.security:presentation_execution_scope"))
    local data = assert(bounds.object(assert(registry.get("bee.harness.service:presentation_owner")).data))
    local declared = assert(bounds.object(data.security))
    for _, name in ipairs(assert(bounds.ids(declared.policies))) do held = held:with(assert(security.policy(name))) end
    return held
end

local function define_tests()
    test.describe("Retained window failure", function()
        test.it("keeps the cause of a terminal that does not start", function()
            local original = assert(registry.get(EXECUTOR))
            local refusing = assert(registry.get(EXECUTOR))
            assert(bounds.object(assert(bounds.object(refusing.data)).imports)).windows = "bee.tests.harness:refused_windows"
            apply(refusing)
            local view = assert(tty.viewport({width = 160, height = 16}))
            local events = assert(process.events())
            local instance = "retained-refused-" .. assert(uuid.v7())
            local principal = assert(application.actor(WORKSPACE, instance,
                assert(application.definition("bee.harness.app:app")), 1))
            local pid: string? = nil
            local subscription = assert(eventbus.subscribe("bee.attention", "failure.kept"))
            local notices = subscription:channel()
            local ok, failure = pcall(function()
                pid = tostring(assert(process.with_options({terminal = assert(view:grant())})
                    :with_context({["bee.workspace_id"] = WORKSPACE}):with_actor(principal):with_scope(owner_scope())
                    :spawn_monitored(EXECUTOR, "bee:workers", {version = 1, broker_pid = process.pid(),
                        workspace_pid = process.pid(), workspace_id = WORKSPACE, instance_id = instance, view_id = instance,
                        definition_id = "bee.harness.app:app", execution_generation = 1, definition_revision = "1",
                        registry_revision = "1", launch_token = assert(uuid.v7()), resume_schema = recovery.SCHEMA,
                        resume_state = "", arguments = {DEFINITION}}, "retained-refused")))
                local deadline = time.after("30s")
                while true do
                    local shown = table.concat(assert(view:snapshot()).rows, "\n")
                    test.is_nil(sentinels.leaked(shown))
                    if shown:find("Agent launch failed", 1, true) then break end
                    local selected = channel.select({events:case_receive(), deadline:case_receive(), time.after("100ms"):case_receive()})
                    assert(selected.channel ~= deadline, "the refused window did not report: " .. shown)
                    assert(not (selected.channel == events and selected.value.kind == process.event.EXIT
                        and tostring(selected.value.from) == pid), "the refused window ended: " .. shown)
                end
                local db = assert(sql.get("bee:db"))
                local rows = assert(db:query("SELECT attempt_id FROM bee_attempts WHERE owner_id = ?", {principal:id()}))
                db:release()
                test.eq(#rows, 1)
                local held = assert(person.entry("attempt", tostring(rows[1].attempt_id)), "the refusal's text is not kept")
                test.eq(held.stage, "terminal_start")
                test.contains(held.cause, sentinels.CREDENTIAL)
                test.contains((table.concat(assert(view:snapshot()).rows, " "):gsub("%s+", " ")), "Recent failures")
                local raised = channel.select({notices:case_receive(), time.after("10s"):case_receive()})
                assert(raised.channel == notices, "the failed start raised no notice")
                local data = assert(bounds.object(raised.value.data))
                test.eq(data.subject, rows[1].attempt_id)
                test.is_nil(sentinels.leaked(tostring(data.subject)))
            end)
            if pid then process.cancel(pid, "retained failure test complete") end
            view:close()
            subscription:close()
            apply(original)
            if not ok then error(tostring(failure)) end
        end)
    end)
end
return test.run_cases(define_tests)

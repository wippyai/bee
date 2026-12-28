-- MIT. A fresh boot must retain the Hive name and serve a real display under
-- the display command's declared authority, including in strict security mode.
local test = require("test")
local funcs = require("funcs")
local process = require("process")
local channel = require("channel")
local system = require("system")
local time = require("time")
local tty = require("tty")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")
local sql = require("sql")

local SERVICE = "bee.hive.service:supervisor_service"
local NAME = "bee.hive.supervisor"

local function diagnostic(): string
    local state = assert(system.supervisor.state(SERVICE))
    return state.status .. ": " .. tostring(state.details)
end

local function attempts(): integer
    local db = assert(sql.get("bee:db"))
    local rows = assert(db:query("SELECT COUNT(*) AS attempts FROM bee_test_boot_probe"))
    db:release()
    return math.floor(tonumber(rows[1].attempts) or 0)
end

-- keep_failure leaves one cause behind for the restarted node to show.
local function keep_failure()
    local scope = assert(security.new_scope({assert(security.policy("bee.diagnostics.security:capture"))}))
    local reply, problem = funcs.new():with_scope(scope):call("bee.diagnostics:record", {kind = "attempt", id = "boot-kept",
        stage = "raise", label = "Kept Across Restart", reason = "it raised an unexpected error", cause = "refused boot-kept-cause"})
    assert(not problem, tostring(problem))
    assert(reply and reply.ok == true, "the cause was not kept")
end

-- keeps is false on a node whose diagnostics file cannot be used.
local function define_tests(fault: boolean, keeps: boolean)
    test.describe("Fresh node boot residency", function()
        test.it("registers the Hive supervisor and serves a display desktop", function()
            if fault then test.eq(attempts(), 1, "the injected boot probe must have failed before display attachment") end
            local holder, lookup_error = process.registry.lookup(NAME, process.registry.LOCAL)
            test.not_nil(holder, NAME .. " did not register: " .. tostring(lookup_error) .. "; " .. diagnostic())
            local entry = assert(registry.get("bee.shell:main"))
            local meta = assert(bounds.object(entry.meta))
            local command = assert(bounds.object(meta.command))
            local declared = assert(bounds.object(command.security))
            local actor = assert(bounds.object(declared.actor))
            local policies: {security.Policy} = {}
            for _, id in ipairs(assert(bounds.ids(declared.policies))) do
                policies[#policies + 1] = assert(security.policy(id))
            end
            local view = assert(tty.viewport({width = 100, height = 30}))
            local lifecycle = assert(process.events())
            local updates = assert(view:updates())
            local pid = assert(process.with_options({terminal = assert(view:grant())})
                :with_actor(assert(security.new_actor(assert(bounds.id(actor.id)))))
                :with_scope(assert(security.new_scope(policies)))
                :spawn_monitored("bee.shell:main", "bee:workers"))
            local deadline = time.after("10s")
            local rendered = false
            while not rendered do
                local snapshot = view:snapshot()
                local screen = snapshot and table.concat(snapshot.rows, "\n") or ""
                rendered = screen:find(" BEE ", 1, true) ~= nil and screen:find("Desktop ", 1, true) ~= nil
                if rendered then break end
                local selected = channel.select({updates:case_receive(), lifecycle:case_receive(), deadline:case_receive()})
                if selected.channel == deadline or (selected.channel == lifecycle
                    and selected.value.kind == process.event.EXIT and tostring(selected.value.from) == tostring(pid)) then
                    assert(process.cancel(pid))
                    view:close()
                    error("display could not reach booted Hive: " .. diagnostic() .. "; screen was\n" .. screen)
                end
            end
            test.eq(tostring(process.registry.lookup(NAME, process.registry.LOCAL)), tostring(holder), "Hive must remain resident")
            if fault then
                local recovered = time.after("8s")
                while attempts() < 3 do
                    test.eq(tostring(process.registry.lookup(NAME, process.registry.LOCAL)), tostring(holder), "probe retries must preserve the Hive PID")
                    local selected = channel.select({time.after("20ms"):case_receive(), recovered:case_receive()})
                    test.is_true(selected.channel ~= recovered, "failing owner probe was not retried to recovery")
                end
                test.eq(tostring(process.registry.lookup(NAME, process.registry.LOCAL)), tostring(holder), "recovery must preserve the Hive PID")
                local snapshot = assert(view:snapshot())
                test.contains(table.concat(snapshot.rows, "\n"), "Desktop ")
            end
            assert(process.cancel(pid))
            view:close()
            if keeps then keep_failure() end
        end)
    end)
end

local healthy = test.run_cases(function() define_tests(false, true) end)
local fault = test.run_cases(function() define_tests(true, false) end)
local unkept = test.run_cases(function() define_tests(false, false) end)
return {run = function(options: unknown) return healthy(options) end,
    run_fault = function(options: unknown) return fault(options) end,
    run_unkept = function(options: unknown) return unkept(options) end}

-- SPDX-License-Identifier: MIT
-- A node owner that cannot locate its private state does not start.
local test = require("test")
local process = require("process")
local registry = require("registry")
local security = require("security")
local time = require("time")
local channel = require("channel")
local bounds = require("bounds")

local OWNER = "bee.node.service:owner"
local SERVICE = "bee.node.service:owner_service"
local STATE_DIR = "bee.env:state_dir"

-- start runs a node owner as the node's service declares it, and answers how
-- it ended.
local function start(): string
    local service = assert(registry.get(SERVICE))
    local lifecycle = assert(bounds.object(assert(bounds.object(service.data)).lifecycle))
    local declared = assert(bounds.object(lifecycle.security))
    local policies: {security.Policy} = {}
    for _, id in ipairs(assert(bounds.array(declared.policies, 32))) do
        local name = tostring(id)
        policies[#policies + 1] = assert(security.policy(name:find(":", 1, true) and name or "bee.node.service:" .. name))
    end
    local actor = assert(security.new_actor(tostring(assert(bounds.object(declared.actor)).id)))
    local events = assert(process.events())
    local pid = assert(process.with_context({}):with_actor(actor):with_scope(security.new_scope(policies))
        :spawn_monitored(OWNER, "bee:workers"))
    local deadline = time.after("10s")
    while true do
        local selected = channel.select({events:case_receive(), deadline:case_receive()})
        if selected.channel == deadline then
            process.terminate(pid)
            return "the owner started"
        end
        local event = selected.value
        if event.kind == process.event.EXIT and tostring(event.from) == tostring(pid) then
            return tostring(event.result and event.result.error)
        end
    end
    return ""
end

local function define_tests()
    test.describe("a node's start beside its private state", function()
        test.it("is refused with the plain reason when the state directory cannot be located", function()
            local entry = assert(registry.get(STATE_DIR))
            local original = entry.data
            local function put(data: unknown)
                entry.data = data
                local changes = registry.snapshot():changes()
                changes:update(entry)
                assert(changes:apply())
            end
            local altered: {[string]: unknown} = {}
            for key, item in pairs(assert(bounds.object(original))) do altered[key] = item end
            altered.variable = "a_state_directory_the_host_names_none_for"
            put(altered)
            local ok, ended = pcall(start)
            put(original)
            test.is_true(ok, tostring(ended))
            test.contains(tostring(ended), "Bee cannot locate its state directory")
        end)
    end)
end

return test.run_cases(define_tests)

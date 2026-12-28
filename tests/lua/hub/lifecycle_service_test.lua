-- MIT. A component's services follow its installation through the runtime
-- supervisor: they start when it is installed, restart when it is updated and
-- stop before it is removed.
local test = require("test")
local registry = require("registry")
local system = require("system")
local lifecycle = require("lifecycle")
local service_lifecycle = require("service_lifecycle")
local materialize = require("materialize")

type Object = {[string]: unknown}
local OWNER = "bee.gov.apps:lifecycle.services"
local NS = "app.lifecycle"
-- The composed registry shows an overlay's entries as the host's own.
local COMPONENT = ""
local WORKER, QUIET, WATCHER = NS .. ":worker.service", NS .. ":quiet.service", NS .. ":watcher.service"

local function source(version: string): string
    return "-- " .. version .. [[

local process = require("process")
local function main()
    local events = process.events()
    while true do
        local event, ok = events:receive()
        if not ok or event.kind == process.event.CANCEL then return end
    end
end
return {main = main}
]]
end

local function process_entry(name: string, version: string): Object
    return {id = NS .. ":" .. name, kind = "process.lua", meta = {comment = "Lifecycle fixture"}, data = {source = source(version), method = "main", modules = {"process"}}}
end

local function service(id: string, process: string, declared: Object, host: string?): Object
    return {id = id, kind = "process.service", meta = {comment = "Lifecycle fixture"}, data = {process = process, host = host or "bee:workers", lifecycle = declared}}
end

-- component is one version of the fixture: a service that starts by itself, one
-- that does not, and a service that requires the first.
local function component(version: string): {Object}
    return {process_entry("worker", version), process_entry("watch", "steady"),
        service(WORKER, "worker", {auto_start = true}),
        service(QUIET, "worker", {auto_start = false}),
        service(WATCHER, "watch", {auto_start = true, requires = {WORKER}})}
end

local function current(): {lifecycle.Entry}
    return assert(lifecycle.entries(assert(assert(registry.snapshot()):state())))
end

-- after is the registry once the fixture's entries are exactly these.
local function after(entries: {Object}): {lifecycle.Entry}
    local result: {lifecycle.Entry} = {}
    for _, entry in ipairs(current()) do
        if entry.id:sub(1, #NS + 1) ~= NS .. ":" then result[#result + 1] = entry end
    end
    for _, entry in ipairs(entries) do
        result[#result + 1] = {id = entry.id :: string, kind = entry.kind :: string, meta = entry.meta :: Object, data = entry.data, owner = COMPONENT}
    end
    return result
end

local function captured(change: string, entries: {Object}): lifecycle.Work
    local work, problem = lifecycle.capture(current(), {{component = COMPONENT, change = change}}, after(entries))
    return assert(work, problem)
end

local function publish(entries: {Object})
    local written, problem = materialize.reconcile_entries(OWNER, entries :: any)
    assert(written, problem and problem.message)
end

local function status(id: string): string
    local state = system.supervisor.state(id)
    return state and state.status or "absent"
end

local function define_tests()
    test.describe("Hub service lifecycle", function()
        test.after_all(function() assert((materialize.clear(OWNER))) end)

        test.it("starts what an installation starts by itself and nothing else", function()
            local work = captured("install", component("one"))
            test.is_nil(service_lifecycle.allowed(work))
            test.is_nil(service_lifecycle.quiesce(work))
            test.eq(status(WORKER), "absent")
            publish(component("one"))
            test.is_nil(service_lifecycle.published(work))
            test.is_nil(service_lifecycle.start(work))
            test.eq(status(WORKER), "running")
            test.eq(status(WATCHER), "running")
            test.is_false(status(QUIET) == "running")
        end)

        test.it("restarts an updated service and the services that depend on it", function()
            local started = assert(system.supervisor.state(WORKER)).started_at
            local work = captured("update", component("two"))
            test.eq(#work.services, 2)
            test.is_nil(service_lifecycle.quiesce(work))
            test.is_true(status(WORKER) == "stopped" or status(WORKER) == "exited", status(WORKER))
            test.is_true(status(WATCHER) == "stopped" or status(WATCHER) == "exited", status(WATCHER))
            table.sort(work.resume)
            test.eq(table.concat(work.resume, ","), WATCHER .. "," .. WORKER)
            publish(component("two"))
            test.is_nil(service_lifecycle.published(work))
            test.is_nil(service_lifecycle.start(work))
            test.eq(status(WORKER), "running")
            test.eq(status(WATCHER), "running")
            test.is_true(assert(system.supervisor.state(WORKER)).started_at > started)
        end)

        test.it("runs the stopped services again when the change is not published", function()
            local work = captured("update", component("three"))
            test.is_nil(service_lifecycle.quiesce(work))
            test.eq(service_lifecycle.published(work), "service " .. QUIET .. " differs from the captured change")
            test.is_nil(service_lifecycle.resume(work))
            test.eq(status(WORKER), "running")
            test.eq(status(WATCHER), "running")
        end)

        test.it("names a service that does not start by its state, without the error it holds", function()
            local entries = component("two")
            entries[#entries + 1] = service(NS .. ":lost.service", "worker", {auto_start = true}, NS .. ":nowhere")
            local work = captured("update", entries)
            test.is_nil(service_lifecycle.quiesce(work))
            publish(entries)
            test.is_nil(service_lifecycle.published(work))
            local problem = assert(service_lifecycle.start(work))
            local held = assert(system.supervisor.state(NS .. ":lost.service"))
            test.contains(problem, "service " .. NS .. ":lost.service did not start: the supervisor reports it " .. held.status)
            test.is_nil((problem:find(assert(held.details), 1, true)))
            test.eq(status(WORKER), "running")
        end)

        test.it("stops every service before a removal, one that keeps failing included", function()
            local work = captured("remove", {})
            test.eq(#work.services, 4)
            test.is_nil(service_lifecycle.quiesce(work))
            test.is_true(status(WORKER) == "stopped" or status(WORKER) == "exited", status(WORKER))
            publish({})
            test.is_nil(service_lifecycle.published(work))
            test.is_nil(service_lifecycle.start(work))
            test.is_false(status(WORKER) == "running")
        end)
    end)
end

return test.run_cases(define_tests)

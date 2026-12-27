-- MIT. The service transitions a Hub change makes, captured from the registry
-- before it and the complete entries after it.
local test = require("test")
local json = require("json")
local lifecycle = require("lifecycle")
local requirements = require("requirements")
local libraries = require("libraries")
type Object = {[string]: unknown}
local WORKER, SERVICE = "demo.service:worker", "host:worker"
local function entry(id: string, kind: string, data: Object, owner: string?): lifecycle.Entry
    return {id = id, kind = kind, meta = {}, data = data, owner = owner or ""}
end
-- installed is a component's process and the host-selected service running it.
local function installed(source: string): {lifecycle.Entry}
    return {
        entry(WORKER, "process.lua", {source = source}, "demo/component"),
        entry(SERVICE, "process.service", {process = WORKER, host = "host:workers", lifecycle = {auto_start = true}}),
    }
end
local function change(kind: string): {lifecycle.Change} return {{component = "demo/component", change = kind}} end
local function captured(before: {lifecycle.Entry}, kind: string, after: {lifecycle.Entry}): lifecycle.Work
    local work, problem = lifecycle.capture(before, change(kind), after)
    return assert(work, problem)
end
local function refused(before: {lifecycle.Entry}, kind: string, after: {lifecycle.Entry}): string
    local work, problem = lifecycle.capture(before, change(kind), after)
    test.is_nil(work)
    return tostring(problem)
end
local function shown(work: lifecycle.Work): string
    local rows: {string} = {}
    for _, service in ipairs(work.services) do
        rows[#rows + 1] = service.change .. " " .. service.id .. (service.starts and " starts" or "")
    end
    return table.concat(rows, "\n")
end
local function run()
    test.describe("Hub service lifecycle intent", function()
        test.it("captures a host-selected service of a changed process owner", function()
            local before, after = installed("old"), installed("new")
            local work = captured(before, "update", after)
            test.eq(shown(work), "update host:worker starts")
            test.eq(work.phase, "prepared")
            test.eq(#work.resume, 0)
            test.eq(work.services[1].before, (lifecycle.measure(lifecycle.index(before), SERVICE)))
            test.eq(work.services[1].candidate, (lifecycle.measure(lifecycle.index(after), SERVICE)))
            test.is_false(work.services[1].before == work.services[1].candidate)
            test.not_nil(lifecycle.decode(work))
        end)
        test.it("captures every service Wippy's own libraries ship, on install, update and removal", function()
            local packages: any = json.decode(libraries.encoded)
            local values: {[string]: unknown} = {["wippy.embeddings:target_db"] = "bee:db", ["wippy.usage:target_db"] = "bee:db",
                ["wippy.views:api_router"] = "bee:router", ["wippy.views:env_storage"] = "bee:os", ["wippy.relay:application_host"] = "bee:workers",
                ["wippy.relay:user_security_scope"] = "wippy.relay.security:users"}
            local wanted: {[string]: boolean} = {["wippy/llm"] = true, ["wippy/agent"] = true, ["wippy/relay"] = true, ["wippy/views"] = true,
                ["wippy/embeddings"] = true, ["wippy/usage"] = true}
            local function changes(kind: string): {lifecycle.Change}
                local rows: {lifecycle.Change} = {}
                for component in pairs(wanted) do rows[#rows + 1] = {component = component, change = kind} end
                return rows
            end
            local host = entry("bee:workers", "process.host", {})
            local current: {lifecycle.Entry}, next_version: {lifecycle.Entry} = {host}, {host}
            for _, package in ipairs(packages) do
                if wanted[package.component] then
                    local parameters: {requirements.Parameter} = {}
                    for _, item in ipairs(package.entries) do
                        if values[item.id] ~= nil then parameters[#parameters + 1] = {name = item.id, value = values[item.id]} end
                    end
                    local selected = assert((requirements.read(package.entries, parameters)))
                    for _, item in ipairs(assert((requirements.linked(package.entries, selected)))) do
                        current[#current + 1] = {id = item.id, kind = item.kind, meta = item.meta, data = item.data, owner = package.component}
                        local data: Object = {}
                        for key, value in pairs(item.data :: Object) do data[key] = value end
                        if item.id == "wippy.llm.bedrock:credential_refresher" then data.source = "return {run = function() end}" end
                        next_version[#next_version + 1] = {id = item.id, kind = item.kind, meta = item.meta, data = data, owner = package.component}
                    end
                end
            end
            local function moved(before: {lifecycle.Entry}, kind: string, after: {lifecycle.Entry}): string
                local work, problem = lifecycle.capture(before, changes(kind), after)
                return shown(assert(work, problem))
            end
            local function all(verb: string, starts: string): string
                return verb .. " wippy.llm.bedrock:credential_refresher.service" .. starts .. "\n"
                    .. verb .. " wippy.llm.google.oauth2:token_refresher.service" .. starts .. "\n"
                    .. verb .. " wippy.relay:central.service" .. starts
            end
            test.eq(moved({host}, "install", current), all("install", " starts"))
            test.eq(moved(current, "update", next_version),
                "update wippy.llm.bedrock:credential_refresher.service starts")
            test.eq(moved(current, "remove", {host}), all("remove", ""))
        end)
        test.it("names a service that does not start by itself as one that stays down", function()
            local after = installed("new")
            after[2] = entry("demo.service:quiet", "process.service", {process = "worker"}, "demo/component")
            test.eq(shown(captured({}, "install", after)), "install demo.service:quiet")
        end)
        test.it("carries out a service that changes the process it runs", function()
            local before, after = installed("old"), installed("old")
            after[1] = entry("demo.service:other", "process.lua", {source = "new"}, "demo/component")
            after[2] = entry(SERVICE, "process.service", {process = "demo.service:other", lifecycle = {auto_start = true}})
            test.eq(shown(captured(before, "update", after)), "update host:worker starts")
        end)
        test.it("rejects malformed and duplicate persisted lifecycle services", function()
            test.is_nil(lifecycle.decode({version = 1, phase = "complete", services = {}}))
            test.is_nil(lifecycle.decode({version = 1, phase = "prepared", services = {{id = "demo:bad"}}}))
            local work = captured(installed("old"), "update", installed("new"))
            test.is_nil(lifecycle.decode({version = 1, phase = "prepared", services = {work.services[1], work.services[1]}}))
            test.is_nil(lifecycle.decode({version = 1, phase = "prepared", services = {}, resume = {1}}))
            test.not_nil(lifecycle.decode({version = 1, phase = "published", services = {}}))
        end)
        test.it("refuses to leave an installed service without its process or a service it requires", function()
            local before = installed("old")
            test.eq(refused(before, "remove", {before[2]}), "service host:worker runs demo.service:worker, which this change removes")
            before[2].owner = "demo/component"
            before[3] = entry("host:watcher", "process.service", {process = "host:watch", lifecycle = {requires = {SERVICE}}})
            test.eq(refused(before, "remove", {before[3]}), "service host:watcher requires host:worker, which is not installed with it")
        end)
        test.it("refuses a new service that requires one nobody installs", function()
            local after = installed("new")
            after[2] = entry(SERVICE, "process.service", {process = WORKER, lifecycle = {auto_start = true, depends_on = {"missing"}}})
            test.eq(refused({}, "install", after), "service host:worker requires host:missing, which is not installed with it")
        end)
        test.it("does not take a service's earlier finish for the start it was asked for", function()
            local finished = {status = "exited", desired = "running", last_update = 7}
            test.is_false(lifecycle.started(finished, 7))
            test.is_true(lifecycle.started(finished, 6))
            test.is_true(lifecycle.started(finished, nil))
            test.is_true(lifecycle.started({status = "running", desired = "running", last_update = 7}, 7))
            test.is_false(lifecycle.started({status = "exited", desired = "running", details = "no host", last_update = 8}, 7))
            test.is_false(lifecycle.started({status = "exited", desired = "stopped", last_update = 8}, 7))
            test.is_true(lifecycle.stopped(finished))
            test.is_false(lifecycle.stopped({status = "failed", desired = "stopped", last_update = 8}))
        end)
        test.it("withdraws application admission while removal intent is pending", function()
            local raw = {entries = {
                {id = WORKER, kind = "process.lua", data = {source = "old"}, registry = {owner = "demo/component"}},
                {id = SERVICE, kind = "process.service", data = {process = WORKER}},
                {id = "vendor.receipts:operation", kind = "registry.entry", meta = {type = "bee.hub_operation"},
                    data = {digest = string.rep("a", 64), actor_id = "fixture:actor", component = "demo/component",
                        baseline_revision = 1, message = "prepared", state = "prepared", action = "uninstall", expected_modules = {{component = "demo/component", change = "remove"}}}},
            }}
            local withdrawn = lifecycle.withdrawn(raw)
            test.eq(withdrawn[WORKER], true)
            test.is_nil(withdrawn[SERVICE])
        end)
        test.it("reports the exact malformed tagged receipt cause instead of dropping the removal fence", function()
            local raw = {entries = {{id = "vendor.receipts:bad", kind = "registry.entry", meta = {type = "bee.hub_operation"}, data = {digest = "invalid"}}}}
            local valid, problem = pcall(lifecycle.withdrawn, raw)
            test.is_false(valid)
            test.is_true(string.find(tostring(problem), "Hub operation receipt digest is invalid", 1, true) ~= nil)
        end)
        test.it("does not stop services of unchanged owners", function()
            test.eq(shown(captured(installed("old"), "keep", installed("old"))), "")
        end)
        test.it("leaves an unchanged service running across a component version update", function()
            test.eq(shown(captured(installed("old"), "update", installed("old"))), "")
        end)
        test.it("restarts a service when a library its process imports changes", function()
            local before, after = installed("old"), installed("old")
            for index, list in ipairs({before, after}) do
                list[1].data = {source = "old", imports = {logic = "demo:logic"}}
                list[3] = entry("demo:logic", "library.lua", {source = "library " .. tostring(index)}, "demo/component")
            end
            test.eq(shown(captured(before, "update", after)), "update host:worker starts")
        end)
        test.it("reads a process a service names within its own namespace", function()
            local work = captured({}, "install", {
                entry("acme.jobs:worker", "process.lua", {source = "worker"}, "demo/component"),
                entry("acme.jobs:worker.service", "process.service", {process = "worker", lifecycle = {auto_start = true}}, "demo/component")})
            test.eq(shown(work), "install acme.jobs:worker.service starts")
        end)
    end)
end
local cases = test.run_cases(run)
return {run = function(options) return cases(options) end}

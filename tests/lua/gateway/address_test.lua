-- SPDX-License-Identifier: MIT
local test = require("test")
local bounds = require("bounds")
local registry = require("registry")
local funcs = require("funcs")
local configuration = require("configuration")
local gateway = require("gateway")
local events = require("events")
local system = require("system")
local channel = require("channel")
local time = require("time")
type Object = {[string]: unknown}
local function listener_ready(status: string, details: string?): boolean
    return status == "running" and details ~= nil and details:match("^service listening on [%d%.]+:%d+$") ~= nil
end
local function await_listener(reference: string)
    local subscription, subscription_error = events.subscribe("supervisor", "service.update")
    if subscription_error or not subscription then error("subscribe to listener state: " .. tostring(subscription_error)) end
    local updates = subscription:channel()
    local state, state_error = system.supervisor.state(reference)
    if state_error or not state then
        subscription:close()
        error("read listener state: " .. tostring(state_error))
    end
    local deadline = time.after("30s")
    while not listener_ready(state.status, state.details) do
        if state.status ~= "starting" and state.status ~= "running" then
            subscription:close()
            error("gateway listener entered " .. state.status .. ": " .. reference)
        end
        local selected = channel.select({updates = updates:case_receive(), deadline = deadline:case_receive()})
        if not selected.ok or selected.channel == deadline then
            subscription:close()
            error("timed out waiting for gateway listener: " .. reference)
        end
        local raw_event = selected.value
        if type(raw_event) == "table" then
            local event = assert(bounds.object(raw_event))
            if event.system == "supervisor" and event.kind == "service.update" and event.path == reference then
                state, state_error = system.supervisor.state(reference)
                if state_error or not state then
                    subscription:close()
                    error("read listener state: " .. tostring(state_error))
                end
            end
        end
    end
    subscription:close()
end
local function run()
    test.describe("Native gateway address", function()
        test.it("validates canonical host-selected loopback and private IPv4 ports", function()
            for _, address in ipairs({"127.0.0.1:0", "127.0.0.1:1", "127.0.0.1:65535", "127.0.0.2:0", "172.17.0.1:0", "10.0.0.1:80", "192.168.1.2:65535"}) do
                test.is_true(configuration.valid_address(address, true))
            end
            for _, address in ipairs({"127.0.0.1:0", "127.0.0.1:65536", "127.0.0.1:01", "localhost:80", "0.0.0.0:80", "127.0.0.1:80/path", "172.15.0.1:80", "172.32.0.1:80", "8.8.8.8:80", "172.17.256.1:80", "172.017.0.1:80", "169.254.169.254:80", "224.0.0.1:80"}) do
                test.is_true(not configuration.valid_address(address, false))
            end
        end)
        test.it("requires the selected interface and exact port in Host", function()
            test.is_true(configuration.host_matches("172.17.0.1:43210", "172.17.0.1:43210"))
            test.is_true(configuration.host_matches("localhost:43210", "127.0.0.1:43210"))
            for _, host in ipairs({"172.17.0.1:43211", "172.17.0.2:43210", "localhost:43210", "172.17.0.1:043210", "172.17.0.1:43210.evil", "172.17.0.1:43210@evil"}) do
                test.is_true(not configuration.host_matches(host, "172.17.0.1:43210"))
            end
            test.is_true(not configuration.host_matches("localhost:43211", "127.0.0.1:43210"))
        end)
        test.it("admits a call at the Docker bridge listener as at the loopback one", function()
            local bridge = assert(registry.get("bee.gateway.api:docker_gateway_endpoint"))
            local original = bridge.data
            local function serve(data: unknown)
                bridge.data = data
                local changes = registry.snapshot():changes()
                changes:update(bridge)
                assert(changes:apply())
            end
            serve({address = "172.17.0.1:43210"})
            local ok, failure = pcall(function()
                local function code(host: string): string
                    local _, _, refused = gateway.admit_transport("no-such-token", "action", "hook", host)
                    return tostring(assert(assert(refused).error).code)
                end
                test.eq(code("172.17.0.1:43210"), "UNAUTHENTICATED")
                test.eq(code(assert(configuration.endpoint())), "UNAUTHENTICATED")
                test.eq(code("172.17.0.1:43211"), "DENIED")
            end)
            serve(original)
            assert(ok, tostring(failure))
        end)
        test.it("reads the actual selected native listener without accepting a caller address", function()
            local endpoint_link = registry.get("bee.gateway.env:endpoint_ref")
            local endpoint = registry.get("bee.tests.gateway:address_test_endpoint")
            local listener_link = registry.get("bee.gateway.env:listener_ref")
            if not endpoint_link or not endpoint or not listener_link then error("missing gateway component host selections") end
            local changed_endpoint_link: Object = {id = endpoint_link.id, kind = endpoint_link.kind, meta = endpoint_link.meta,
                data = {resource_ref = "bee.tests.gateway:address_test_endpoint"}}
            local changed_endpoint: Object = {id = endpoint.id, kind = endpoint.kind, meta = endpoint.meta, data = {address = "127.0.0.1:0"}}
            local changed_listener_link: Object = {id = listener_link.id, kind = listener_link.kind, meta = listener_link.meta,
                data = {resource_ref = "bee.tests.gateway:ephemeral_listener"}}
            local function update()
                local changes = registry.snapshot():changes()
                changes:update(changed_endpoint_link); changes:update(changed_endpoint); changes:update(changed_listener_link)
                local applied, err = changes:apply()
                if not applied then error(tostring(err)) end
            end
            local ok, failure = pcall(function()
                update()
                await_listener("bee.tests.gateway:ephemeral_listener")
                local address, err = configuration.endpoint()
                if not address then error(tostring(err)) end
                test.is_true(configuration.valid_address(address, false))
                test.neq(address, "127.0.0.1:0")
                local replay = configuration.endpoint()
                test.eq(replay, address)
                local supplied, supplied_error = funcs.call("bee.gateway.binding:address", {address = "127.0.0.1:1"})
                test.is_true(supplied == nil)
                test.is_true(supplied_error ~= nil)
                -- A real listener on another loopback interface exercises
                -- interface selection without depending on Docker on the test host.
                changed_endpoint.data = {address = "127.0.0.2:0"}
                update()
                local mismatched = configuration.endpoint()
                test.is_true(mismatched == nil)
                changed_listener_link.data = {resource_ref = "bee.tests.gateway:alternate_listener"}
                update()
                await_listener("bee.tests.gateway:alternate_listener")
                local alternate, alternate_error = configuration.endpoint()
                if not alternate then error(tostring(alternate_error)) end
                test.is_true(alternate:match("^127%.0%.0%.2:%d+$") ~= nil)
                test.neq(alternate, "127.0.0.2:0")
                changed_listener_link.data = {resource_ref = "bee.gateway:absent_listener"}
                update()
                local missing = configuration.endpoint()
                test.is_true(missing == nil)
            end)
            local restore = registry.snapshot():changes()
            restore:update(endpoint_link); restore:update(endpoint); restore:update(listener_link)
            local restored, restore_error = restore:apply()
            if not restored then error(tostring(restore_error)) end
            if not ok then error(tostring(failure)) end
        end)
    end)
end
return test.run_cases(run)

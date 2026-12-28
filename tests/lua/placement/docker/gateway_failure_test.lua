-- SPDX-License-Identifier: MIT
-- A Docker gateway listener that does not start refuses the launch with a fixed
-- reason; the supervisor's text is kept for the person.
local test = require("test")
local registry = require("registry")
local security = require("security")
local funcs = require("funcs")
local process = require("process")
local fs = require("fs")
local json = require("json")
local uuid = require("uuid")
local bounds = require("bounds")
local resources = require("resources")
local admission = require("admission")
local person = require("person")

local SENTINEL = "sk-bee-sentinel-docker-listener-7a10"
local PERSON, POLICY = "bee.test.docker_gateway_person", "docker-gateway-failure-test"
local CONFIGURATION = "bee.placement.docker.env:environment_configuration"
local ENDPOINT, LISTENER = "bee.gateway.api:docker_gateway_endpoint", "bee:docker_gateway_listener"
local READINESS = "bee.gateway.security:readiness_policy"
local RECEIPT = "/images/environment.json"

local function replace(id: string, change: ({[string]: unknown}) -> ())
    local entry = assert(registry.get(id))
    local data = assert(bounds.object(entry.data))
    change(data)
    entry.data = data
    local changes = registry.snapshot():changes()
    assert(changes:update(entry))
    assert(changes:apply())
end

local function forget_receipt()
    local volume = assert(fs.get(assert(resources.root())))
    if volume:stat(RECEIPT) then assert(volume:remove(RECEIPT)) end
end

-- withdraw removes the node's overlay of the gateway entries.
local function withdraw()
    local overlay = assert(registry.overlay("bee.placement.docker.env:environment"))
    local changes = overlay:changes()
    local held = false
    for _, id in ipairs({ENDPOINT, LISTENER, READINESS}) do
        if overlay:get(id) then changes:delete(id); held = true end
    end
    if held then assert(changes:apply()) end
end

local function approve(approval_id: string)
    local owner = funcs.new():with_actor(security.new_actor(PERSON))
        :with_scope(security.new_scope({assert(security.policy("bee.security.approvals:approval_decide_policy"))}))
    local raw, read_error = owner:call("bee.approvals.binding:read", {approval_id = approval_id})
    assert(not read_error, tostring(read_error))
    local view = assert(bounds.object(assert(bounds.object(raw)).value), tostring(json.encode(raw)))
    local decided, decide_error = owner:call("bee.approvals.binding:decide", {approval_id = approval_id,
        expected_revision = view.revision, proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest,
        decision = "approved"})
    assert(not decide_error, tostring(decide_error))
    test.is_true(assert(bounds.object(decided)).ok == true, json.encode(decided))
end

local function launch(workspace: string): string
    local plan = {mode = "batch", definition = {thread_policy = {kind = "caller"}}, effective_profile = {},
        choice = {placement_binding = {placement_kind = "docker"},
            placement_profile = {ref = "bee.tests.placement.docker:unbound_gateway_profile"}}}
    local admitted, refused = admission.admit({request_id = "docker-gateway-" .. tostring(uuid.v7()), workspace_id = workspace,
        definition_ref = "bee.tests.placement.docker:unbound_gateway_profile", brief = "start"} :: any, plan :: any)
    test.is_nil(admitted)
    local fault = assert(assert(refused).error)
    return fault.code .. ": " .. fault.message
end

local function define_tests()
    test.describe("Docker gateway failure", function()
        test.it("refuses the launch with a fixed reason and keeps the listener's text for the person", function()
            local workspace = assert(uuid.v4())
            replace("bee.security.approvals:approver_policies", function(data: {[string]: unknown})
                local rows = assert(bounds.array(data.policies, 64))
                rows[#rows + 1] = {name = POLICY, approvers = {PERSON}, max_ttl_ms = 60000, allow_permanent = true}
                data.policies = rows
            end)
            local original = assert(bounds.object(assert(registry.get(CONFIGURATION)).data)).value
            replace(CONFIGURATION, function(data: {[string]: unknown})
                data.value = {network = "bee-refused", endpoint = ENDPOINT, listener = LISTENER, approval_policy = POLICY,
                    readiness_policy = READINESS}
            end)
            forget_receipt()
            assert(process.registry.register("bee.test.docker.refused_gateway"))
            local ok, failure = pcall(function()
                local waiting = launch(workspace)
                local approval_id = assert(waiting:match("Docker environment approval (%S+) is waiting"), waiting)
                approve(approval_id)
                local refused = launch(workspace)
                test.is_nil((refused:find(SENTINEL, 1, true)), refused)
                test.eq(refused, "UNAVAILABLE: bee.placement.docker.binding:prepare_environment: the Docker gateway listener did not start")
                local held = assert(person.entry("service", LISTENER), "the listener's text is not kept")
                test.contains(held.cause, SENTINEL)
                test.is_nil((held.label:find(SENTINEL, 1, true)))
            end)
            process.registry.unregister("bee.test.docker.refused_gateway")
            replace(CONFIGURATION, function(data: {[string]: unknown}) data.value = original end)
            forget_receipt()
            withdraw()
            if not ok then error(tostring(failure)) end
        end)
    end)
end
return test.run_cases(define_tests)

local test = require("test")
local bounds = require("bounds")
local channel = require("channel")
local cdc = require("cdc")
local json = require("json")
local hash = require("hash")
local store = require("store")
local request = require("request")
local types = require("types")
local runner_fixture = require("runner_fixture")
local principals = require("approval_principals")
local fs = require("fs")
local funcs = require("funcs")
local service = require("service")
local native_fixture = require("native_fixture")
local function cases()
    test.describe("Composed launch without a login projection", function()
        for _, selected in ipairs({{decision = "approved", admitted = true}, {decision = "denied", admitted = true}, {decision = "never asked", admitted = false}}) do
        local decision = selected.decision
        local title = selected.admitted and ("asks once in Needs you and handles " .. decision .. " without a login projection")
            or "refuses a file without an admitted mapping before asking in Needs you"
        test.it(title, function()
            local id = "composition-" .. principals.key()
            local volume = assert(fs.get("bee.tests.placement.native.service:configuration_source"))
            local source = selected.admitted and '{"provider":{"synthetic":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"https://synthetic.test/v1","apiKey":"{env:OPENAI_API_KEY}"},"models":{"fixture":{"name":"Fixture"}}}}}'
                or '{"provider":{"synthetic":{"options":{"apiKey":"{file:/synthetic/provider.key}"}}}}'
            assert(volume:writefile("opencode.json", source))
            native_fixture.resource_call("associate", {workspace_id = id, name = "session", root_ref = "bee.placement.native.env:root", subpath = "", allowed_access = "write"})
            local session_grant = native_fixture.resource_call("grant", {workspace_id = id, name = "session", access = "write",
                purpose = "session", audience = native_fixture.OWNER, attempt_id = id})
            local content = '{"lane":true}'
            local path: {string} = {"lane"}
            local operation: types.JsonOperation = {kind = "insert", path = path}
            local operations: {types.JsonOperation} = {operation}
            local composition: types.Composition = {kind = "json_patch", base_path = ".config/opencode/.bee-global-opencode.json",
                operations = operations}
            local delivery: types.ConfigurationDelivery = {arguments = {}, files = {{revision = "fixture@1",
                path = ".config/opencode/opencode.json", content = content, digest = assert(hash.sha256(content)),
                provider_ref = "bee.test:provider", composition = composition}}}
            local value: types.LaunchRequest = {workspace_id = id, idempotency_key = id, attempt_id = id,
                owner_id = native_fixture.OWNER, owner_incarnation = 1, action_id = id,
                binding_ref = "bee.drivers.opencode.binding:binding", policy_ref = selected.admitted and "bee.tests.placement.native.service:admitted_provider_policy" or "bee.test:policy", profile_id = "window",
                binding_digest = string.rep("b", 64), profile_digest = string.rep("c", 64),
                launch = {executable = "sh", argv = {}, environment = {}, readiness = "none", home_ref = "session",
                    provider_home = {provider = "opencode", private = false, files = {}}},
                session_ref = id, resources = {{name = "session", grant_ref = assert(bounds.id(session_grant.grant_id)), root_ref = "bee.placement.native.env:root",
                    subpath = "", access = "write", purpose = "session"}}, environment = {}, environment_refs = {}, projections = {},
                required_cleanup = "process_group", required_exit_observation = "independent",
                timeouts = {stop_grace_ms = 100, drain_ms = 1000, retain_ms = 1000},
                delivery = delivery}
            local db = assert(store.open())
            local intended = store.intend(db, value, assert(request.digest(value)), assert(json.encode(value)),
                {capability = "process_group", exit_observation = "independent"})
            test.is_true(intended.ok)
            local runner = runner_fixture.claim("bee.tests.placement.native.service:materialization_runner_process", value, 0)
            local changes = assert(cdc.stream("bee:changes", {tables = {"bee_approval_requests"}, ops = {"insert", "update"}}))
            local results: Channel<runner_fixture.Outcome> = channel.new(1)
            coroutine.spawn(function() results:send(runner_fixture.prepare(runner)) end)
            local approver = principals.caller("configuration-person-" .. principals.key(), {"bee.security.approvals:approval_decide_policy"},
                {definition_id = "bee.approvals.inbox.app:app"})
            local updates = changes:channel()
            local approvals = 0
            local settled = false
            local approval_id: string? = nil
            local outcome: runner_fixture.Outcome? = nil
            while not outcome do
                local event = channel.select({results:case_receive(), updates:case_receive()})
                assert(event.ok, "configuration admission observer closed")
                if event.channel == results then outcome = event.value
                elseif not settled then
                    local raw, err = approver:call("bee.approvals.binding:inbox", {workspace_id = id})
                    test.is_nil(err)
                    local reply = assert(bounds.object(raw))
                    test.is_true(reply.ok == true)
                    local page = assert(bounds.object(reply.value))
                    for _, raw_change in ipairs(assert(bounds.array(page.changes, 64))) do
                        local change = assert(bounds.object(raw_change))
                        local view = assert(bounds.object(change.request))
                        if view.state == "pending" then
                            -- Native supervision may sweep while setup waits; the
                            -- launch holds live grants, so the sweep keeps it starting.
                            test.is_true(service.sweep().ok)
                            test.eq(assert(store.attempt(db, id)).execution_state, "starting")
                            approvals = approvals + 1
                            approval_id = bounds.id(view.approval_id)
                            local decision = approver:call("bee.approvals.binding:decide", {approval_id = view.approval_id,
                                expected_revision = view.revision, proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest, decision = decision})
                            test.is_true(assert(bounds.object(decision)).ok == true)
                            settled = true
                        end
                    end
                end
                if settled and not outcome then
                    local problem, call_error = funcs.call("bee.credentials.binding:configuration_effects")
                    test.is_nil(call_error); test.is_nil(problem)
                end
            end
            changes:close()
            runner_fixture.release(runner)
            if decision == "approved" and selected.admitted then
                test.eq(outcome.error, "configuration published; durability requires inspection")
                test.eq(outcome.observed.publications, 1)
                local rendered = assert(bounds.object(assert(json.decode(tostring(outcome.observed.configuration)))))
                local providers = assert(bounds.object(rendered.provider))
                local provider = assert(bounds.object(providers.synthetic))
                test.eq(assert(bounds.object(provider.options)).apiKey, "{env:OPENAI_API_KEY}")
            elseif not selected.admitted then
                test.is_true(assert(outcome.error):find("Bee cannot use ", 1, true) ~= nil, tostring(outcome.error))
                test.is_true(assert(outcome.error):find("provider has no admitted mapping", 1, true) ~= nil, tostring(outcome.error))
                test.eq(outcome.observed.publications, 0)
                test.eq(approvals, 0)
                test.is_nil(approval_id)
                db:release()
                return
            else
                test.is_true(assert(outcome.error):find("was denied", 1, true) ~= nil)
                test.eq(outcome.observed.publications, 0)
            end
            test.eq(approvals, 1)
            local completed_raw, completed_error = approver:call("bee.approvals.binding:read", {approval_id = assert(approval_id)})
            test.is_nil(completed_error)
            local completed_reply = assert(bounds.object(completed_raw))
            test.eq(completed_reply.ok, true)
            local completed = assert(bounds.object(completed_reply.value))
            local effect = assert(bounds.object(completed.effect))
            test.eq(completed.contract_version, 2)
            test.eq(effect.destination, "credentials.configuration")
            test.eq(effect.state, decision == "approved" and "succeeded" or "canceled")
            test.not_nil(completed.effect_completed_at)
            test.eq(assert(bounds.object(completed.effect_result)).ok, decision == "approved")
            db:release()
        end)
        end
    end)
end
return test.run_cases(cases)

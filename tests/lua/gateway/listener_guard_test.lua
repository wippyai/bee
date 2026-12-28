-- SPDX-License-Identifier: MIT
-- Deterministic boundary regressions for listener epoch and drain enforcement
-- after transport authentication, covering call admission, grant consumption,
-- dispatch, and session management side effects.
local test = require("test")
local registry = require("registry")
local funcs = require("funcs")
local security = require("security")
local json = require("json")
local uuid = require("uuid")
local bounds = require("bounds")
local approval_effect = require("approval_effect")
local external = require("external")
local external_profile = require("external_profile")
local gateway = require("gateway")
local mcp = require("mcp")
local node_database = require("node_database")
local grant_store = require("grant_store")
local surface_store = require("surface_store")
local WORKSPACE = "mcp-listener-guard-tests"
local BASE_TIME = "2026-10-01T12:00:00.000Z"
local GRACE_TIME = "2026-10-01T12:00:04.999Z"
local DEADLINE_TIME = "2026-10-01T12:00:05.000Z"
type Object = {[string]: unknown}
local function value(reply: unknown): Object
    local object = assert(bounds.object(reply))
    if object.ok ~= true then error(json.encode(object) or "invalid reply") end
    return assert(bounds.object(object.value))
end
local function error_code(reply: unknown): string
    local object = assert(bounds.object(reply))
    test.is_false(object.ok == true)
    return assert(bounds.text(assert(bounds.object(object.error)).code, 64))
end
local function pin(at: string?)
    local instant = assert(registry.get("bee.tests.gateway:fixture_instant"))
    instant.data = at and {at = at} or {}
    local changes = assert(registry.snapshot()):changes()
    changes:update(instant)
    assert(changes:apply())
end
local function with_clean_listener(fn: () -> ())
    local endpoint = assert(gateway.endpoint())
    local ok, err = pcall(fn)
    pin(nil)
    value(gateway.open({address = endpoint}))
    if not ok then error(err) end
end
local function decide(approval_id: unknown)
    local executor = funcs.new():with_actor(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
        {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"}))
    approval_effect.decide(executor, approval_id, "approved")
end
local function grant_used(grant_id: string): integer
    local db, open_error = node_database.open()
    if not db then error(tostring(open_error)) end
    local grant, read_error = grant_store.read(db, grant_id)
    db:release()
    if not grant or read_error then error(tostring(read_error or "missing grant " .. grant_id)) end
    return grant.used
end
-- binding_grant gives a grant that lasts as long as one connection.
local function binding_grant(binding_id: string): string
    local db = assert(node_database.open())
    local grant: grant_store.Grant = {grant_id = "guard-grant-" .. binding_id, domain = "gateway_access", owner_node = "node", workspace_id = WORKSPACE,
        requester_id = "guard", granted_by = "guard", subject = {principal_id = "guard", audience = binding_id}, scope = {type = "exact", parameters = {}},
        terms = {kind = "binding", time_basis = "absolute"}, provenance = {kind = "host_policy"}, metadata = {binding_id = binding_id},
        state = "active", revision = 1, used = 0, created_at = BASE_TIME}
    local problem = grant_store.create(db, grant)
    db:release()
    assert(not problem, problem)
    return grant.grant_id
end
local function grant_state(grant_id: string): string
    local db = assert(node_database.open())
    local grant, read_error = grant_store.read(db, grant_id)
    db:release()
    assert(grant and not read_error, read_error)
    return grant.state
end
local function tool_call(id: integer, name: string): () -> (mcp.Call?, number?, integer?, string?)
    return function(): (mcp.Call?, number?, integer?, string?)
        return {id = id, method = "tools/call", params = {name = name, arguments = {content = "probe"}}, notification = false}, nil, nil, nil
    end
end
-- admit_fenced admits a binding of a prepared attempt under the current
-- listener epoch and gives it one granted trait.
local function admit_fenced(ttl_ms: integer?, workspace_name: string?): (gateway.Binding, string, string, string, string)
    local endpoint = assert(gateway.endpoint())
    local profile, profile_error = external_profile.current()
    if not profile then error(tostring(profile_error)) end
    local tag = assert(uuid.v7())
    local identity = "guard." .. tag
    local subject = "bs:guard-" .. tag
    local executor = funcs.new():with_actor(security.new_actor(subject, {workspace_id = WORKSPACE}))
    value(executor:call("bee.threads.binding:create", {thread_id = identity, idempotency_key = identity, title = "Listener guard"}))
    value(executor:call("bee.threads.binding:admit_action", {thread_id = identity, action_id = identity, idempotency_key = identity .. ".admit",
        admitted = {request_id = identity, principal_id = subject, binding_ref = "bee.gateway.binding:external", binding_digest = profile.digest,
            grant_refs = {}, budget_ref = profile.id, input = {text = "Listener guard"}}}))
    value(executor:call("bee.tests.threads:prepare_attempt", {thread_id = identity, action_id = identity, attempt_id = identity,
        idempotency_key = identity .. ".prepare", prepared = {binding_ref = "bee.gateway.binding:external", binding_digest = profile.digest,
            profile_id = profile.id, profile_digest = profile.digest, placement_binding = "bee.gateway.service:external",
            placement_attempt_id = identity, plan_digest = profile.digest}}))
    local admitted = value(gateway.admit_attempt({
        ttl_ms = ttl_ms,
        subject = subject,
        action_id = identity,
        attempt_id = identity,
        thread_id = identity,
        owner_incarnation = 1,
        carrier_epoch = 1,
        tools = profile.tools,
        hooks = {"PostToolUse"},
        surface = profile.surface,
        workspace_id = WORKSPACE,
        workspace_name = workspace_name or identity,
    }))
    local binding_id = assert(bounds.id(assert(bounds.object(admitted.binding)).binding_id))
    local authorized = value(gateway.authorize_materialization({attempt_id = identity, carrier_epoch = 1, binding_id = binding_id}))
    local minted = value(gateway.materialize({attempt_id = identity, carrier_epoch = 1, binding_id = binding_id,
        materialization_key = assert(bounds.id(authorized.materialization_key))}))
    local token = assert(bounds.text(minted.token, 128))
    local binding = assert((gateway.authenticate(token, identity, "tool")))
    local asked = value(gateway.request_access(binding, {idempotency_key = "notes-" .. tag, traits = {"bee.mcp:notes"}, reason = "Listener guard regression"}))
    local approval_id = assert(bounds.id(asked.approval_id))
    decide(approval_id)
    local current = assert((gateway.surface(binding)))
    value(gateway.select_surface(binding, current.revision, {"bee.mcp:notes"}, {}))
    return binding, token, identity, endpoint, approval_id .. ":grant"
end
local function open_fenced(ttl_ms: integer?): (gateway.Binding, string, string, string, string)
    value(gateway.open({address = assert(gateway.endpoint())}))
    local binding, token, identity, endpoint, grant_id = admit_fenced(ttl_ms, nil)
    return binding, token, identity, endpoint, grant_id
end
local function open_external(): (gateway.Binding, string, string, string, string, string)
    local endpoint = assert(gateway.endpoint())
    value(gateway.open({address = endpoint}))
    local paired = value(external.request({name = "Guard Terminal", workspace_id = WORKSPACE, caller = "guard-cli"}))
    local client_id = assert(bounds.id(paired.client_id))
    decide(paired.approval_id)
    local issued = value(external.complete(client_id, "guard-cli"))
    local action_id = assert(bounds.id(issued.action_id))
    local token = assert(bounds.text(issued.token, 128))
    local binding = assert((gateway.authenticate(token, action_id, "tool")))
    local asked = value(gateway.request_access(binding, {idempotency_key = "ext-notes-" .. client_id, traits = {"bee.mcp:notes"}, reason = "External drain guard"}))
    local approval_id = assert(bounds.id(asked.approval_id))
    decide(approval_id)
    local current = assert((gateway.surface(binding)))
    value(gateway.select_surface(binding, current.revision, {"bee.mcp:notes"}, {}))
    return binding, token, action_id, endpoint, approval_id .. ":grant", client_id
end
local function define_tests()
    test.describe("Listener epoch and drain guards after transport authentication", function()
        test.it("refuses a fenced binding when the listener epoch changes after transport auth", function()
            with_clean_listener(function()
                local binding, token, action_id, host, grant_id = open_fenced()
                local before = assert((gateway.surface(binding)))
                local used_before = grant_used(grant_id)
                local read_called = false
                local authorized, fault = gateway.authorize_mcp(token, action_id, host, function()
                    read_called = true
                    value(gateway.open({address = host}))
                    return tool_call(1, "thread_message")()
                end)
                test.is_true(read_called)
                test.is_nil(fault)
                assert(authorized)
                test.eq(authorized.stage, "reply")
                if authorized.stage == "reply" then
                    test.eq(error_code(authorized.reply), "DENIED")
                    test.is_true(tostring(assert(bounds.object(authorized.reply.error)).message):find("earlier listener epoch", 1, true) ~= nil)
                end
                test.eq(grant_used(grant_id), used_before)
                test.eq(error_code(gateway.select_surface(binding, before.revision, {}, {})), "DENIED")
                test.eq(assert((gateway.surface(binding))).revision, before.revision)
                test.eq(error_code(gateway.request_access(binding, {idempotency_key = "after-epoch", traits = {"bee.mcp:notes"}, reason = "Should fail"})), "DENIED")
            end)
        end)
        test.it("lives as long as its attempt and names no expiry", function()
            with_clean_listener(function()
                local binding, token, action_id, host = open_fenced()
                test.is_nil(binding.expires_at)
                test.is_true(value(gateway.check({binding_id = binding.binding_id})).valid == true)
                local db = assert(node_database.open())
                -- A stop that is asked for ends it at once, before the child is gone.
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'stopping' WHERE attempt_id = ?", {binding.attempt_id}))
                test.eq(value(gateway.check({binding_id = binding.binding_id})).valid, false)
                test.eq(error_code(select(2, gateway.authenticate(token, action_id, "tool"))), "UNAUTHENTICATED")
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'exited' WHERE attempt_id = ?", {binding.attempt_id}))
                db:release()
                local checked = value(gateway.check({binding_id = binding.binding_id}))
                test.eq(checked.valid, false)
                test.eq(checked.reason, "the attempt of this binding ended")
                local refused = select(2, gateway.authenticate(token, action_id, "tool"))
                test.eq(error_code(refused), "UNAUTHENTICATED")
                test.eq(error_code(gateway.request_access(binding, {idempotency_key = "after-end", traits = {"bee.mcp:notes"}, reason = "Should fail"})), "DENIED")
            end)
        end)
        test.it("ends an expiring binding with its attempt, although nothing revokes it", function()
            with_clean_listener(function()
                local binding, token, action_id = open_fenced(600000)
                test.not_nil(binding.expires_at)
                test.is_true(value(gateway.check({binding_id = binding.binding_id})).valid == true)
                local transport = {attempt_id = binding.attempt_id, carrier_epoch = binding.carrier_epoch, binding_id = binding.binding_id}
                local authorized = value(gateway.authorize_materialization(transport))
                local surface = assert((gateway.surface(binding)))
                local db = assert(node_database.open())
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'start_failed', start_failure = 'no child' WHERE attempt_id = ?", {binding.attempt_id}))
                local rows = assert(db:query("SELECT revoked_at, sealed_at FROM bee_gateway_bindings WHERE binding_id = ?", {binding.binding_id}))
                test.is_nil(rows[1].revoked_at)
                test.is_nil(rows[1].sealed_at)
                db:release()
                local checked = value(gateway.check({binding_id = binding.binding_id}))
                test.eq(checked.valid, false)
                test.eq(checked.reason, "the attempt of this binding ended")
                test.eq(error_code(gateway.authorize_materialization(transport)), "DENIED")
                test.eq(error_code(gateway.materialize({attempt_id = binding.attempt_id, carrier_epoch = binding.carrier_epoch,
                    binding_id = binding.binding_id, materialization_key = assert(bounds.id(authorized.materialization_key))})), "DENIED")
                test.eq(error_code(select(2, gateway.authenticate(token, action_id, "tool"))), "UNAUTHENTICATED")
                test.eq(error_code(gateway.admit_call(binding, surface, "thread_message")), "DENIED")
                test.eq(error_code(gateway.select_surface(binding, surface.revision, {}, {})), "DENIED")
                test.eq(error_code(gateway.request_access(binding, {idempotency_key = "after-failed-start", traits = {"bee.mcp:notes"}, reason = "Should fail"})), "DENIED")
                local tx_db = assert(node_database.open())
                local tx = assert(tx_db:begin())
                local closed, closed_error = surface_store.closed(tx, binding.binding_id)
                test.is_nil(closed_error)
                test.is_true(closed == true, "a request of an ended connection is refused")
                tx:rollback()
                tx_db:release()
            end)
        end)
        test.it("takes no hook from a connection whose attempt ended after it authenticated", function()
            with_clean_listener(function()
                local binding = open_fenced(600000)
                local db = assert(node_database.open())
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'exited' WHERE attempt_id = ?", {binding.attempt_id}))
                db:release()
                binding.hooks = {"PostToolUse"}
                local refused = gateway.submit_hook(binding, {hook_event_name = "PostToolUse", tool_name = "Read", tool_use_id = "late",
                    tool_input = {file_path = "/work/late.txt"}, tool_response = {type = "text"}}, "hook")
                test.eq(error_code(refused), "DENIED")
                test.contains(tostring(assert(bounds.object(refused.error)).message), "the attempt of this binding ended")
                local bound = funcs.new():with_actor(security.new_actor(binding.subject, {workspace_id = WORKSPACE}))
                local status = bound:call("bee.gateway.binding:elevation", {operation = "status", binding_id = binding.binding_id, approval_id = "none"})
                test.eq(error_code(status), "DENIED")
                test.eq(assert(bounds.object(assert(bounds.object(status)).error)).message, "the attempt of this binding ended")
            end)
        end)
        test.it("never brings back a binding whose attempt was stopped or ended, when the attempt becomes uncertain", function()
            with_clean_listener(function()
                for _, ending in ipairs({"stop_reason = 'stop.requested: by the case'", "exit_source = 'runner'"}) do
                    local binding, token, action_id = open_fenced()
                    local transport = {attempt_id = binding.attempt_id, carrier_epoch = binding.carrier_epoch, binding_id = binding.binding_id}
                    local authorized = value(gateway.authorize_materialization(transport))
                    local surface = assert((gateway.surface(binding)))
                    local grant_id = binding_grant(binding.binding_id)
                    test.eq(grant_state(grant_id), "active")
                    local db = assert(node_database.open())
                    for _, step in ipairs({"execution_state = 'running'", "execution_state = 'stopping', " .. ending, "execution_state = 'uncertain'"}) do
                        assert(db:execute("UPDATE bee_attempts SET " .. step .. " WHERE attempt_id = ?", {binding.attempt_id}))
                    end
                    db:release()
                    test.eq(value(gateway.check({binding_id = binding.binding_id})).valid, false)
                    test.eq(error_code(select(2, gateway.authenticate(token, action_id, "tool"))), "UNAUTHENTICATED")
                    test.eq(error_code(gateway.authorize_materialization(transport)), "DENIED")
                    test.eq(error_code(gateway.materialize({attempt_id = binding.attempt_id, carrier_epoch = binding.carrier_epoch,
                        binding_id = binding.binding_id, materialization_key = assert(bounds.id(authorized.materialization_key))})), "DENIED")
                    test.eq(error_code(gateway.admit_call(binding, surface, "thread_message")), "DENIED")
                    test.eq(grant_state(grant_id), "revoked")
                end
            end)
        end)
        test.it("keeps a connection whose attempt was lost without a stop", function()
            with_clean_listener(function()
                local binding, token, action_id = open_fenced()
                local db = assert(node_database.open())
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'uncertain' WHERE attempt_id = ?", {binding.attempt_id}))
                db:release()
                test.is_true(value(gateway.check({binding_id = binding.binding_id})).valid == true)
                test.not_nil((gateway.authenticate(token, action_id, "tool")))
            end)
        end)
        test.it("leaves one live holder of a workspace name after the stopped attempt that freed it becomes uncertain", function()
            with_clean_listener(function()
                local name = "stopped-" .. assert(uuid.v7()):sub(-12)
                value(gateway.open({address = assert(gateway.endpoint())}))
                local first = admit_fenced(nil, name)
                local db = assert(node_database.open())
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'stopping', stop_reason = 'stop.requested: by the case' WHERE attempt_id = ?", {first.attempt_id}))
                db:release()
                local second = admit_fenced(nil, name)
                db = assert(node_database.open())
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'uncertain' WHERE attempt_id = ?", {first.attempt_id}))
                db:release()
                test.eq(value(gateway.check({binding_id = first.binding_id})).valid, false)
                test.is_true(value(gateway.check({binding_id = second.binding_id})).valid == true)
            end)
        end)
        test.it("keeps the credentials of a sealed binding and admits nothing new under it", function()
            with_clean_listener(function()
                local name = "sealed-" .. assert(uuid.v7()):sub(-12)
                value(gateway.open({address = assert(gateway.endpoint())}))
                local binding, token, action_id = admit_fenced(nil, name)
                local transport = {attempt_id = binding.attempt_id, carrier_epoch = binding.carrier_epoch, binding_id = binding.binding_id}
                local surface = assert((gateway.surface(binding)))
                local function read_hook(tool_use_id: string): {[string]: unknown}
                    return {hook_event_name = "PostToolUse", tool_name = "Read", tool_use_id = tool_use_id,
                        tool_input = {file_path = "/work/a.txt"}, tool_response = {type = "text"}}
                end
                local queued = value(gateway.submit_hook(binding, read_hook("before-seal"), "hook"))
                value(gateway.seal({binding_id = binding.binding_id}))
                test.is_true(value(gateway.check({binding_id = binding.binding_id})).valid == true)
                test.not_nil((gateway.authenticate(token, action_id, "tool")))
                value(gateway.reissue({binding_id = binding.binding_id, expected_generation = 1}))
                local authorized = value(gateway.authorize_materialization(transport))
                local minted = value(gateway.materialize({attempt_id = binding.attempt_id, carrier_epoch = binding.carrier_epoch,
                    binding_id = binding.binding_id, materialization_key = assert(bounds.id(authorized.materialization_key))}))
                test.eq(error_code(gateway.admit_call(binding, surface, "thread_message")), "DENIED")
                test.eq(error_code(gateway.select_surface(binding, surface.revision, {}, {})), "DENIED")
                -- The hook client authenticates and reads what it sent; it sends
                -- nothing new.
                local client = assert((gateway.authenticate(assert(bounds.text(minted.hook_token, 128)), action_id, "hook")))
                local status = value(gateway.hook_status(client, assert(bounds.id(queued.event_id))))
                test.eq(status.event_id, queued.event_id)
                local refused = gateway.submit_hook(client, read_hook("after-seal"), "hook")
                test.eq(error_code(refused), "DENIED")
                test.contains(tostring(assert(bounds.object(refused.error)).message), "intake is sealed")
                -- A sealed binding opens nothing, so its name is free.
                local second = admit_fenced(nil, name)
                test.eq(second.workspace_name, name)
            end)
        end)
        test.it("admits no binding for an attempt that has no connected placement row", function()
            with_clean_listener(function()
                value(gateway.open({address = assert(gateway.endpoint())}))
                local function request(attempt_id: string, carrier_epoch: integer): {[string]: unknown}
                    return {subject = "bs:guard-admission", action_id = attempt_id, attempt_id = attempt_id, thread_id = attempt_id,
                        owner_incarnation = 1, carrier_epoch = carrier_epoch, tools = {"docs"}, workspace_id = WORKSPACE}
                end
                local absent = "absent." .. assert(uuid.v7())
                test.eq(error_code(gateway.admit_attempt(request(absent, 1))), "CONFLICT")
                local first = open_fenced()
                local db = assert(node_database.open())
                test.eq(#assert(db:query("SELECT 1 FROM bee_gateway_bindings WHERE attempt_id = ?", {absent})), 0)
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'stopping', stop_reason = 'stop.requested: by the case' WHERE attempt_id = ?", {first.attempt_id}))
                db:release()
                local newer = request(first.attempt_id, 2)
                newer.action_id, newer.thread_id = first.action_id, first.thread_id
                test.eq(error_code(gateway.admit_attempt(newer)), "CONFLICT")
                db = assert(node_database.open())
                test.eq(#assert(db:query("SELECT 1 FROM bee_gateway_bindings WHERE attempt_id = ? AND revoked_at IS NULL", {first.attempt_id})), 1,
                    "a refused admission supersedes nothing")
                db:release()
            end)
        end)
        test.it("admits no identity without a placement attempt unless it names how long it lasts", function()
            with_clean_listener(function()
                value(gateway.open({address = assert(gateway.endpoint())}))
                local id = "unbounded." .. assert(uuid.v7())
                local refused = gateway.admit({subject = "bs:guard-unbounded", action_id = id, attempt_id = id, thread_id = id,
                    owner_incarnation = 1, carrier_epoch = 1, tools = {"docs"}, workspace_id = WORKSPACE})
                test.eq(error_code(refused), "INVALID")
                test.contains(tostring(assert(bounds.object(refused.error)).message), "ttl_ms")
            end)
        end)
        test.it("frees the workspace name of a connection whose attempt ended", function()
            with_clean_listener(function()
                local name = "named-" .. assert(uuid.v7()):sub(-12)
                value(gateway.open({address = assert(gateway.endpoint())}))
                local first = admit_fenced(nil, name)
                local conflicted, fault = pcall(admit_fenced, nil, name)
                test.is_false(conflicted)
                test.contains(tostring(fault), "workspace_name is already assigned")
                local db = assert(node_database.open())
                assert(db:execute("UPDATE bee_attempts SET execution_state = 'exited' WHERE attempt_id = ?", {first.attempt_id}))
                db:release()
                local second = admit_fenced(nil, name)
                test.eq(second.workspace_name, name)
            end)
        end)
        test.it("admits within drain grace and refuses at the deadline after transport auth", function()
            with_clean_listener(function()
                pin(BASE_TIME)
                local binding, token, action_id, host, grant_id = open_fenced()
                local before = assert((gateway.surface(binding)))
                local used_before = grant_used(grant_id)
                value(gateway.drain({deadline_ms = 5000}))
                pin(GRACE_TIME)
                local grace, grace_fault = gateway.authorize_mcp(token, action_id, host, tool_call(1, "thread_message"))
                test.is_nil(grace_fault)
                assert(grace)
                test.eq(grace.stage, "tool")
                test.eq(grant_used(grant_id), used_before + 1)
                local used_after_grace = grant_used(grant_id)
                local read_called = false
                local drained, drained_fault = gateway.authorize_mcp(token, action_id, host, function()
                    read_called = true
                    pin(DEADLINE_TIME)
                    return tool_call(2, "thread_message")()
                end)
                test.is_true(read_called)
                test.is_nil(drained_fault)
                assert(drained)
                test.eq(drained.stage, "reply")
                if drained.stage == "reply" then
                    test.eq(error_code(drained.reply), "DRAINING")
                end
                test.eq(grant_used(grant_id), used_after_grace)
                test.eq(error_code(gateway.select_surface(binding, before.revision, {}, {})), "DRAINING")
                test.eq(assert((gateway.surface(binding))).revision, before.revision)
                test.eq(error_code(gateway.request_access(binding, {idempotency_key = "after-drain", traits = {"bee.mcp:notes"}, reason = "Should fail"})), "DRAINING")
            end)
        end)
        test.it("keeps epoch 0 valid across listener epoch changes but refuses past drain deadline", function()
            with_clean_listener(function()
                local binding, token, action_id, host, grant_id, client_id = open_external()
                local used_before = grant_used(grant_id)
                local read_called = false
                local across_epoch, epoch_fault = gateway.authorize_mcp(token, action_id, host, function()
                    read_called = true
                    value(gateway.open({address = host}))
                    return tool_call(1, "thread_message")()
                end)
                test.is_true(read_called)
                test.is_nil(epoch_fault)
                assert(across_epoch)
                test.eq(across_epoch.stage, "tool")
                test.eq(grant_used(grant_id), used_before + 1)
                local used_after_epoch = grant_used(grant_id)
                local before = assert((gateway.surface(binding)))
                pin(BASE_TIME)
                value(gateway.drain({deadline_ms = 5000}))
                local drain_read_called = false
                local drained, drain_fault = gateway.authorize_mcp(token, action_id, host, function()
                    drain_read_called = true
                    pin(DEADLINE_TIME)
                    return tool_call(2, "thread_message")()
                end)
                test.is_true(drain_read_called)
                test.is_nil(drain_fault)
                assert(drained)
                test.eq(drained.stage, "reply")
                if drained.stage == "reply" then
                    test.eq(error_code(drained.reply), "DRAINING")
                end
                test.eq(grant_used(grant_id), used_after_epoch)
                test.eq(error_code(gateway.select_surface(binding, before.revision, {}, {})), "DRAINING")
                test.eq(assert((gateway.surface(binding))).revision, before.revision)
                value(external.revoke(client_id, WORKSPACE))
            end)
        end)
    end)
end
return test.run_cases(define_tests)

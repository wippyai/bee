-- SPDX-License-Identifier: MIT
local test = require("test")
local funcs = require("funcs")
local security = require("security")
local registry = require("registry")
local uuid = require("uuid")
local time = require("time")
local bounds = require("bounds")
local service = require("service")
local lease = require("lease")
type Object = {[string]: unknown}
local ACTOR, APPROVER, POLICY = "bee.test.runtime", "bee.test.runtime_approver", "runtime-test"
local function client(subject: string): funcs.Executor
    local policies: {security.Policy} = {}
    for _, ref in ipairs({"bee.tests.approvals:client_test_policy", "bee.security.approvals:approval_request_policy", "bee.security.approvals:approval_consume_policy", "bee.security.approvals:approval_decide_policy"}) do
        policies[#policies + 1] = assert(security.policy(ref))
    end
    return assert(funcs.new():with_actor(assert(security.new_actor(subject))):with_scope(security.new_scope(policies)))
end
local function call(subject: string, operation: string, input: Object): Object
    local raw, err = client(subject):call("bee.approvals.binding:" .. operation, input)
    if err then error(tostring(err)) end
    return assert(bounds.object(raw))
end
local function value(reply: Object): Object
    if reply.ok ~= true then error(tostring(assert(bounds.object(reply.error)).message)) end
    return assert(bounds.object(reply.value))
end
local function install()
    local entry = assert(registry.get("bee.security.approvals:approver_policies"))
    local data = assert(bounds.object(entry.data))
    local policies = assert(bounds.array(data.policies, 64))
    for _, raw in ipairs(policies) do if assert(bounds.object(raw)).name == POLICY then return end end
    policies[#policies + 1] = {name = POLICY, approvers = {APPROVER}, max_ttl_ms = 60000}
    data.policies = policies; entry.data = data
    local changes = registry.snapshot():changes()
    assert(changes:update(entry)); assert(changes:apply())
end
local function create(workspace: string, expires: integer, uses: integer): Object
    return value(call(ACTOR, "request", {workspace_id = workspace, idempotency_key = assert(uuid.v4()), request_kind = "permission", policy = POLICY,
        proposal = {kind = "operation", ref = lease.REF, revision = "1", payload = {subject = ACTOR, workspace_id = workspace,
            tool = "Bash", input_digest = string.rep("a", 64), expires_ms = expires, max_uses = uses}}, prompt = {text = "Allow this bounded runtime lease?"}}))
end
local function grant(approval: Object): Object
    value(call(APPROVER, "decide", {approval_id = approval.approval_id, expected_revision = approval.revision,
        proposal_digest = approval.proposal_digest, reviewed_digest = approval.reviewed_digest, decision = "approved"}))
    return value(call(ACTOR, "runtime_lease", {operation = "grant", lease_ref = approval.approval_id}))
end
local function define_tests()
    test.describe("Approvals runtime lease authority", function()
        test.it("binds subject, exact input, bounded uses and idempotent effects across restart", function()
            install()
            local now = math.floor(time.now():unix_nano() / 1000000)
            local workspace = "runtime-lease-" .. assert(uuid.v4())
            local approval = create(workspace, now + 60000, 1)
            test.eq(call(ACTOR, "runtime_lease", {operation = "grant", lease_ref = approval.approval_id}).ok, false)
            local granted = grant(approval)
            test.eq(granted.lease_ref, approval.approval_id)
            test.eq(call(ACTOR, "runtime_lease", {operation = "check", lease_ref = approval.approval_id, workspace_id = workspace}).ok, true)
            local request: Object = {operation = "use", lease_ref = approval.approval_id, workspace_id = workspace,
                tool = "Bash", input_digest = string.rep("a", 64), effect_key = "effect-1"}
            test.eq(call("other", "runtime_lease", request).ok, false)
            request.tool = "Write"; test.eq(call(ACTOR, "runtime_lease", request).ok, false); request.tool = "Bash"
            request.input_digest = string.rep("b", 64); test.eq(call(ACTOR, "runtime_lease", request).ok, false); request.input_digest = string.rep("a", 64)
            test.eq(value(call(ACTOR, "runtime_lease", request)).consumed, true)
            test.eq(call(ACTOR, "runtime_lease", {operation = "check", lease_ref = approval.approval_id, workspace_id = workspace}).ok, false)
            local db = assert(service.open()); assert(service.establish(db)); db:release()
            test.eq(call(ACTOR, "runtime_lease", request).replayed, true)
            request.effect_key = "effect-2"; test.eq(call(ACTOR, "runtime_lease", request).ok, false)
            value(call(ACTOR, "runtime_lease", {operation = "revoke", lease_ref = approval.approval_id}))
            request.effect_key = "effect-1"; test.eq(call(ACTOR, "runtime_lease", request).replayed, true)
            request.effect_key = "effect-3"; test.eq(call(ACTOR, "runtime_lease", request).ok, false)
        end)
        test.it("atomically consumes bounded uses, replays retries idempotently, and enforces revocation", function()
            install()
            local now = math.floor(time.now():unix_nano() / 1000000)
            local workspace = "runtime-lease-atomic-" .. assert(uuid.v4())
            local approval = create(workspace, now + 60000, 2)
            local granted = grant(approval)
            local grant_id = assert(bounds.id(granted.grant_id))
            local db = assert(service.open())
            local before = assert(db:query("SELECT revision, used, reserved, state FROM bee_approval_grants WHERE grant_id = ?", {grant_id}))[1]
            test.eq(before.revision, 1)
            test.eq(before.used, 0)
            test.eq(before.reserved, 0)
            db:release()

            local first: Object = {operation = "use", lease_ref = approval.approval_id, workspace_id = workspace,
                tool = "Bash", input_digest = string.rep("a", 64), effect_key = "atomic-1"}
            local first_reply = call(ACTOR, "runtime_lease", first)
            test.eq(first_reply.replayed, false)
            local first_view = value(first_reply)
            test.eq(first_view.consumed, true)
            test.eq(first_view.used, 1)

            db = assert(service.open())
            local after_first = assert(db:query("SELECT revision, used, reserved FROM bee_approval_grants WHERE grant_id = ?", {grant_id}))[1]
            test.eq(after_first.revision, 2)
            test.eq(after_first.used, 1)
            test.eq(after_first.reserved, 0)
            local uses = assert(db:query("SELECT state FROM bee_approval_grant_uses WHERE grant_id = ? AND effect_key = 'atomic-1'", {grant_id}))
            test.eq(#uses, 1)
            test.eq(uses[1].state, "admitted")
            db:release()

            -- Idempotent retry does not spend a second use or advance revision.
            local retry_reply = call(ACTOR, "runtime_lease", first)
            test.eq(retry_reply.replayed, true)
            test.eq(value(retry_reply).used, 1)
            db = assert(service.open())
            local after_retry = assert(db:query("SELECT revision, used FROM bee_approval_grants WHERE grant_id = ?", {grant_id}))[1]
            test.eq(after_retry.revision, 2)
            test.eq(after_retry.used, 1)
            db:release()

            -- Revocation while uses remain blocks fresh effects and check, while preserving already-admitted replay.
            local revoked = call(ACTOR, "runtime_lease", {operation = "revoke", lease_ref = approval.approval_id})
            test.eq(revoked.replayed, false)
            test.not_nil(value(revoked).revoked_at)
            local revoked_again = call(ACTOR, "runtime_lease", {operation = "revoke", lease_ref = approval.approval_id})
            test.eq(revoked_again.replayed, true)
            test.eq(call(ACTOR, "runtime_lease", {operation = "check", lease_ref = approval.approval_id, workspace_id = workspace}).ok, false)
            local blocked: Object = {operation = "use", lease_ref = approval.approval_id, workspace_id = workspace,
                tool = "Bash", input_digest = string.rep("a", 64), effect_key = "atomic-2"}
            test.eq(call(ACTOR, "runtime_lease", blocked).ok, false)
            local replay_after_revoke = call(ACTOR, "runtime_lease", first)
            test.eq(replay_after_revoke.replayed, true)
            test.eq(value(replay_after_revoke).used, 1)

            -- Revoking through the common grant API immediately enforces revocation on runtime_lease use and check.
            local second_approval = create(workspace, now + 60000, 2)
            local second_granted = grant(second_approval)
            local use_one: Object = {operation = "use", lease_ref = second_approval.approval_id, workspace_id = workspace,
                tool = "Bash", input_digest = string.rep("a", 64), effect_key = "cross-1"}
            test.eq(value(call(ACTOR, "runtime_lease", use_one)).used, 1)
            local read_grant = value(call(APPROVER, "grant", {operation = "read", grant_id = second_granted.grant_id}))
            local current = assert(bounds.object(read_grant.grant))
            value(call(APPROVER, "grant", {operation = "revoke", grant_id = second_granted.grant_id, expected_revision = current.revision}))
            test.eq(call(ACTOR, "runtime_lease", {operation = "check", lease_ref = second_approval.approval_id, workspace_id = workspace}).ok, false)
            local use_two: Object = {operation = "use", lease_ref = second_approval.approval_id, workspace_id = workspace,
                tool = "Bash", input_digest = string.rep("a", 64), effect_key = "cross-2"}
            test.eq(call(ACTOR, "runtime_lease", use_two).ok, false)
            test.eq(call(ACTOR, "runtime_lease", use_one).replayed, true)
        end)
        test.it("rejects expired and foreign lease ceilings before approval", function()
            install()
            local now = math.floor(time.now():unix_nano() / 1000000)
            local payload: Object = {subject = "other", workspace_id = "ws", tool = "Bash", input_digest = string.rep("a", 64), expires_ms = now + 60000, max_uses = 1}
            local request: Object = {workspace_id = "ws", idempotency_key = assert(uuid.v4()), request_kind = "permission", policy = POLICY,
                proposal = {kind = "operation", ref = lease.REF, revision = "1", payload = payload}, prompt = {text = "Lease"}}
            test.eq(call(ACTOR, "request", request).ok, false)
            payload.subject = ACTOR; payload.expires_ms = now - 1
            test.eq(call(ACTOR, "request", request).ok, false)
            payload.expires_ms = now + 2678400000
            test.eq(call(ACTOR, "request", request).ok, false)
        end)
    end)
end
return test.run_cases(define_tests)

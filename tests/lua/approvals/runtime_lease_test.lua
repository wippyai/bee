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
    return {grant_id = tostring(approval.approval_id) .. ":grant"}
end
-- One use of a lease on an exact tool input, and the check a launch makes.
local function use(subject: string, approval: Object, workspace: string, tool: string, digest: string, effect: string): Object
    return call(subject, "consume", {approval_id = approval.approval_id, workspace_id = workspace, effect_key = effect,
        scope = {type = "exact", parameters = {tool = tool, input_digest = digest}}})
end
local function check(subject: string, approval: Object, workspace: string): Object
    return call(subject, "grant", {operation = "check", grant_id = tostring(approval.approval_id) .. ":grant", workspace_id = workspace})
end
local function stored(approval: Object): Object
    local db = assert(service.open())
    local rows = assert(db:query("SELECT revision, used, state FROM bee_approval_grants WHERE approval_id = ?", {approval.approval_id}))
    db:release()
    return assert(bounds.object(rows[1]))
end
local function revoke(approval: Object, revision: unknown): Object
    return call(APPROVER, "grant", {operation = "revoke", grant_id = tostring(approval.approval_id) .. ":grant", expected_revision = revision})
end
local INPUT = string.rep("a", 64)
local function define_tests()
    test.describe("Approvals runtime lease authority", function()
        test.it("binds subject, exact input, bounded uses and idempotent effects across restart", function()
            install()
            local now = math.floor(time.now():unix_nano() / 1000000)
            local workspace = "runtime-lease-" .. assert(uuid.v4())
            local approval = create(workspace, now + 60000, 1)
            test.eq(check(ACTOR, approval, workspace).ok, false)
            grant(approval)
            test.eq(check(ACTOR, approval, workspace).ok, true)
            test.eq(check(ACTOR, approval, "another-workspace").ok, false)
            test.eq(check("other", approval, workspace).ok, false)
            test.eq(use("other", approval, workspace, "Bash", INPUT, "effect-1").ok, false)
            test.eq(use(ACTOR, approval, "another-workspace", "Bash", INPUT, "effect-1").ok, false)
            test.eq(use(ACTOR, approval, workspace, "Write", INPUT, "effect-1").ok, false)
            test.eq(use(ACTOR, approval, workspace, "Bash", string.rep("b", 64), "effect-1").ok, false)
            test.eq(use(ACTOR, approval, workspace, "Bash", INPUT, "effect-1").replayed, false)
            test.eq(check(ACTOR, approval, workspace).ok, false)
            test.eq(use(ACTOR, approval, workspace, "Bash", INPUT, "effect-1").replayed, true)
            test.eq(use(ACTOR, approval, workspace, "Bash", INPUT, "effect-2").ok, false)
        end)
        test.it("spends each use once with its operation and fences new uses on revocation", function()
            install()
            local now = math.floor(time.now():unix_nano() / 1000000)
            local workspace = "runtime-lease-atomic-" .. assert(uuid.v4())
            local approval = create(workspace, now + 60000, 2)
            grant(approval)
            test.eq(stored(approval).used, 0)
            test.eq(value(use(ACTOR, approval, workspace, "Bash", INPUT, "atomic-1")).grant_id, tostring(approval.approval_id) .. ":grant")
            test.eq(use(ACTOR, approval, workspace, "Bash", INPUT, "atomic-1").replayed, true)
            local spent = stored(approval)
            test.eq(spent.used, 1); test.eq(spent.revision, 2)
            local stale = revoke(approval, 1)
            test.eq(assert(bounds.object(stale.error)).code, "CONFLICT")
            test.eq(revoke(approval, 2).replayed, false)
            test.eq(revoke(approval, 2).replayed, true)
            local differs = revoke(approval, 1)
            test.eq(assert(bounds.object(differs.error)).code, "CONFLICT")
            test.eq(check(ACTOR, approval, workspace).ok, false)
            test.eq(use(ACTOR, approval, workspace, "Bash", INPUT, "atomic-2").ok, false)
            test.eq(use(ACTOR, approval, workspace, "Bash", INPUT, "atomic-1").replayed, true)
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

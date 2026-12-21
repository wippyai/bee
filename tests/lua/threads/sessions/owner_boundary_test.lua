-- MIT. Public owner operations reject malformed input before touching state.
local test = require("test")
local funcs = require("funcs")
local bounds = require("bounds")
local registry = require("registry")
local security = require("security")
local uuid = require("uuid")
local resume_proposal = require("resume_proposal")

local function define_tests()
    test.describe("Sessions owner boundary", function()
        test.it("rejects non-object requests through every registered method", function()
            for _, method in ipairs({"open", "run", "send", "await", "join", "get", "list", "history",
                "cancel", "close", "remove", "catalog", "attach", "detach", "hook_boundary", "attention_count"}) do
                local raw, problem = funcs.call("bee.threads.sessions.binding:" .. method, "invalid")
                test.is_nil(problem, method)
                local reply = assert(bounds.object(raw))
                test.eq(reply.ok, false, method)
                test.eq(assert(bounds.object(reply.error)).code, "INVALID", method)
            end
        end)
        test.it("forwards every contract operation to its node and preserves uncertain mutation keys", function()
            local original = assert(registry.get("bee.hive.binding:call"))
            local replacement = assert(registry.get("bee.tests.threads.sessions:peer_call_probe"))
            local changes = assert(registry.snapshot()):changes()
            changes:update({id = original.id, kind = replacement.kind, meta = replacement.meta, data = replacement.data})
            assert(changes:apply())
            local ok, failure = pcall(function()
                for _, method in ipairs({"open", "run", "send", "await", "join", "get", "list", "history", "cancel", "close", "remove", "catalog"}) do
                    local raw, err = funcs.call("bee.threads.sessions.binding:" .. method, {node = "peer-test", operation_key = "key/" .. method})
                    test.is_nil(err)
                    local reply = assert(bounds.object(raw))
                    test.eq(reply.ok, true)
                    local value = assert(bounds.object(reply.value))
                    test.eq(value.node, "peer-test")
                    test.eq(value.operation, method)
                end
                local raw, err = funcs.call("bee.threads.sessions.binding:send", {node = "lost-peer", operation_key = "durable/send"})
                test.is_nil(err)
                local failure = assert(bounds.object(assert(bounds.object(raw)).error))
                test.eq(failure.code, "UNKNOWN_OUTCOME")
                test.eq(failure.retry, "same_key")
                test.eq(failure.operation_key, "durable/send")
            end)
            local restore = assert(registry.snapshot()):changes()
            restore:update(original)
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end)
        test.it("accepts node additively while rejecting invalid targets", function()
            for _, method in ipairs({"open", "run", "send", "await", "join", "get", "list", "history", "cancel", "close", "remove", "catalog"}) do
                local raw, err = funcs.call("bee.threads.sessions.binding:" .. method, {node = "", operation_key = "k"})
                test.is_nil(err)
                local reply = assert(bounds.object(raw))
                local fault = assert(bounds.object(reply.error))
                test.eq(fault.code, "INVALID")
                test.contains(tostring(fault.message), "node")
            end
        end)
        test.it("requires exact Needs-you approval before an autonomous caller resumes an existing conversation", function()
            local ws = "0123456789abcdef0123456789abcdef"
            local other_ws = "fedcba9876543210fedcba9876543210"
            local probe = assert(security.policy("bee.tests.threads.sessions:probe_policy"))
            local scope = assert(security.new_scope({probe}))
            local caller = assert(security.new_actor("bs:node:" .. ws .. ":caller-1", {workspace_id = ws}))
            local exec = assert(funcs.new():with_actor(caller):with_scope(scope))
            local astra = "01a2957e-30d6-7851-99c5-44174a70f1c7"
            local def = "bee.driver.codex.profiles:default_window"

            -- session_run cannot bypass session_open approval.
            local run_raw = assert(exec:call("bee.threads.sessions.binding:run", {
                spec = {definition = def, overrides = {resume_ref = astra}},
                input = "hello",
                operation_key = "run-bypass:" .. assert(uuid.v7()),
            }))
            local run_reply = assert(bounds.object(run_raw))
            test.eq(run_reply.ok, false)
            test.contains(tostring(assert(bounds.object(run_reply.error)).message), "session_open")

            -- Cross-workspace resume over MCP is refused.
            local cross_raw = assert(exec:call("bee.threads.sessions.binding:open", {
                spec = {definition = def, workspace = other_ws, overrides = {resume_ref = astra}},
                operation_key = "cross-open:" .. assert(uuid.v7()),
            }))
            local cross_reply = assert(bounds.object(cross_raw))
            test.eq(cross_reply.ok, false)
            test.eq(assert(bounds.object(cross_reply.error)).code, "DENIED")

            -- First open without approval_id files a Needs-you request and starts nothing.
            local first_raw = assert(exec:call("bee.threads.sessions.binding:open", {
                spec = {definition = def, overrides = {resume_ref = astra}},
                operation_key = "propose:" .. assert(uuid.v7()),
            }))
            local first_reply = assert(bounds.object(first_raw))
            test.eq(first_reply.ok, true, tostring(first_reply.error and assert(bounds.object(first_reply.error)).message))
            local proposal = assert(bounds.object(first_reply.value))
            test.eq(proposal.status, "approval_required")
            local approval_id = assert(bounds.id(proposal.approval_id))
            test.eq(proposal.definition, def)
            test.eq(proposal.resume_ref, astra)

            -- Retrying while pending refuses cleanly.
            local pending_raw = assert(exec:call("bee.threads.sessions.binding:open", {
                spec = {definition = def, overrides = {resume_ref = astra}},
                approval_id = approval_id,
                operation_key = "pending:" .. assert(uuid.v7()),
            }))
            local pending_reply = assert(bounds.object(pending_raw))
            test.eq(pending_reply.ok, false)
            test.contains(tostring(assert(bounds.object(pending_reply.error)).message), "pending")

            -- Person approves the exact Needs-you request.
            local approver = assert(security.new_actor("bee.application:" .. ws .. ":needs-you", {workspace_id = ws, definition_id = "bee.approvals.inbox.app:app"}))
            local appr_exec = assert(funcs.new():with_actor(approver):with_scope(scope))
            local read_raw = assert(appr_exec:call("bee.approvals.binding:read", {approval_id = approval_id}))
            local view = assert(bounds.object(assert(bounds.object(read_raw)).value))
            test.eq(view.requesting_session, "bs:node:" .. ws .. ":caller-1")
            local decided_raw = assert(appr_exec:call("bee.approvals.binding:decide", {
                approval_id = approval_id,
                expected_revision = view.revision,
                proposal_digest = view.proposal_digest,
                decision = "approved",
            }))
            test.eq(assert(bounds.object(decided_raw)).ok, true)

            -- Mismatched resume_ref under the approved ID is refused.
            local mismatch_raw = assert(exec:call("bee.threads.sessions.binding:open", {
                spec = {definition = def, overrides = {resume_ref = "different-uuid"}},
                approval_id = approval_id,
                operation_key = "mismatch:" .. assert(uuid.v7()),
            }))
            local mismatch_reply = assert(bounds.object(mismatch_raw))
            test.eq(mismatch_reply.ok, false)
            test.eq(assert(bounds.object(mismatch_reply.error)).code, "CONFLICT")

            -- Exact target consumes once, replays idempotently on same key, and rejects a second distinct key.
            local target = {workspace_id = ws, requester = "bs:node:" .. ws .. ":caller-1", definition = def, resume_ref = astra}
            local op1 = "consume-1:" .. assert(uuid.v7())
            local ok1, code1, err1 = resume_proposal.consume(target, approval_id, op1)
            test.is_true(ok1, tostring(code1) .. ": " .. tostring(err1))
            local ok1_replay = resume_proposal.consume(target, approval_id, op1)
            test.is_true(ok1_replay)
            local ok2, code2 = resume_proposal.consume(target, approval_id, "consume-2:" .. assert(uuid.v7()))
            test.is_false(ok2)
            test.eq(code2, "CONFLICT")
        end)
    end)
end

return test.run_cases(define_tests)

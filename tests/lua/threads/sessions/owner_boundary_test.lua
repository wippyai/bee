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
        test.it("refuses a malformed request before it opens a session or reads the store", function()
            local workspace = string.rep("c", 32)
            local scope = security.new_scope({assert(security.policy("bee.tests.threads.sessions:probe_policy"))})
            local actor = assert(security.new_actor("bs:node:" .. workspace .. ":entry", {workspace_id = workspace}))
            local function fault(method: string, request: {[string]: unknown}, context: {[string]: unknown}?): {[string]: unknown}
                local caller = funcs.new():with_actor(actor):with_scope(scope)
                if context then caller = caller:with_context(context) end
                local raw, err = caller:call("bee.threads.sessions.binding:" .. method, request)
                test.is_nil(err, tostring(err))
                return assert(bounds.object(assert(bounds.object(raw)).error), method .. " was accepted")
            end
            local spec = {definition = "bee.tests:absent"}
            for _, output in ipairs({"bee:Json@1", 1}) do
                local refused = fault("run", {spec = spec, input = "work", output = output, operation_key = "entry/output"})
                test.eq(refused.code, "INVALID")
                test.contains(tostring(refused.message), "bee:Text@1")
            end
            for method, request in pairs({open = {spec = spec, detached = true, operation_key = "entry/open"},
                run = {spec = spec, input = "work", detached = true, operation_key = "entry/run"}}) do
                local refused = fault(method, request)
                test.eq(refused.code, "INVALID", method)
                test.contains(tostring(refused.message), "detached", method)
            end
            local session = "bs:node:" .. workspace .. ":absent"
            test.eq(fault("list", {cursor = string.rep("c", 2049)}).code, "INVALID")
            test.eq(fault("send", {session = session, input = "hello", operation_key = "entry/origin"},
                {["bee.hive.caller"] = {node = "source-bee", origin = "agent"}}).code, "DENIED")
            local hook = fault("hook_boundary", {session = "bs:node:" .. workspace .. ":entry", event = "Stop", operation_key = "entry/hook",
                attempt_id = "attempt", hook_payload = "text"})
            test.eq(hook.code, "INVALID")
            test.contains(tostring(hook.message), "payload")
        end)
        test.it("pages a list from any cursor its published schema admits", function()
            local workspace = string.rep("c", 32)
            local caller = funcs.new():with_actor(assert(security.new_actor("lister", {workspace_id = workspace})))
                :with_scope(security.new_scope({assert(security.policy("bee.tests.threads.sessions:probe_policy"))}))
            local raw = assert(caller:call("bee.threads.sessions.binding:list", {cursor = string.rep("c", 2048)}))
            test.eq(assert(bounds.object(raw)).ok, true)
        end)
        test.it("acts only for a caller whose identity names its workspace", function()
            local scope = security.new_scope({assert(security.policy("bee.tests.threads.sessions:probe_policy"))})
            local caller = funcs.new():with_actor(assert(security.new_actor("nowhere", {}))):with_scope(scope)
            local home = "node:" .. string.rep("c", 32) .. ":absent"
            local session, work = "bs:" .. home, "bw:" .. home
            local requests: {[string]: {[string]: unknown}} = {
                open = {spec = {definition = "bee.tests:absent"}}, run = {spec = {definition = "bee.tests:absent"}, input = "work"},
                send = {session = session, input = "work"}, await = {subject = work, timeout_ms = 0}, join = {works = {work}, timeout_ms = 0},
                get = {session = session}, list = {}, history = {session = session}, cancel = {work = work}, close = {session = session},
                remove = {session = session}, rename = {session = session, name = "n"}, catalog = {},
                restore = {session = session}, launch_prompt = {session = session}, idle_check = {session = session},
                detach = {session = session, attempt_id = "attempt"}, attention_count = {workspace_id = string.rep("c", 32)}}
            for _, method in ipairs({"open", "run", "send", "join", "cancel", "close", "remove", "rename", "detach"}) do
                requests[method].operation_key = "nowhere/" .. method
            end
            for method, request in pairs(requests) do
                local raw, err = caller:call("bee.threads.sessions.binding:" .. method, request)
                test.is_nil(err, method)
                local reply = assert(bounds.object(raw))
                test.eq(reply.ok, false, method)
                test.eq(assert(bounds.object(reply.error)).code, "DENIED", method)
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
                    test.eq(assert(bounds.object(reply.error)).message, "peer-test " .. method)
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

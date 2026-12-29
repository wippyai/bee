-- SPDX-License-Identifier: MIT
local test = require("test")
local approval_effect = require("approval_effect")
local external = require("external")
local gateway = require("gateway")
local funcs = require("funcs")
local security = require("security")
local json = require("json")
local bounds = require("bounds")
local catalog = require("catalog")
local http_client = require("http_client")
local events = require("events")
local logger = require("logger")
local channel = require("channel")
local time = require("time")
local WORKSPACE = "mcp-external-tests"
type Object = {[string]: unknown}
local function value(reply: unknown): Object
    local object = assert(bounds.object(reply))
    if object.ok ~= true then error(json.encode(object) or "invalid reply") end
    return assert(bounds.object(object.value))
end
local function request(): Object
    return value(external.request({name = "Terminal Claude", workspace_id = WORKSPACE, caller = "fixture-cli"}))
end
local function decide(paired: Object, decision: string)
    local executor = funcs.new():with_actor(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
        {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"}))
    approval_effect.decide(executor, paired.approval_id, decision)
end
local function rpc(endpoint: string, action: string, token: string, method: string, params: Object): (Object, integer)
    local response, err = http_client.post("http://" .. endpoint .. "/mcp/" .. action, {headers = {["Content-Type"] = "application/json",
        Authorization = "Bearer " .. token}, body = assert(json.encode({jsonrpc = "2.0", id = 1, method = method, params = params})), timeout = 30})
    if not response or err then error("MCP HTTP call fails") end
    return assert(bounds.object(json.decode(tostring(response.body)))), math.floor(tonumber(response.status_code) or 0)
end
local function names(reply: Object): {[string]: boolean}
    local result = assert(bounds.object(reply.result),assert(json.encode(reply)))
    local rows = assert(bounds.array(result.tools, 64))
    local found: {[string]: boolean} = {}
    for _, raw in ipairs(rows) do local tool = assert(bounds.object(raw)); found[assert(bounds.id(tool.name))] = true end
    return found
end
local function define_tests()
    value(gateway.open({address = assert(gateway.endpoint())}))
    test.describe("External MCP pairing", function()
        test.it("files a named trait request with no credential before approval", function()
            local paired = request()
            test.eq(paired.status, "pending")
            test.is_nil(paired.token)
            local pending = value(external.complete(assert(bounds.id(paired.client_id)), "fixture-cli"))
            test.eq(pending.status, "pending")
            local approval = value(funcs.call("bee.approvals.binding:read", {approval_id = paired.approval_id}))
            test.is_true(json.encode(approval):find("Terminal Claude", 1, true) ~= nil)
            test.is_true(json.encode(approval):find("bee.mcp:read", 1, true) ~= nil)
            value(external.revoke(assert(bounds.id(paired.client_id)), WORKSPACE))
        end)
        test.it("keeps an approved client valid across listener restarts until it is revoked", function()
            local paired = request()
            local id = assert(bounds.id(paired.client_id))
            decide(paired, "approved")
            local issued = value(external.complete(id, "fixture-cli"))
            local token = assert(bounds.text(issued.token, 128))
            local action = assert(bounds.id(issued.action_id))
            value(gateway.open({address = assert(gateway.endpoint())}))
            test.not_nil((gateway.authenticate(token, action, "tool")))
            local status = ""
            for _, raw in ipairs(assert(bounds.array(value(external.list(WORKSPACE)).clients, 256))) do
                local row = assert(bounds.object(raw))
                if row.client_id == id then status = tostring(row.status) end
            end
            test.eq(status, "connected")
            value(external.revoke(id, WORKSPACE))
            test.is_nil((gateway.authenticate(token, action, "tool")))
        end)
        test.it("admits a call on the surface its admission transaction reads", function()
            local paired = request()
            local id = assert(bounds.id(paired.client_id))
            decide(paired, "approved")
            local issued = value(external.complete(id, "fixture-cli"))
            local binding = assert((gateway.authenticate(assert(bounds.text(issued.token, 128)), assert(bounds.id(issued.action_id)), "tool")))
            for _, trait in ipairs({"bee.mcp:notes", "bee.mcp:sessions"}) do
                decide(value(gateway.request_access(binding, {idempotency_key = trait, traits = {trait}, reason = "Admission " .. trait})), "approved")
            end
            local unchanged = assert((gateway.surface(binding)))
            test.is_true(gateway.admit_call(binding, unchanged, "thread_message").ok == true)
            local before_other = assert((gateway.surface(binding)))
            value(gateway.select_surface(binding, before_other.revision, {"bee.mcp:notes"}, {}))
            test.is_true(gateway.admit_call(binding, before_other, "thread_message").ok == true)
            local before_away = assert((gateway.surface(binding)))
            value(gateway.select_surface(binding, before_away.revision, {"bee.mcp:sessions"}, {}))
            local refused = gateway.admit_call(binding, before_away, "thread_message")
            test.is_false(refused.ok == true)
            test.eq(assert(bounds.object(refused.error)).code, "DENIED")
            value(external.revoke(id, WORKSPACE))
        end)
        test.it("fences an agent-session binding at the next listener epoch", function()
            local admitted = value(gateway.admit({subject = "bs:fence-probe", action_id = "fence.probe", attempt_id = "fence.probe", thread_id = "fence.probe",
                owner_incarnation = 1, carrier_epoch = 1, ttl_ms = 600000, tools = {"docs"}, workspace_id = WORKSPACE, workspace_name = "fence.probe"}))
            local binding_id = assert(bounds.id(assert(bounds.object(admitted.binding)).binding_id))
            test.is_true(value(gateway.check({binding_id = binding_id})).valid == true)
            value(gateway.open({address = assert(gateway.endpoint())}))
            test.is_false(value(gateway.check({binding_id = binding_id})).valid == true)
        end)
        test.it("refuses an admission that names no workspace", function()
            local refused = gateway.admit({subject = "bs:no-workspace", action_id = "nows.probe", attempt_id = "nows.probe", thread_id = "nows.probe",
                owner_incarnation = 1, carrier_epoch = 1, ttl_ms = 600000, tools = {"docs"}})
            test.is_false(refused.ok == true)
            test.eq(assert(bounds.object(refused.error)).code, "INVALID")
            test.eq(assert(bounds.object(refused.error)).message, "workspace_id is required")
        end)
        test.it("denial yields no credential", function()
            local paired = request()
            decide(paired, "denied")
            local denied = value(external.complete(assert(bounds.id(paired.client_id)), "fixture-cli"))
            test.eq(denied.status, "denied")
            test.is_nil(denied.token)
        end)
        test.it("approves once, scopes the token, records calls and revokes immediately", function()
            local logs = assert(events.subscribe("logs", "logs.entry"))
            local paired = request()
            local id = assert(bounds.id(paired.client_id))
            decide(paired, "approved")
            local issued = value(external.complete(id, "fixture-cli"))
            local token = assert(bounds.text(issued.token, 128))
            local action = assert(bounds.id(issued.action_id))
            local binding = assert((gateway.authenticate(token, action, "tool")))
            test.eq(binding.subject, paired.subject)
            test.eq(binding.thread_id, paired.thread_id)
            test.is_nil((gateway.authenticate(token, "other-action", "tool")))
            local surface = assert((gateway.surface(binding)))
            local tools = assert(catalog.select(surface.configuration.catalog, surface.configuration.ceiling,
                surface.configuration.base_tools, surface.configuration.allowed_traits, surface.selection.active))
            local admitted_names: {[string]: boolean} = {}
            for _, tool in ipairs(tools) do admitted_names[tool.name] = true end
            test.is_true(admitted_names.docs == true)
            test.is_false(admitted_names.app_tools == true)
            test.is_false(admitted_names.thread_message == true)
            local endpoint = assert(bounds.text(issued.endpoint, 256))
            local offered = names((rpc(endpoint, action, token, "tools/list", {})))
            test.is_true(offered.docs == true)
            test.is_false(offered.thread_message == true)
            local definitions = assert(bounds.array(assert(bounds.object((rpc(endpoint, action, token, "tools/list", {})).result)).tools, 64))
            local docs_schema: Object? = nil
            for _, raw_tool in ipairs(definitions) do
                local tool = assert(bounds.object(raw_tool))
                if tool.name == "docs" then docs_schema = assert(bounds.object(tool.outputSchema)) end
            end
            local docs = assert(bounds.object((rpc(endpoint, action, token, "tools/call", {name = "docs", arguments = {operation = "web_toc"}})).result))
            test.is_false(docs.isError == true)
            local structured = assert(bounds.object(docs.structuredContent))
            local valid, validation_error = json.validate(assert(docs_schema), structured)
            if not valid then error(tostring(validation_error)) end
            test.is_nil(structured.replayed)
            local content = assert(bounds.array(docs.content, 8))
            test.eq(assert(bounds.object(content[1])).text, assert(json.encode(structured)))
            local called, status = rpc(endpoint, action, token, "tools/call", {name = "capabilities", arguments = {}})
            test.eq(status, 200)
            test.is_nil(called.error)
            test.is_false(assert(bounds.object(called.result)).isError == true)
            local denied_call = rpc(endpoint, action, token, "tools/call", {name = "thread_message", arguments = {}})
            test.not_nil(denied_call.error)
            value(gateway.record_external_call(binding, "docs"))
            local executor = funcs.new():with_actor(security.new_actor(binding.subject, {workspace_id = WORKSPACE}))
            local records = value(executor:call("bee.threads.binding:read_after", {thread_id = binding.thread_id, cursor = 0, limit = 64}))
            local encoded = assert(json.encode(records))
            test.is_true(encoded:find("MCP tool: docs", 1, true) ~= nil)
            test.is_true(encoded:find("MCP tool: capabilities", 1, true) ~= nil)
            test.is_nil((encoded:find(token, 1, true)))
            local directory = value(external.list(WORKSPACE))
            test.is_nil((assert(json.encode(directory)):find(token, 1, true)))
            local replay = value(external.complete(id, "fixture-cli"))
            test.eq(replay.status, "connected")
            test.is_nil(replay.token)
            local requested = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {operation = "request_access",
                idempotency_key = "notes", traits = {"bee.mcp:notes"}, reason = "Post progress notes"}})
            local result = assert(bounds.object(requested.result))
            local approved_request = value(result.structuredContent)
            test.is_false(names((rpc(endpoint, action, token, "tools/list", {}))).thread_message == true)
            decide(approved_request, "approved")
            local widened = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {operation = "access_status", approval_id = approved_request.approval_id}})
            test.eq(value(assert(bounds.object(widened.result)).structuredContent).status, "granted")
            test.is_true(names((rpc(endpoint, action, token, "tools/list", {}))).thread_message == true)
            local noted = rpc(endpoint, action, token, "tools/call", {name = "thread_message", arguments = {
                idempotency_key = id .. ".note", message_id = id .. ".note", message_kind = "progress", content = {text = "External progress note"}}})
            test.is_false(assert(bounds.object(noted.result)).isError == true)
            test.is_true(names((rpc(endpoint, action, token, "tools/list", {}))).question == true)
            local asked = rpc(endpoint, action, token, "tools/call", {name = "question", arguments = {
                operation = "ask", idempotency_key = "typed-question", prompt = "How many?", response_schema = {
                    type = "object", required = {"count"}, properties = {count = {type = "integer"}}}}})
            local question = value(assert(bounds.object(asked.result)).structuredContent)
            test.eq(question.contract_version, 2)
            local person = funcs.new():with_actor(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
                {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"}))
            value(person:call("bee.approvals.binding:decide", {approval_id = question.approval_id, decision = "answer",
                expected_revision = question.revision, proposal_digest = question.proposal_digest, reviewed_digest = question.reviewed_digest,
                response = {count = 3}}))
            local answered = rpc(endpoint, action, token, "tools/call", {name = "question", arguments = {operation = "read", approval_id = question.approval_id}})
            local answer = value(assert(bounds.object(answered.result)).structuredContent)
            test.eq(answer.state, "decided")
            test.eq(assert(bounds.object(answer.response)).count, 3)
            local transcript = assert(json.encode(value(external.records(id, WORKSPACE))))
            test.is_true(transcript:find("External progress note", 1, true) ~= nil)
            test.is_nil((transcript:find(token, 1, true)))
            local abandoned_access = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {
                operation = "request_access", idempotency_key = "abandoned-access", traits = {"bee.mcp:notes"}, reason = "Pending access at closure"}})
            local pending_access = value(assert(bounds.object(abandoned_access.result)).structuredContent)
            local abandoned = rpc(endpoint, action, token, "tools/call", {name = "question", arguments = {
                operation = "ask", idempotency_key = "abandoned-question", prompt = "Continue?", response_schema = {type = "boolean"}}})
            local pending_question = value(assert(bounds.object(abandoned.result)).structuredContent)
            value(external.revoke(id, WORKSPACE))
            local asker = funcs.new():with_actor(security.new_actor(binding.subject, {workspace_id = WORKSPACE}))
            local ended = value(asker:call("bee.approvals.binding:read", {approval_id = pending_question.approval_id}))
            test.eq(ended.state, "withdrawn")
            test.is_nil(ended.decision)
            local ended_access = value(asker:call("bee.approvals.binding:read", {approval_id = pending_access.approval_id}))
            test.eq(ended_access.state, "withdrawn")
            test.is_nil((gateway.authenticate(token, action, "tool")))
            local _, refused_status = rpc(endpoint, action, token, "tools/list", {})
            test.eq(refused_status, 401)
            local marker = "MCP log barrier " .. id
            logger:info(marker)
            local deadline = time.after("5s")
            local reached = false
            while not reached do
                local selected = channel.select({logs:channel():case_receive(), deadline:case_receive()})
                if not selected.ok or selected.channel == deadline then logs:close(); error("MCP log capture has no barrier") end
                local event = assert(bounds.object(selected.value))
                local data = assert(bounds.object(event.data))
                local captured = assert(json.encode(data))
                test.is_nil((captured:find(token, 1, true)))
                local entry = bounds.object(data.entry)
                reached = entry ~= nil and entry.message == marker
            end
            logs:close()
        end)
        test.it("announces every access request an agent files over MCP once", function()
            local requested = assert(events.subscribe("bee.attention", "approval.requested"))
            local paired = request()
            decide(paired, "approved")
            local issued = value(external.complete(assert(bounds.id(paired.client_id)), "fixture-cli"))
            local endpoint, action, token = assert(bounds.text(issued.endpoint, 256)), assert(bounds.id(issued.action_id)),
                assert(bounds.text(issued.token, 128))
            local asked: {[string]: integer} = {}
            local pending = 0
            for n = 1, 8 do
                local reply = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {operation = "request_access",
                    idempotency_key = "announced-" .. tostring(n), traits = {"bee.hub:library"}, reason = "Request " .. tostring(n)}})
                asked[assert(bounds.id(value(assert(bounds.object(reply.result)).structuredContent).approval_id))] = 0
                pending = pending + 1
            end
            local deadline = time.after("5s")
            while pending > 0 do
                local selected = channel.select({requested:channel():case_receive(), deadline:case_receive()})
                if selected.channel == deadline then break end
                local data = bounds.object(selected.value.data)
                local id = data and tostring(data.approval_id) or ""
                if asked[id] then
                    if asked[id] == 0 then pending = pending - 1 end
                    asked[id] = asked[id] + 1
                end
            end
            requested:close()
            value(external.revoke(assert(bounds.id(paired.client_id)), WORKSPACE))
            test.eq(pending, 0)
            for _, count in pairs(asked) do test.eq(count, 1) end
        end)
        test.it("grants Hub Library tools separately from external pairing and application tools", function()
            local paired = request()
            decide(paired, "approved")
            local issued = value(external.complete(assert(bounds.id(paired.client_id)), "fixture-cli"))
            local endpoint, action, token = assert(bounds.text(issued.endpoint, 256)), assert(bounds.id(issued.action_id)),
                assert(bounds.text(issued.token, 128))
            local hub_tools = {"components", "hub_install"}
            local initial = names((rpc(endpoint, action, token, "tools/list", {})))
            for _, name in ipairs(hub_tools) do test.is_nil(initial[name]) end
            local asked = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {operation = "request_access",
                idempotency_key = "external-hub-library", traits = {"bee.hub:library"}, reason = "Manage workspace Hub packages"}})
            local approval = value(assert(bounds.object(asked.result)).structuredContent)
            local pending = names((rpc(endpoint, action, token, "tools/list", {})))
            for _, name in ipairs(hub_tools) do test.is_nil(pending[name]) end
            decide(approval, "approved")
            local granted = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {
                operation = "access_status", approval_id = approval.approval_id}})
            test.eq(value(assert(bounds.object(granted.result)).structuredContent).status, "granted")
            local admitted = names((rpc(endpoint, action, token, "tools/list", {})))
            for _, name in ipairs(hub_tools) do test.is_true(admitted[name] == true) end
            test.is_nil(admitted.app_tools)
            local installed = rpc(endpoint, action, token, "tools/call", {name = "components", arguments = {operation = "installed"}})
            test.is_nil(installed.error)
            test.is_false(assert(bounds.object(installed.result)).isError == true)
            -- A Hub refusal reaches the agent with Hub's own reason.
            local absent = rpc(endpoint, action, token, "tools/call", {name = "components", arguments = {operation = "installed_source",
                request = {component = "absent/absent", version = "1.0.0"}}})
            local refused = assert(bounds.object(assert(bounds.object(absent.result)).structuredContent))
            local fault = assert(bounds.object(refused.error))
            test.eq(fault.code, "UNAVAILABLE", tostring(json.encode(refused)))
            test.is_nil(tostring(fault.message):find("unknown field", 1, true), tostring(fault.message))
            value(external.revoke(assert(bounds.id(paired.client_id)), WORKSPACE))
        end)
        test.it("refuses configuration retrieval by another terminal or workspace", function()
            local paired = request()
            local id = assert(bounds.id(paired.client_id))
            test.is_false(external.complete(id, "other-cli").ok)
            test.is_false(external.revoke(id, "other-workspace").ok)
            value(external.revoke(id, WORKSPACE))
        end)
        test.it("authorizes MCP requests in one path with exact host, token, and revocation checks", function()
            local paired = request()
            local id = assert(bounds.id(paired.client_id))
            decide(paired, "approved")
            local issued = value(external.complete(id, "fixture-cli"))
            local host = assert(bounds.text(issued.endpoint, 256))
            local action = assert(bounds.id(issued.action_id))
            local token = assert(bounds.text(issued.token, 128))
            local _, bad_host = gateway.authorize_mcp(token, action, "127.0.0.1:1", function() return nil, 400, -32600, "unused" end)
            test.eq(assert(bad_host).status, 403)
            local _, bad_token = gateway.authorize_mcp("not-a-valid-token", action, host, function() return nil, 400, -32600, "unused" end)
            test.eq(assert(bad_token).status, 401)
            local ping = assert((gateway.authorize_mcp(token, action, host, function()
                return {id = 1, method = "ping", params = {}, notification = false}, nil, nil, nil
            end)))
            test.eq(ping.stage, "protocol")
            local admitted = assert((gateway.authorize_mcp(token, action, host, function()
                return {id = 2, method = "tools/call", params = {name = "docs", arguments = {operation = "web_toc"}}, notification = false}, nil, nil, nil
            end)))
            test.eq(admitted.stage, "tool")
            if admitted.stage == "tool" then
                test.eq(admitted.tool.name, "docs")
                test.is_true(admitted.loaded.is_external)
            end
            value(external.revoke(id, WORKSPACE))
            local _, revoked_fault = gateway.authorize_mcp(token, action, host, function()
                return {id = 3, method = "ping", params = {}, notification = false}, nil, nil, nil
            end)
            test.eq(assert(revoked_fault).status, 401)
        end)
    end)
end
return test.run_cases(define_tests)

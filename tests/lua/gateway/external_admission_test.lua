-- MIT. What a live outside client sees over the wire: the tools listed after
-- pairing, after each further trait the person grants, and after revocation.
local test = require("test")
local approval_effect = require("approval_effect")
local external = require("external")
local gateway = require("gateway")
local funcs = require("funcs")
local security = require("security")
local json = require("json")
local bounds = require("bounds")
local http_client = require("http_client")
local WORKSPACE = "mcp-external-admission"
local TRAITS = {"bee.mcp:notes", "bee.mcp:sessions", "bee.mcp:profiles", "bee.mcp:authoring", "bee.mcp:packages", "bee.mcp:capabilities",
    "bee.hub:library", "bee.app:share", "bee.app:runtime", "bee.app:tools"}
type Object = {[string]: unknown}
local function value(reply: unknown): Object
    local object = assert(bounds.object(reply))
    if object.ok ~= true then error(json.encode(object) or "invalid reply") end
    return assert(bounds.object(object.value))
end
local function decide(approval: Object, decision: string)
    local executor = funcs.new():with_actor(security.new_actor("bee.application:" .. WORKSPACE .. ":needs-you",
        {workspace_id = WORKSPACE, definition_id = "bee.approvals.inbox.app:app"}))
    approval_effect.decide(executor, approval.approval_id, decision)
end
local function rpc(endpoint: string, action: string, token: string, method: string, params: Object): Object
    local response, err = http_client.post("http://" .. endpoint .. "/mcp/" .. action, {headers = {["Content-Type"] = "application/json",
        Authorization = "Bearer " .. token}, body = assert(json.encode({jsonrpc = "2.0", id = 1, method = method, params = params})), timeout = 30})
    if not response or err then error("MCP HTTP call fails") end
    return assert(bounds.object(json.decode(tostring(response.body))))
end
local function listed(reply: Object): string
    local result = bounds.object(reply.result)
    if not result then return "error " .. tostring(json.encode(reply.error)) end
    local found: {string} = {}
    for _, raw in ipairs(assert(bounds.array(result.tools, 64))) do found[#found + 1] = assert(bounds.id(assert(bounds.object(raw)).name)) end
    table.sort(found)
    return table.concat(found, ",")
end
local GOLDEN = [==[
paired call_tool,capabilities,docs,session,thread_read
granted bee.mcp:notes call_tool,capabilities,docs,question,session,thread_message,thread_read
granted bee.mcp:sessions call_tool,capabilities,docs,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read
granted bee.mcp:profiles call_tool,capabilities,docs,profile,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,thread_message,thread_read
granted bee.mcp:authoring call_tool,capabilities,delivery,docs,overlay,profile,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
granted bee.mcp:packages call_tool,capabilities,delivery,docs,hub_publish,overlay,profile,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
granted bee.mcp:capabilities call_tool,capabilities,delivery,docs,elevation,http_request,hub_publish,overlay,process_run,profile,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
granted bee.hub:library call_tool,capabilities,components,delivery,docs,elevation,http_request,hub_install,hub_publish,overlay,process_run,profile,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
granted bee.app:share call_tool,capabilities,components,delivery,docs,elevation,http_request,hub_install,hub_publish,overlay,process_run,profile,publish,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
granted bee.app:runtime application_open,call_tool,capabilities,components,delivery,docs,elevation,http_request,hub_install,hub_publish,overlay,process_run,profile,publish,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
granted bee.app:tools app_tools,application_open,call_tool,capabilities,components,delivery,docs,elevation,http_request,hub_install,hub_publish,overlay,process_run,profile,publish,question,session,session_await,session_cancel,session_catalog,session_get,session_join,session_list,session_manage,session_open,session_run,session_send,tests,thread_message,thread_read
revoked error {"code":-32600,"message":"binding is revoked"}]==]
local function define_tests()
    value(gateway.open({address = assert(gateway.endpoint())}))
    test.describe("External client trait admission", function()
        test.it("lists the paired tools, each granted trait's tools, and nothing once revoked", function()
            local paired = value(external.request({name = "Golden client", workspace_id = WORKSPACE, caller = "fixture-cli"}))
            decide(paired, "approved")
            local id = assert(bounds.id(paired.client_id))
            local issued = value(external.complete(id, "fixture-cli"))
            local endpoint, action, token = assert(bounds.text(issued.endpoint, 256)), assert(bounds.id(issued.action_id)), assert(bounds.text(issued.token, 128))
            local lines: {string} = {"paired " .. listed(rpc(endpoint, action, token, "tools/list", {}))}
            for _, trait in ipairs(TRAITS) do
                local asked = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {operation = "request_access",
                    idempotency_key = "golden-" .. trait:gsub("[^%w]", "-"), traits = {trait}, reason = "Golden " .. trait}})
                local result = bounds.object(asked.result)
                local content = result and bounds.object(result.structuredContent)
                local approval = content and content.ok == true and bounds.object(content.value) or nil
                if approval and approval.approval_id then
                    decide(approval, "approved")
                    lines[#lines + 1] = "granted " .. trait .. " " .. listed(rpc(endpoint, action, token, "tools/list", {}))
                else
                    local fault = content and bounds.object(content.error) or bounds.object(asked.error)
                    lines[#lines + 1] = "refused " .. trait .. " " .. tostring(fault and fault.message)
                end
            end
            value(external.revoke(id, WORKSPACE))
            lines[#lines + 1] = "revoked " .. listed(rpc(endpoint, action, token, "tools/list", {}))
            local actual = table.concat(lines, "\n")
            test.eq(actual, GOLDEN)
        end)
        test.it("grants bee.mcp:profiles separately through approval without sessions and stops it when revoked", function()
            local paired = value(external.request({name = "Profiles client", workspace_id = WORKSPACE, caller = "fixture-profiles"}))
            decide(paired, "approved")
            local id = assert(bounds.id(paired.client_id))
            local issued = value(external.complete(id, "fixture-profiles"))
            local endpoint, action, token = assert(bounds.text(issued.endpoint, 256)), assert(bounds.id(issued.action_id)), assert(bounds.text(issued.token, 128))
            test.eq(listed(rpc(endpoint, action, token, "tools/list", {})), "call_tool,capabilities,docs,session,thread_read")
            local early = rpc(endpoint, action, token, "tools/call", {name = "profile", arguments = {operation = "list"}})
            local early_error = assert(bounds.object(early.error))
            local early_message = tostring(early_error.message)
            test.is_true(early_message:find('traits ["bee.mcp:profiles"]', 1, true) ~= nil, early_message)

            local asked = rpc(endpoint, action, token, "tools/call", {name = "session", arguments = {operation = "request_access",
                idempotency_key = "profiles-only", traits = {"bee.mcp:profiles"}, reason = "Read saved profiles"}})
            local result = assert(bounds.object(asked.result))
            local content = assert(bounds.object(result.structuredContent))
            test.eq(content.ok, true, tostring(json.encode(content)))
            decide(assert(bounds.object(content.value)), "approved")
            test.eq(listed(rpc(endpoint, action, token, "tools/list", {})), "call_tool,capabilities,docs,profile,session,thread_read")

            local no_sessions = rpc(endpoint, action, token, "tools/call", {name = "session_list", arguments = {}})
            local no_sessions_error = assert(bounds.object(no_sessions.error))
            test.eq(no_sessions_error.code, -32602)
            test.is_true(tostring(no_sessions_error.message):find('traits ["bee.mcp:sessions"]', 1, true) ~= nil, tostring(no_sessions_error.message))

            local cross_workspace = rpc(endpoint, action, token, "tools/call", {name = "profile", arguments = {operation = "list", workspace_id = "other-ws"}})
            local cross_error = assert(bounds.object(cross_workspace.error))
            test.eq(cross_error.code, -32602)
            test.is_true(tostring(cross_error.message):find("workspace_id", 1, true) ~= nil, tostring(cross_error.message))

            value(external.revoke(id, WORKSPACE))
            local after_revoke = rpc(endpoint, action, token, "tools/call", {name = "profile", arguments = {operation = "list"}})
            test.is_true(tostring(json.encode(after_revoke)):find("revoked", 1, true) ~= nil, tostring(json.encode(after_revoke)))
        end)
    end)
end
return test.run_cases(define_tests)

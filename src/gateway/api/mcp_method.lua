-- MIT. The MCP endpoint: POST /mcp/{action}. It authenticates the bearer
-- token against the action, decodes one JSON-RPC request, and maps a tool
-- call to one owner operation run as the bound subject under host-named
-- policies. It writes no record itself; the thread owner authorizes again.
-- Past the host's drain deadline nothing is served.
local http = require("http")
local json = require("json")
local funcs = require("funcs")
local system = require("system")
local security = require("security")
local calls = require("calls")
local surfaces = require("surfaces")
local transport_admission = require("admission")
local mcp = require("mcp")
local tool_arguments = require("tool_arguments")
local session_tools = require("session_tools")
local machines = require("machines")
local bounds = require("bounds")
local app_tools = require("app_tools")
local profile_scope = require("profile_scope")
local attempt_grants = require("attempt_grants")
local database = require("database")
local subject_call = require("subject_call")
local profile_proposals = require("profile_proposals")
type Object = {[string]: unknown}
type Binding = calls.Binding
type BoundSurface = calls.BoundSurface
type RuntimeGrant = calls.RuntimeGrant
type OwnerFault = {code: string, message: string, field: string?, retryable: boolean?, remedy: string?}
type OwnerSuccess = {ok: true, value: unknown, replayed: boolean?}
type OwnerFailure = {ok: false, value: unknown?, error: OwnerFault, replayed: boolean?}
type OwnerReply = OwnerSuccess | OwnerFailure
local function policies_for(names: {string}): ({security.Policy}?, string?)
    local policies: {security.Policy} = {}
    for index, name in ipairs(names) do
        local selected: string? = name
        if mcp.is_tool_policy_reference(name) then
            local target, link_error = subject_call.linked(name, "built-in tool policy")
            if not target then return nil, link_error and link_error.error and link_error.error.message or "tool policy is unavailable" end
            selected = target
        end
        local policy, err = security.policy(assert(selected))
        if err or not policy then return nil, "policy " .. tostring(selected) .. " unavailable" end
        policies[index] = policy
    end
    return policies, nil
end
local function answer(response: http.Response, status: number, body: Object)
    response:set_status(status)
    response:set_content_type(http.CONTENT.JSON)
    response:write_json(body)
end
-- One normalized tool refusal: the {code, message, field, retryable, remedy}
-- shape naming the next call, as text and as structured content.
local function refused(code: string, message: string, field: string?, retryable: boolean?, remedy: string?): Object
    local fault = mcp.tool_error(code, message, field, retryable == true, remedy)
    return mcp.tool_result(json.encode(fault) or "{}", true, fault)
end
local function owner_fault(raw: unknown): (OwnerFault?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "owner failure has no error object" end
    local extra = bounds.fields(value, {"code", "message", "field", "retryable", "remedy"})
    if extra then return nil, extra end
    local code, message = bounds.id(value.code), bounds.text(value.message, 4096)
    if not code or not message then return nil, "owner failure is malformed" end
    local field: string? = nil
    if value.field ~= nil then
        field = bounds.id(value.field)
        if not field then return nil, "owner failure field is malformed" end
    end
    local retryable: boolean? = nil
    if value.retryable ~= nil then
        if type(value.retryable) ~= "boolean" then return nil, "owner failure retryable is malformed" end
        retryable = value.retryable
    end
    local remedy: string? = nil
    if value.remedy ~= nil then
        remedy = bounds.text(value.remedy, 4096)
        if not remedy then return nil, "owner failure remedy is malformed" end
    end
    return {code = code, message = message, field = field, retryable = retryable, remedy = remedy}, nil
end
local function decode_owner_reply(raw: unknown): (OwnerReply?, string?)
    local reply = bounds.object(raw)
    if not reply then return nil, "owner reply must be an object" end
    if type(reply.ok) ~= "boolean" then return nil, "owner reply must declare ok" end
    local replayed: boolean? = nil
    if reply.replayed ~= nil then
        if type(reply.replayed) ~= "boolean" then return nil, "owner reply replayed flag is malformed" end
        replayed = reply.replayed
    end
    if reply.error ~= nil then
        local extra = bounds.fields(reply, {"ok", "value", "error", "replayed"})
        if extra then return nil, extra end
        if reply.ok then return nil, "successful owner reply includes an error" end
        local fault, fault_error = owner_fault(reply.error)
        if not fault then return nil, fault_error end
        return {ok = false, value = reply.value, error = fault, replayed = replayed}, nil
    end
    -- A Hub reply carries its untruncated message as full_message beside the
    -- bounded message the fault reports.
    if reply.code ~= nil or reply.message ~= nil or reply.commit ~= nil then
        local extra = bounds.fields(reply, {"ok", "value", "code", "message", "full_message", "replayed", "commit"})
        if extra then return nil, extra end
        if replayed == nil then return nil, "transaction reply has no replayed flag" end
        if reply.commit ~= nil and type(reply.commit) ~= "boolean" then return nil, "transaction reply commit flag is malformed" end
        if reply.ok then
            if reply.code ~= nil or reply.message ~= nil then return nil, "successful transaction reply includes an error" end
            return {ok = true, value = reply.value, replayed = replayed}, nil
        end
        local fault, fault_error = owner_fault({code = reply.code, message = reply.message})
        if not fault then return nil, fault_error end
        return {ok = false, value = reply.value, error = fault, replayed = replayed}, nil
    end
    local extra = bounds.fields(reply, {"ok", "value", "replayed"})
    if extra then return nil, extra end
    if reply.ok then return {ok = true, value = reply.value, replayed = replayed}, nil end
    return nil, "owner failure has no error details"
end
-- The executor that runs a tool as the bound subject under the tool's
-- host-named scope. The endpoint's own right to invoke these operations
-- is a separate grant; membership is the thread owner's decision.
local function subject_executor(binding: Binding, tool: mcp.Tool, values: Object?, runtime: RuntimeGrant?, grants: {surfaces.ResourceGrant}?, with_approvals: boolean?): (funcs.Executor?, Object?)
    local policies, policy_error = policies_for(tool.policies)
    if not policies then return nil, refused("UNAVAILABLE", policy_error or "tool policy is unavailable") end
    if with_approvals then
        policies, policy_error = profile_proposals.policies(policies)
        if not policies then return nil, refused("UNAVAILABLE", policy_error or "approval policy is unavailable") end
    end
    local executor, setup_error = subject_call.executor(binding, policies, values or {}, runtime, grants)
    if not executor then
        local fault = setup_error and setup_error.error
        return nil, refused(fault and fault.code or "DENIED", fault and fault.message or "bound subject executor is unavailable")
    end
    return executor, nil
end
local function reply_result(reply: unknown, call_error: unknown): Object
    if call_error then return refused("UNAVAILABLE", tostring(call_error), nil, true, "retry the same call") end
    local decoded, decode_error = decode_owner_reply(reply)
    if not decoded then return refused("UNAVAILABLE", decode_error or "owner returned an invalid reply") end
    local projected: Object
    if decoded.ok then projected = {ok = true, value = decoded.value}
    else
        local value = bounds.object(decoded.value)
        local remedy = value and bounds.text(value.remedy, 4096) or nil
        local fault = assert(decoded.error)
        projected = mcp.tool_error(assert(fault.code), assert(fault.message),
            fault.field, fault.retryable == true, remedy or fault.remedy)
    end
    local encoded, encode_error = json.encode(projected)
    if encode_error or not encoded then return refused("UNAVAILABLE", "owner reply could not be encoded") end
    return mcp.tool_result(encoded, not decoded.ok, projected)
end
local function describe_tools(available: {mcp.Tool}, app_descriptors: {[string]: mcp.AppTool}?): {Object}
    local described: {Object} = {}
    for _, item in ipairs(available) do
        local description: Object = {name = item.name, description = item.description,
            inputSchema = item.schema, outputSchema = mcp.OUTPUT_SCHEMAS[item.name], annotations = item.annotations}
        if item.application and app_descriptors and app_descriptors[item.name] then
            local projection = mcp.app_projection({tools = {app_descriptors[item.name]}, diagnostics = {}}, {})
            if projection.listed[1] then description = projection.listed[1] end
        end
        described[#described + 1] = description
    end
    return described
end
local function capabilities(binding: Binding, bound: BoundSurface, available: {mcp.Tool}): Object
    local config = bound.configuration
    local tools: {Object} = {}
    for _, item in ipairs(available) do
        tools[#tools + 1] = {name = item.name, description = item.description, policies = item.policies, annotations = item.annotations}
    end
    local traits: {Object} = {}
    for _, trait in ipairs(config.catalog.traits) do
        traits[#traits + 1] = {id = trait.id, title = trait.title, prompt = trait.prompt, tools = trait.tools}
    end
    return reply_result({ok = true, value = {workspace_id = binding.workspace_id, thread_id = binding.thread_id,
        action_id = binding.action_id, revision = bound.revision, digest = bound.digest,
        tools = tools, traits = traits, allowed_traits = config.allowed_traits, active_traits = bound.selection.active,
        requestable_access = config.access, resource_grants = config.resource_grants,
        thread_access = {thread_id = binding.thread_id,
            note = "thread_read reads the bound thread and thread_message records a note on it; sessions are addressed through the session_* tools"},
        authoring = {guide_tool = "overlay", guide_operation = "guide",
            preflight_tool = "delivery", preflight_operation = "preflight",
            note = "read docs/app_capabilities for app requests, grants and risk classes; then docs/build_bee_app and preflight a frozen digest before delivery request"}}}, nil)
end
-- A caller may name a member_thread it is an active member of, such as the
-- thread of a session it opened. The thread owner checks membership again on the
-- read, but the endpoint refuses early so an unrelated thread is never
-- offered as if it were this binding's own, and strips the field before the
-- owner call so the owner's field allow-list stays exact.
local function member_thread(executor: funcs.Executor, request: Object, bound: string): (string?, Object?)
    local supplied = request.member_thread
    if supplied == nil then return bound, nil end
    request.member_thread = nil
    local thread_id = bounds.id(supplied)
    if not thread_id then return nil, refused("INVALID_ARGUMENT", "member_thread must be a thread identifier") end
    local reply, call_error = executor:call("bee.threads.binding:get", {thread_id = thread_id})
    if call_error then return nil, refused("UNAVAILABLE", tostring(call_error)) end
    local answer_body = bounds.object(reply)
    local value = answer_body and answer_body.ok == true and bounds.object(answer_body.value) or nil
    local membership = value and bounds.object(value.membership)
    if not membership or membership.active ~= true then
        return nil, refused("NOT_FOUND", "member_thread " .. thread_id .. " is not a thread this caller belongs to")
    end
    return thread_id, nil
end

-- The default session tools are projections of the bee.sessions owner
-- contracts. The owner binding opens as the bound subject; the request is the
-- validated payload and identity travels only in the authenticated context. A
-- reply that violates the published schema is an owner fault, not a result.
local function session_projection(binding: Binding, tool: mcp.Tool, request: Object, values: Object, grants: {surfaces.ResourceGrant}?): Object
    local policies, policy_error = policies_for(tool.policies)
    if not policies then return refused("UNAVAILABLE", policy_error or "tool policy is unavailable") end
    local contract_id = session_tools.target(tool.name)
    if not contract_id then return refused("INTERNAL", "session tool has no owner contract") end
    local instance, failure = subject_call.contract(binding, policies, values, contract_id, grants)
    if not instance then
        local fault = failure and failure.error
        return refused(fault and fault.code or "DENIED", fault and fault.message or "owner binding is unavailable", nil, true)
    end
    local remedy = request.operation_key ~= nil and "retry with the same operation_key" or nil
    local detail = request.detail == true
    request.detail = nil
    local reply, call_error = session_tools.call(instance, tool.name, request)
    if call_error then return refused("UNAVAILABLE", tostring(call_error), nil, true, remedy) end
    local checked, check_error = session_tools.result(tool.name, reply, bounds.id(request.operation))
    if not checked then return refused("UNAVAILABLE", check_error or "owner returned an invalid reply", nil, true, remedy) end
    if not detail then
        local names = machines.read()
        local node = type(request.node) == "string" and request.node or system.node.id()
        checked = session_tools.summarize(tool.name, checked, names[node])
    end
    checked = session_tools.with_other_bees(tool.name, request, checked, machines.peers(machines.members(), system.node.id()))
    local encoded, encode_error = json.encode(checked)
    if encode_error or not encoded then return refused("UNAVAILABLE", "owner reply could not be encoded", nil, true, remedy) end
    return mcp.tool_result(encoded, checked.ok ~= true, checked)
end
-- subject_name is what the person calls the caller: the name a paired client
-- gave itself, or the label of an agent's session.
local function subject_name(binding: Binding): string?
    if not binding.subject:match("^bs:") then return calls.external_name(binding.binding_id) end
    local raw, name_error = funcs.call("bee.threads.sessions.binding:agent_name", {workspace_id = binding.workspace_id, session = binding.subject})
    local named = not name_error and bounds.object(raw)
    local value = named and named.ok == true and bounds.object(named.value)
    return value and bounds.line(value.name, 160) or nil
end
local function run(binding: Binding, bound: BoundSurface, available: {mcp.Tool}, tool: mcp.Tool, request: Object,
    values: Object, runtime: RuntimeGrant?, grants: {surfaces.ResourceGrant}?): Object
    if session_tools.is_session_tool(tool.name) then return session_projection(binding, tool, request, values, grants) end
    local profile_approval = profile_proposals.needs_approvals(tool.name, request)
    -- A delivered version names who made it.
    if tool.name == "delivery" then binding.subject_name = subject_name(binding) end
    local executor, failure = subject_executor(binding, tool, values, runtime, grants, profile_approval)
    if not executor then return assert(failure) end
    if tool.application then
        local descriptor = bound.configuration.app_tools and bound.configuration.app_tools[tool.name] or nil
        if not descriptor then
            local found, err = app_tools.find(binding.workspace_id or "", tool.name)
            if not found then return refused("TOOLS_CHANGED", err or "application tool is unavailable") end
            descriptor = found
        end
        local reply, call_failure = executor:call(tool.operation, {tool = tool.name, arguments = request})
        local invalid = not call_failure and mcp.app_tool_reply(descriptor, reply) or nil
        if invalid then return refused("INVALID_REPLY", invalid) end
        return reply_result(reply, call_failure)
    end
    if tool.name == "capabilities" then return capabilities(binding, bound, available) end
    if profile_approval then
        local reply, call_error = profile_proposals.run(binding, bound, executor, request)
        return reply_result(reply, call_error)
    end
    if tool.name == "question" then
        local operation = request.operation
        if operation == "ask" then
            if not bounds.text(request.prompt, 4096) or not bounds.object(request.response_schema) then return refused("INVALID_ARGUMENT", "question needs prompt and response_schema") end
            local payload: Object = {binding_id = binding.binding_id, attempt_id = binding.attempt_id}
            payload.requester_name = subject_name(binding)
            local proposal = {kind = "operation", ref = "bee.approvals:question", revision = "1", payload = payload}
            local reply, err = executor:call(tool.operation, {contract_version = 2, workspace_id = binding.workspace_id,
                idempotency_key = request.idempotency_key, request_kind = "question", policy = "agent-access", proposal = proposal,
                prompt = {text = request.prompt}, response_schema = request.response_schema, ttl_ms = request.ttl_ms,
                thread_id = binding.thread_id, origin = {instance_id = binding.binding_id, thread_id = binding.thread_id, action_id = binding.action_id, attempt_id = binding.attempt_id},
                scope = {type = "exact", parameters = proposal}, presentation = "inbox"})
            return reply_result(reply, err)
        end
        local raw, err = executor:call("bee.approvals.binding:read", {approval_id = request.approval_id})
        local decoded = bounds.object(raw)
        local found = decoded and bounds.object(decoded.value)
        local proposal = found and bounds.object(found.proposal)
        local payload = proposal and bounds.object(proposal.payload)
        if err or not decoded or decoded.ok ~= true then return reply_result(raw, err) end
        if not found or found.request_kind ~= "question" or not payload or payload.binding_id ~= binding.binding_id then
            return refused("DENIED", "question belongs to another binding")
        end
        if operation == "read" then return reply_result(raw, nil) end
        request.operation = nil
        local reply, withdraw_error = executor:call("bee.approvals.binding:withdraw", request)
        return reply_result(reply, withdraw_error)
    end
    if tool.name == "thread_read" then
        local selected, missing = member_thread(executor, request, binding.thread_id)
        if not selected then return assert(missing) end
        request.thread_id = selected
    end
    if tool.name == "elevation" or tool.name == "process_run" or tool.name == "http_request"
        or tool.name == "hub_install" or tool.name == "hub_publish" then
        request.binding_id = binding.binding_id
    end
    if tool.name == "thread_message" then
        request.kind = "message"
        request.thread_id = binding.thread_id
        -- An external client works on its action without an attempt.
        request.context = {action_id = binding.action_id, attempt_id = binding.attempt_state and binding.attempt_id or nil}
    end
    local reply, call_error = executor:call(tool.operation, request)
    if tool.name == "profile" and request.operation == "put" and not call_error then
        reply = profile_proposals.annotate_denial(reply)
    end
    return reply_result(reply, call_error)
end
-- The app_tools tool reports the projection: what is offered under which
-- name, and why anything is not.
local function app_listing(projection: mcp.AppProjection, node: unknown?): Object
    return reply_result({ok = true, value = mcp.app_listing(projection, node)}, nil)
end
local function trait_ceiling_of(config: surfaces.SurfaceConfig): {string}
    local ceiling: {string} = {}
    for _, id in ipairs(config.allowed_traits) do ceiling[#ceiling + 1] = id end
    for _, id in ipairs(config.access and config.access.traits or {}) do
        if not bounds.member(id, ceiling) then ceiling[#ceiling + 1] = id end
    end
    return ceiling
end
local function handle_surface(response: http.Response, call: mcp.RequestCall, binding: Binding, loaded: calls.LoadedSurface): nil
    local bound, available, values = loaded.surface, loaded.tools, loaded.context
    local config = bound.configuration
    if call.method == "tools/list" then
        local listed = describe_tools(available, config.app_tools)
        listed[#listed + 1] = {name = "session", description = "Read or select traits/context. A tool or app you do not see is behind a trait: call operation request_access with traits [<trait id>], an idempotency_key and a reason, then poll operation access_status with its approval_id; only an approved request enables access for this agent. operation read lists the trait ids.",
            inputSchema = {type = "object", additionalProperties = false, required = {"operation"}, properties = {
                operation = {type = "string", enum = {"read", "select", "request_access", "access_status"}}, expected_revision = {type = "integer", minimum = 1},
                active_traits = {type = "array", items = {type = "string"}}, context = {type = "object"},
                idempotency_key = {type = "string"}, traits = {type = "array", items = {type = "string"}}, reason = {type = "string", maxLength = 1024}, approval_id = {type = "string"}}},
            outputSchema = mcp.OUTPUT_SCHEMAS.session,
            annotations = {readOnlyHint = false, destructiveHint = false, idempotentHint = false, openWorldHint = false}}
        listed[#listed + 1] = {name = "call_tool", description = "Call a currently active tool by name. Use session read for current schemas after changing traits; admission is checked on every call.",
            inputSchema = {type = "object", additionalProperties = false, required = {"name", "arguments"}, properties = {name = {type = "string"}, arguments = {type = "object"}}},
            outputSchema = mcp.OUTPUT_SCHEMAS.call_tool,
            annotations = {readOnlyHint = false, destructiveHint = false, idempotentHint = false, openWorldHint = false}}
        answer(response, http.STATUS.OK, mcp.result(call.id, {tools = listed}))
        return nil
    end
    if call.method ~= "tools/call" then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.METHOD_NOT_FOUND, "method not found")); return nil end
    local name = call.params.name
    if type(name) ~= "string" then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, "tool name required")); return nil end
    if name == "session" then
        if loaded.is_external then
            local recorded = calls.record_external_note(binding, "session")
            if not recorded.ok then answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(recorded, nil))); return nil end
        end
        local request = bounds.object(call.params.arguments)
        if not request then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, "session arguments required")); return nil end
        local allowed: {string} = {"operation"}
        if request.operation == "request_access" then allowed = {"operation", "idempotency_key", "traits", "reason"}
        elseif request.operation == "access_status" then allowed = {"operation", "approval_id"}
        elseif request.operation ~= "read" then allowed = {"operation", "expected_revision", "active_traits", "context"} end
        local extra = bounds.fields(request, allowed)
        if extra then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, extra)); return nil end
        if request.operation == "request_access" then
            answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(surfaces.request_access(binding,
                {idempotency_key = request.idempotency_key, traits = request.traits, reason = request.reason}), nil))); return nil
        end
        if request.operation == "access_status" then
            local approval_id = bounds.id(request.approval_id)
            if not approval_id then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, "approval_id required")); return nil end
            answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(surfaces.access_status(binding, approval_id), nil))); return nil
        end
        if request.operation == "read" then
            answer(response, http.STATUS.OK, mcp.result(call.id, reply_result({ok = true, value = {revision = bound.revision,
                traits = config.catalog.traits, requestable_access = config.access, allowed_traits = config.allowed_traits, active_traits = bound.selection.active, context = values,
                dynamic_keys = config.dynamic_keys, tools = describe_tools(available, config.app_tools)}}, nil))); return nil
        end
        local revision = bounds.count(request.expected_revision)
        if request.operation ~= "select" or not revision or revision < 1 then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, "select needs a positive expected_revision")); return nil end
        local selected = surfaces.select_surface(binding, revision, request.active_traits, request.context)
        -- Trait selection changes the admitted tool set: the server advertises
        -- listChanged and names the new revision here, so the client re-lists
        -- tools and reads session for the current schemas before calling one.
        if type(selected) == "table" and selected.ok == true then
            local value = bounds.object(selected.value) or {}
            value.tools_changed = true
            value.remedy = "call tools/list, then session read, before the next tools/call"
            selected = {ok = true, value = value}
        end
        answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(selected, nil)))
        return nil
    end
    if name == "call_tool" then
        local forwarded = bounds.object(call.params.arguments)
        if not forwarded or bounds.fields(forwarded, {"name", "arguments"}) or type(forwarded.name) ~= "string" then
            answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, "call_tool needs name and arguments")); return nil
        end
        name = forwarded.name
    end
    answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, mcp.unadmitted_message(name, config.catalog.traits, trait_ceiling_of(config))))
    return nil
end
local function handle(): nil
    local request, request_error = http.request({max_body = mcp.MAX_BODY_BYTES})
    local response = http.response()
    if not request or not response then return nil end
    if request_error then answer(response, http.STATUS.BAD_REQUEST, mcp.failure(nil, mcp.INVALID_REQUEST, "unreadable request")); return nil end
    local action_id, token, rejected = transport_admission.headers(request)
    if not action_id or not token then
        local fault = assert(rejected)
        answer(response, fault.status, mcp.failure(nil, mcp.INVALID_REQUEST, fault.message))
        return nil
    end
    local authorized, http_fault = calls.authorize_mcp(token, action_id, request:host() or "", function(): (mcp.Call?, number?, integer?, string?)
        local body, body_error = request:body_json()
        if body_error then return nil, http.STATUS.BAD_REQUEST, mcp.PARSE_ERROR, "body is not JSON" end
        local call, decode_error = mcp.decode(body)
        if not call then return nil, http.STATUS.BAD_REQUEST, mcp.INVALID_REQUEST, decode_error or "invalid request" end
        return call, nil, nil, nil
    end)
    if not authorized then
        local fault = assert(http_fault)
        answer(response, fault.status, mcp.failure(nil, fault.rpc_code or mcp.INVALID_REQUEST, fault.message))
        return nil
    end
    local call = authorized.call
    if call.notification then response:set_status(http.STATUS.ACCEPTED); return nil end
    if authorized.stage == "protocol" then
        answer(response, http.STATUS.OK, mcp.result(call.id, call.method == "initialize" and mcp.initialize(mcp.INSTRUCTIONS) or {}))
        return nil
    end
    if authorized.stage == "reply" then
        answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(authorized.reply, nil)))
        return nil
    end
    if authorized.stage == "surface" then
        return handle_surface(response, call, authorized.binding, authorized.loaded)
    end
    local binding, loaded, tool, parameters = authorized.binding, authorized.loaded, authorized.tool, authorized.parameters
    local bound, available, values = loaded.surface, loaded.tools, loaded.context
    local config = bound.configuration
    binding.approving_grant_id = authorized.grant_id
    if loaded.is_external then
        local recorded = calls.record_external_note(binding, tool.name)
        if not recorded.ok then answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(recorded, nil))); return nil end
    end
    local arguments: Object? = nil
    local argument_error: string? = nil
    if session_tools.is_session_tool(tool.name) then
        arguments, argument_error = session_tools.decode(tool.name, parameters)
    elseif tool.name == "profile" or tool.name == "workspace" then
        arguments, argument_error = mcp.folded_arguments(tool, parameters)
    else
        local decoded, err, handled = tool_arguments.decode(tool.name, parameters, binding.workspace_id)
        if handled then arguments, argument_error = decoded, err
        else arguments, argument_error = mcp.configured_arguments(tool, parameters) end
    end
    if arguments and (session_tools.is_session_tool(tool.name) or tool.name == "workspace") then
        argument_error = session_tools.resolve_node(arguments, machines.read())
        if argument_error then arguments = nil end
    end
    if arguments and (tool.name == "delivery" or tool.name == "publish") then
        argument_error = tool_arguments.bound_workspace(arguments, binding.workspace_id)
        if argument_error then arguments = nil end
    end
    if not arguments then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, argument_error or "invalid arguments")); return nil end
    local grant_error: string? = nil
    if config.resource_grants and #config.resource_grants > 0 then
        local db, open_error = database.open()
        if not db then grant_error = open_error or "folder grants are unavailable"
        else
            grant_error = profile_scope.revalidate(config.resource_grants, function(grant: string) return attempt_grants.check(db, binding.attempt_id, grant) end)
            db:release()
        end
    end
    if grant_error then answer(response, http.STATUS.OK, mcp.result(call.id, refused("DENIED", grant_error))); return nil end
    local application: {definition: string, trait: string}? = nil
    if tool.application then
        for _, declared in ipairs(config.catalog.traits) do
            if declared.application_ref and bounds.member(tool.name, declared.tools) then
                application = {definition = declared.application_ref, trait = declared.id}
            end
        end
    end
    local function peer_access(host: string, destination: string, operation: string): (boolean, string?)
        if host == system.node.id() then return false, nil end
        local raw, err = funcs.call("bee.threads.sessions.binding:peer_access", {workspace_id = binding.workspace_id, subject = binding.subject,
            peer = host, destination = destination, operation = operation, action = binding.action_id})
        local reply = not err and bounds.object(raw)
        local value = reply and reply.ok == true and bounds.object(reply.value)
        if value and value.granted == true then return true, nil end
        if not value then return false, "this agent's access to sessions on that bee could not be checked" end
        if value.outcome == "pending" then return false, "this agent has no access to sessions on that bee yet; the request is in Needs you" end
        if value.outcome == "denied" then return false, "the person declined this agent's access to sessions on that bee; do not retry, tell the person and ask again in a later turn if they want it" end
        return false, "the request for this agent's access to sessions on that bee ended without an answer; a later turn asks again"
    end
    local scope_error = profile_scope.check(config.profile, tool.name, session_tools.operation(tool.name, arguments) or tool.operation, binding.workspace_id, arguments, application, peer_access)
    if scope_error then answer(response, http.STATUS.OK, mcp.failure(call.id, mcp.INVALID_PARAMS, scope_error)); return nil end
    if tool.name == "app_tools" then
        if arguments.node ~= nil or arguments.operation ~= "list" then
            answer(response, http.STATUS.OK, mcp.result(call.id, refused("DENIED", "activate the application's trait and call its named tools")))
            return nil
        end
        local tools: {app_tools.Tool} = {}
        local found, err = app_tools.discover(binding.workspace_id or "")
        if not found then answer(response, http.STATUS.OK, mcp.result(call.id, refused("UNAVAILABLE", err or "application discovery unavailable"))); return nil end
        for _, item in ipairs(found.tools) do
            for _, selected in ipairs(available) do
                if selected.application and selected.name == item.alias then tools[#tools + 1] = item end
            end
        end
        answer(response, http.STATUS.OK, mcp.result(call.id, app_listing(mcp.app_projection({tools = tools, diagnostics = found.diagnostics}, {}), nil)))
        return nil
    end
    local runtime: RuntimeGrant? = nil
    if tool.name == "application_open" then
        if not authorized.runtime then
            answer(response, http.STATUS.OK, mcp.result(call.id, reply_result(authorized.runtime_error, nil)))
            return nil
        end
        runtime = authorized.runtime
    end
    binding.agent_traits = trait_ceiling_of(config)
    binding.agent_profile_write = tool.name == "profile" and (arguments.operation == "put" or arguments.operation == "propose")
    answer(response, http.STATUS.OK, mcp.result(call.id, run(binding, bound, available, tool, arguments, values, runtime, config.resource_grants)))
    return nil
end
return {handle = handle}

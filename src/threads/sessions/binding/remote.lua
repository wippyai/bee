-- MIT. An operation another bee answers. Its reply enters this bee here and is
-- checked once, against the shapes of the owner contract.
local hive = require("hive")
local bounds = require("bounds")
local protocol = require("protocol")
local M = {}
type Object = {[string]: unknown}
-- problem_of says how a value breaks what the operation answers, or nil.
local function problem_of(operation: string, value: unknown): string?
    local problem: string?
    if operation == "open" then
        local answer = bounds.object(value)
        -- Resuming a conversation answers the approval it waits for.
        if answer and answer.status == "approval_required" then
            return not bounds.id(answer.approval_id) and "resume approval omits its identity" or nil
        end
        _, problem = protocol.decode_open_receipt(value)
    elseif operation == "run" or operation == "send" then _, problem = protocol.decode_work_receipt(value)
    elseif operation == "await" then _, problem = protocol.decode_any_await(value)
    elseif operation == "join" then _, problem = protocol.decode_join_await(value)
    elseif operation == "get" then _, problem = protocol.decode_get(value)
    elseif operation == "list" then _, problem = protocol.decode_list_page(value)
    elseif operation == "history" then _, problem = protocol.decode_history(value)
    elseif operation == "cancel" or operation == "close" then _, problem = protocol.decode_control_receipt(value)
    elseif operation == "remove" then _, problem = protocol.decode_removal(value)
    elseif operation == "rename" then _, problem = protocol.decode_rename(value)
    elseif operation == "catalog" then _, problem = protocol.decode_catalog_page(value)
    else problem = "unknown session operation" end
    return problem
end

-- answers_another says that a peer answered about a subject nobody asked for.
local function answers_another(operation: string, arguments: Object, value: Object): boolean
    if operation == "await" then return value.subject ~= arguments.subject end
    if operation == "send" or operation == "remove" or operation == "rename" then return value.session ~= arguments.session end
    if operation == "cancel" then return value.effect ~= "cancel" or value.subject ~= arguments.work end
    if operation == "close" then return value.effect ~= "close" or value.subject ~= arguments.session end
    if operation == "get" then
        local subject = bounds.object(value.value)
        for _, kind in ipairs({"session", "work", "operation"}) do
            if arguments[kind] ~= nil then return value.kind ~= kind or not subject or subject[kind] ~= arguments[kind] end
        end
    end
    if operation == "join" then
        local works, children = bounds.array(arguments.works, protocol.MAX_ITEMS) or {}, bounds.array(value.children, protocol.MAX_ITEMS) or {}
        if #works ~= #children then return true end
        for index, child in ipairs(children) do
            if (assert(bounds.object(child))).subject ~= works[index] then return true end
        end
    end
    return false
end

function M.call(node: string, operation: string, arguments: Object): Object
    local workspace: string? = nil
    local spec, filter = bounds.object(arguments.spec), bounds.object(arguments.filter)
    if spec then workspace = bounds.id(spec.workspace) end
    if filter then workspace = bounds.id(filter.workspace) or workspace end
    for _, field in ipairs({"session", "work", "subject", "operation"}) do
        local ref = arguments[field]
        if type(ref) == "string" then workspace = ref:match("^[a-z]+:[^:]+:([^:]+):[^:]+$") or workspace end
    end
    local result, err, code = hive.call({node = node, workspace_id = workspace, application = "bee.harness.app:app", service = "sessions",
        operation = operation, arguments = arguments, idempotency_key = arguments.operation_key})
    local key = arguments.operation_key
    local function refused(message: string): Object
        return {ok = false, error = {code = code or (key and "UNKNOWN_OUTCOME" or "UNAVAILABLE"), message = message,
            retry = (code == "DENIED" or code == "INVALID") and "never" or key and "same_key" or "refresh", operation_key = key}}
    end
    if err then return refused(err) end
    local reply, malformed = protocol.decode_reply(result)
    if not reply then return refused(malformed or "peer reply is malformed") end
    if reply.ok then
        local problem = problem_of(operation, reply.value)
        if problem then return refused(problem) end
        if answers_another(operation, arguments, assert(bounds.object(reply.value))) then return refused("peer answered another subject") end
    end
    return assert(bounds.object(result))
end
return M

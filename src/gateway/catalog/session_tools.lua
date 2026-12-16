-- MIT. The ten default session MCP tools as projections of the bee.sessions
-- owner contracts. The gateway validates arguments against the published
-- closed schemas, refuses caller identity in the payload, and validates each
-- owner reply against the published output schema. It implements no session
-- logic: every call is one owner contract method, which session_manage
-- selects by its operation.
local json = require("json")
local bounds = require("bounds")
local json_schema = require("json_schema")
local bundle_source = require("session_bundle")
local M = {}
M.CONTRACT = "bee.threads.sessions:contract"
M.CATALOG_CONTRACT = "bee.threads.sessions:catalog"
type Object = {[string]: unknown}
-- Tool is the one MCP tool declaration shape. application marks a tool an
-- admitted application offers; its calls run as that application.
-- A consent tool reaches an agent only as a tool the person enabled in the
-- profile or through a requestable trait the person approves.
-- title names the tool to the person.
type Tool = {name: string, title: string?, description: string, operation: string, policies: {string}, schema: Object, annotations: Object, application: boolean?, consent: boolean?}
type Target = {contract: string, method: string, read: boolean, destructive: boolean}

-- method: the owner contract method each tool projects.
local TARGETS: {[string]: Target} = {
    session_catalog = {contract = M.CATALOG_CONTRACT, method = "list", read = true, destructive = false},
    session_open = {contract = M.CONTRACT, method = "open", read = false, destructive = false},
    session_run = {contract = M.CONTRACT, method = "run", read = false, destructive = false},
    session_send = {contract = M.CONTRACT, method = "send", read = false, destructive = false},
    session_await = {contract = M.CONTRACT, method = "await", read = true, destructive = false},
    session_join = {contract = M.CONTRACT, method = "join", read = false, destructive = true},
    session_get = {contract = M.CONTRACT, method = "get", read = true, destructive = false},
    session_list = {contract = M.CONTRACT, method = "list", read = true, destructive = false},
    session_cancel = {contract = M.CONTRACT, method = "cancel", read = false, destructive = true},
}
local TITLES: {[string]: string} = {
    session_catalog = "Browse agents", session_open = "Open sessions", session_run = "Start work",
    session_send = "Send work to sessions", session_await = "Read work results", session_join = "Wait for multiple results",
    session_get = "Inspect sessions", session_list = "Find peer sessions", session_cancel = "Stop work", session_manage = "Close, remove and rename sessions",
}
-- session_manage: one owner method per operation, answered by its receipt.
M.MANAGE = "session_manage"
local MANAGE_METHODS: {[string]: string} = {close = "close", remove = "remove", rename = "rename"}
local MANAGE_RECEIPTS: {[string]: string} = {close = "CloseReceipt", remove = "RemoveReceipt", rename = "RenameReceipt"}
M.NAMES = {"session_catalog", "session_open", "session_run", "session_send", "session_await", "session_join",
    "session_get", "session_list", "session_cancel", M.MANAGE}

local bundle = assert(bounds.object((json.decode(bundle_source))))
local defs = assert(bounds.object(bundle["$defs"]))
local declared = assert(bounds.dense_list(bundle.tools, 64, "session tools"))

local function copy(value: unknown): unknown
    if type(value) ~= "table" then return value end
    local result: Object = table.create(0, 1)
    for key, child in pairs(value) do result[key] = copy(child) end
    return result
end

local function reference_name(node: Object): string?
    local reference = node["$ref"]
    if type(reference) ~= "string" then return nil end
    return (reference):match("^#/%$defs/([%w_]+)$")
end

-- dereference: the schema with every local reference replaced by its
-- definition, so a tool schema stands alone.
local function dereference(value: unknown): unknown
    if type(value) ~= "table" then return value end
    local node = value
    local name = reference_name(node)
    if name then return dereference(defs[name]) end
    local result: Object = table.create(0, 1)
    for key, child in pairs(node) do result[key] = dereference(child) end
    return result
end

function M.profile_schema(): Object
    return assert(bounds.object(dereference(defs.AgentProfile)))
end

-- closure: the definitions a schema reaches, transitively.
local function collect(value: unknown, into: Object)
    if type(value) ~= "table" then return end
    local node = value
    local name = reference_name(node)
    if name then
        if into[name] == nil then
            into[name] = defs[name]
            collect(defs[name], into)
        end
        return
    end
    for _, child in pairs(node) do collect(child, into) end
end

local function output_schema(tool: Object): Object
    local selected: Object = {}
    collect(tool.outputSchema, selected)
    local schema = assert(bounds.object(copy(tool.outputSchema)))
    schema.type = "object"
    schema["$schema"] = bundle["$schema"]
    schema["$defs"] = copy(selected)
    return schema
end

local INPUT: {[string]: Object} = {}
local OUTPUT: {[string]: Object} = {}
local DESCRIPTIONS: {[string]: string} = {}
for _, raw_tool in ipairs(declared) do
    local tool = assert(bounds.object(raw_tool))
    local name = assert(bounds.id(tool.name))
    local description = tool.description
    assert(type(description) == "string", "session tool description is not text")
    assert(TARGETS[name] or name == M.MANAGE, "unexpected session tool " .. name)
    INPUT[name] = assert(bounds.object(dereference(tool.inputSchema)))
    OUTPUT[name] = output_schema(tool)
    DESCRIPTIONS[name] = description
end
for _, name in ipairs(M.NAMES) do assert(INPUT[name], "missing session tool " .. name) end
M.OUTPUT_SCHEMAS = OUTPUT

-- tools: the ten declarations. The host-linked policy reference names the
-- scope the projection runs under; it never widens the owner's own checks.
function M.tools(policy: string, read: Object, write: Object): {Tool}
    local destructive = assert(bounds.object(copy(write)))
    destructive.destructiveHint = true
    local result: {Tool} = {}
    for _, name in ipairs(M.NAMES) do
        local target = TARGETS[name]
        local annotations = destructive
        local operation = M.CONTRACT
        if target then
            annotations = write
            if target.read then annotations = read elseif target.destructive then annotations = destructive end
            operation = target.contract .. "." .. target.method
        end
        result[#result + 1] = {name = name, title = TITLES[name], description = DESCRIPTIONS[name],
            operation = operation, policies = {policy},
            schema = INPUT[name], annotations = annotations}
    end
    return result
end

function M.is_session_tool(name: string): boolean return TARGETS[name] ~= nil or name == M.MANAGE end

-- target: the owner contract and method a call projects; session_manage
-- takes its method from the request's operation.
function M.target(name: string, request: Object?): (string?, string?)
    if name == M.MANAGE then
        local operation = request and request.operation
        return M.CONTRACT, type(operation) == "string" and MANAGE_METHODS[operation] or nil
    end
    local target = TARGETS[name]
    if not target then return nil, nil end
    return target.contract, target.method
end

-- operation: the owner operation one call exercises, as saved profile
-- scopes and workspace grants name it.
function M.operation(name: string, request: Object): string?
    local contract, method = M.target(name, request)
    if not contract or not method then return nil end
    return contract .. "." .. method
end

-- decode: the owner request for one tool call. Arguments are exactly the
-- published schema; caller identity is never a field and reaches the owner
-- only through the authenticated call context.
function M.decode(name: string, params: Object): (Object?, string?)
    local schema = INPUT[name]
    if not schema then return nil, "not a session tool" end
    local arguments = params.arguments
    if type(arguments) ~= "table" then return nil, "tool arguments must be an object" end
    local failure = json_schema.validate(schema, arguments)
    if failure then return nil, failure end
    local request = arguments
    if name == "session_join" and request.quorum ~= nil and (request.quorum) > #(request.works) then
        return nil, "quorum exceeds the number of works"
    end
    return request, nil
end

-- call: one owner method on an opened contract instance. The method is the
-- session_manage operation, so the owner request carries no operation.
function M.call(instance: Object, name: string, request: Object): (unknown, unknown)
    local _, method = M.target(name, request)
    if not method then return nil, "not a session tool" end
    local invoke = instance[method]
    if type(invoke) ~= "function" then return nil, "owner binding has no method " .. method end
    local owner_request = request
    if name == M.MANAGE then
        owner_request = {}
        for key, value in pairs(request) do if key ~= "operation" then owner_request[key] = value end end
    end
    return (invoke)(instance, owner_request)
end

-- resolve_node replaces a machine name in the request's node with the id of
-- the node of that machine; a node id and an unknown name stay as given.
-- names maps each node id to the name of its machine.
function M.resolve_node(request: Object, names: {[string]: string}): string?
    local node = request.node
    if type(node) ~= "string" or names[node] ~= nil then return nil end
    local found: {string} = {}
    for id, name in pairs(names) do
        if name:lower() == node:lower() then found[#found + 1] = id end
    end
    if #found == 0 then return nil end
    if #found > 1 then
        table.sort(found)
        return "machine name " .. node .. " is ambiguous: use one of the node ids " .. table.concat(found, ", ")
    end
    request.node = found[1]
    return nil
end

-- summarize replaces each session of a successful session_list reply with its
-- summary: the ref, title, name, driver, state, whether it receives work, and
-- the machine it lives on.
function M.summarize(name: string, reply: Object, machine: string?): Object
    local value = bounds.object(reply.value)
    local items = value and value.items
    if name ~= "session_list" or reply.ok ~= true or type(items) ~= "table" then return reply end
    local summaries: {Object} = {}
    for index, raw in ipairs(items) do
        local item = bounds.object(raw)
        if item then
            summaries[index] = {session = item.session, title = item.title, name = item.name, driver = item.driver,
                lifecycle = item.lifecycle, activity = item.activity, can_receive_work = item.can_receive_work, machine = machine}
        end
    end
    value.items = summaries
    return reply
end

-- with_other_bees names the hive's other bees in a successful reply to a
-- session_list that selected no node, so the agent can list their sessions.
function M.with_other_bees(name: string, request: Object, reply: Object, names: {string}): Object
    local value = bounds.object(reply.value)
    if name ~= "session_list" or request.node ~= nil or reply.ok ~= true or not value or #names == 0 then return reply end
    local listed: {string} = {}
    for index, machine in ipairs(names) do if index <= 16 then listed[index] = machine end end
    value.bees = listed
    value.hint = 'Other bees of this hive; pass node: "<machine>" to list their sessions.'
    return reply
end

local resolved: {[string]: Object} = {}

-- result: the owner reply when it satisfies the published output schema and,
-- for a mutation, echoes the operation key on failure. A session_manage
-- success is the receipt of the operation it answers.
function M.result(name: string, reply: unknown, operation: string?): (Object?, string?)
    local declaration = OUTPUT[name]
    if not declaration then return nil, "not a session tool" end
    local schema = resolved[name]
    if not schema then
        local body = assert(bounds.object(copy(declaration)))
        body["$defs"] = nil
        schema = assert(bounds.object(dereference(body)))
        resolved[name] = schema
    end
    if type(reply) ~= "table" then return nil, "owner reply must be an object" end
    local failure = json_schema.validate(schema, reply)
    if failure then return nil, "owner reply violates the published schema: " .. failure end
    if name == M.MANAGE and reply.ok == true then
        local receipt = operation and MANAGE_RECEIPTS[operation] or nil
        if not receipt then return nil, "a session_manage reply answers no operation" end
        local receipt_failure = json_schema.validate(assert(bounds.object(dereference(defs[receipt]))), reply.value)
        if receipt_failure then return nil, "owner reply is not the " .. receipt .. ": " .. receipt_failure end
    end
    return reply, nil
end

return M

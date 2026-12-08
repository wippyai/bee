-- MIT. Resolve the host-selected Threads journal binding once per operation.
-- Sessions never reaches into Threads storage or assumes a concrete table.
local registry = require("registry")
local funcs = require("funcs")
local M = {}
M.CONTRACT = "bee.threads:journal"
M.BINDING_REF = "bee.threads.sessions.env:threads_journal_ref"
M.METHODS = {"session_create", "session_attach", "session_describe", "session_scan", "session_transition", "session_remove", "session_rename", "work_send", "work_describe", "work_await",
    "work_history", "work_scan", "turn_reserve", "turn_recover", "turn_pull", "turn_accept", "turn_observation", "work_settle", "work_uncertain", "work_cancel",
    "operation_lookup", "operation_describe", "feed_read"}

type Entry = {[string]: unknown}
type Targets = {[string]: string}
type Snapshot = {get: (string) -> (unknown?, string?)}

local function object(value: unknown): Entry?
    if type(value) ~= "table" then return nil end
    return value
end

local function linked_binding(): (string?, string?)
    local reference, reference_error = registry.get(M.BINDING_REF)
    if reference_error or not reference then return nil, "Threads journal binding is not selected by the host" end
    local ref_data = object(reference.data)
    local ref = ref_data and ref_data.ref
    if type(ref) ~= "string" or ref == "" then return nil, "Threads journal binding requirement is not linked" end
    return ref, nil
end

local function resolve(): (Targets?, string?)
    local ref, ref_error = linked_binding()
    if not ref then return nil, ref_error end
    local pinned, pin_error = registry.snapshot()
    if pin_error or not pinned then return nil, "Threads journal registry snapshot is unavailable" end
    local raw, get_error = (pinned):get(ref)
    local binding = object(raw)
    if get_error or not binding or binding.kind ~= "contract.binding" then return nil, "selected Threads journal binding is unavailable" end
    local data = object(binding.data)
    local contracts = data and data.contracts
    if type(contracts) ~= "table" then return nil, "selected Threads journal binding has no contracts" end
    local methods: Entry? = nil
    for _, raw_contract in ipairs(contracts) do
        local contract = object(raw_contract)
        if contract and contract.contract == M.CONTRACT then
            if methods then return nil, "selected Threads journal binding declares its contract twice" end
            methods = object(contract.methods)
        end
    end
    if not methods then return nil, "selected binding does not implement " .. M.CONTRACT end
    local targets: Targets = {}
    for _, name in ipairs(M.METHODS) do
        local target = methods[name]
        if type(target) ~= "string" or target == "" then return nil, "Threads journal binding omits " .. name end
        local entry, entry_error = (pinned):get(target)
        local target_entry = object(entry)
        if entry_error or not target_entry or target_entry.kind ~= "function.lua" then
            return nil, "Threads journal target " .. name .. " is unavailable"
        end
        targets[name] = target
    end
    return targets, nil
end

type Fault = {code: string, message: string}

-- call invokes one journal operation and returns its value, or the code and
-- message of its refusal.
function M.call(method: string, request: unknown, executor: funcs.Executor?): (unknown?, Fault?)
    local allowed = false
    for _, name in ipairs(M.METHODS) do if name == method then allowed = true; break end end
    if not allowed then return nil, {code = "UNSUPPORTED", message = "unknown Threads journal operation"} end
    local targets, resolve_error = resolve()
    if not targets then return nil, {code = "UNAVAILABLE", message = tostring(resolve_error)} end
    local target = (targets)[method]
    if not target then return nil, {code = "UNAVAILABLE", message = "Threads journal binding omits " .. method} end
    local raw, call_error = (executor or funcs.new()):call(target, request)
    if call_error then return nil, {code = "UNAVAILABLE", message = tostring(call_error)} end
    local reply = object(raw)
    if not reply then return nil, {code = "UNAVAILABLE", message = "Threads journal returned a malformed Reply"} end
    if reply.ok == true then return reply.value, nil end
    if reply.ok == false then
        local fault = object(reply.error)
        local code = fault and type(fault.code) == "string" and fault.code or "UNAVAILABLE"
        return nil, {code = code, message = fault and tostring(fault.message or fault.code) or "Threads journal refused the operation"}
    end
    return nil, {code = "UNAVAILABLE", message = "Threads journal returned a malformed Reply"}
end

function M.invoke(method: string, request: unknown, executor: funcs.Executor?): (unknown?, string?)
    local value, fault = M.call(method, request, executor)
    if fault then
        if fault.code == "UNSUPPORTED" then return nil, "UNSUPPORTED: " .. fault.message end
        return nil, fault.message
    end
    return value, nil
end

function M.target(method: string): (string?, string?)
    local allowed = false
    for _, name in ipairs(M.METHODS) do if name == method then allowed = true; break end end
    if not allowed then return nil, "UNSUPPORTED: unknown Threads journal operation" end
    local targets, resolve_error = resolve()
    if not targets then return nil, resolve_error end
    return (targets)[method], nil
end

return M

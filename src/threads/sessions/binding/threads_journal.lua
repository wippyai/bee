-- MIT. Routes Sessions journal calls to work_store when permitted, or to bee.threads.binding.
local access = require("access")
local database = require("database")
local funcs = require("funcs")
local security = require("security")
local sql = require("sql")
local work_store = require("work_store")
local M = {}
M.CONTRACT = "bee.threads:journal"
M.TARGET_PREFIX = "bee.threads.binding:"
M.METHODS = {"session_create", "session_attach", "session_describe", "session_scan", "session_transition", "session_remove", "session_rename", "work_send", "work_describe", "work_await",
    "work_history", "turn_reserve", "turn_recover", "turn_pull", "turn_accept", "turn_observation", "work_settle", "work_uncertain", "work_cancel",
    "operation_lookup", "operation_describe"}

type Entry = {[string]: unknown}
type Fault = {code: string, message: string}
type StoreOp = (sql.DB, string, unknown) -> work_store.Result

local DIRECT: {[string]: StoreOp} = {
    session_create = work_store.session_create,
    session_attach = work_store.session_attach,
    session_describe = work_store.session_describe,
    session_scan = work_store.session_scan,
    session_transition = work_store.session_transition,
    session_remove = work_store.session_remove,
    session_rename = work_store.session_rename,
    work_send = work_store.work_send,
    work_describe = work_store.work_describe,
    work_await = work_store.work_await,
    work_history = work_store.work_history,
    turn_reserve = work_store.turn_reserve,
    turn_recover = work_store.turn_recover,
    turn_pull = work_store.turn_pull,
    turn_accept = work_store.turn_accept,
    turn_observation = work_store.turn_observation,
    work_settle = work_store.work_settle,
    work_uncertain = work_store.work_uncertain,
    work_cancel = work_store.work_cancel,
    operation_lookup = work_store.operation_lookup,
    operation_describe = work_store.operation_describe,
}

local function can_direct(method: string): boolean
    if not security.can("db.get", database.RESOURCE) or not security.can("system.read", "node") then return false end
    if method == "work_await" and not security.can("events.subscribe", "bee.threads/*") then return false end
    return true
end

local function call_direct(op: StoreOp, request: unknown): (unknown?, Fault?)
    local actor = access.actor()
    if not actor then return nil, {code = "DENIED", message = "caller is not authenticated"} end
    local db, open_error = database.open()
    if not db then return nil, {code = "UNAVAILABLE", message = open_error or "thread database unavailable"} end
    local result = op(db, actor, request)
    db:release()
    if result.ok then return result.value, nil end
    return nil, {code = result.code or "INTERNAL", message = result.message or "thread operation failed"}
end

-- call invokes one journal operation and returns its value, or the code and
-- message of its refusal.
function M.call(method: string, request: unknown, executor: funcs.Executor?): (unknown?, Fault?)
    local op = DIRECT[method]
    if not op then return nil, {code = "UNSUPPORTED", message = "unknown Threads journal operation"} end
    if not executor and can_direct(method) then return call_direct(op, request) end
    local raw, call_error = (executor or funcs.new()):call(M.TARGET_PREFIX .. method, request)
    if call_error then return nil, {code = "UNAVAILABLE", message = tostring(call_error)} end
    if type(raw) ~= "table" then return nil, {code = "UNAVAILABLE", message = "Threads journal returned a malformed Reply"} end
    local reply = raw :: Entry
    if reply.ok == true then return reply.value, nil end
    if reply.ok == false then
        local fault = type(reply.error) == "table" and reply.error :: Entry or nil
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
    if not DIRECT[method] then return nil, "UNSUPPORTED: unknown Threads journal operation" end
    return M.TARGET_PREFIX .. method, nil
end

return M

-- MIT. The Sessions request keeper: at start and on every session that ends
-- it withdraws the cross-bee questions whose asking session has ended.
local process = require("process")
local channel = require("channel")
local cdc = require("cdc")
local env = require("env")
local funcs = require("funcs")
local logger = require("logger")
local worker = require("worker")

local WITHDRAW = "bee.threads.sessions.binding:withdraw_stale"
local CHANGES = "bee:changes"

local function pass(unattributed: boolean)
    local raw, call_error = funcs.call(WITHDRAW, {unattributed = unattributed})
    local reply = type(raw) == "table" and raw or nil
    if call_error or not reply or reply.ok ~= true then
        local fault = reply and reply.error
        logger:warn("Stale cross-bee questions were not withdrawn", {cause = tostring(call_error or fault or "malformed reply")})
    end
end

-- ended says whether a committed session change is an end: the session closed
-- or stopped, or its record was removed.
local function ended(change: {[string]: unknown}): boolean
    if change.table ~= "bee_sessions" then return false end
    if change.op == "delete" then return true end
    local after = change.after
    return type(after) == "table" and (after.state == "closed" or after.state == "suspended")
end

local function main()
    if env.get("bee:role") == "client" then return worker.idle() end
    local lifecycle = assert(process.events())
    local stream = assert(cdc.stream(CHANGES, {tables = {"bee_sessions"}, ops = {"update", "delete"}}))
    local changes = assert(stream:channel())
    pass(true)
    while true do
        local selected = channel.select({lifecycle:case_receive(), changes:case_receive()})
        if not selected.ok then break end
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
        elseif type(selected.value) == "table" and ended(selected.value) then
            pass(false)
        end
    end
    stream:close()
    lifecycle:close()
end

return {main = main}

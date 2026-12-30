-- MIT. The background worker loop: optional wake name, a pass at start and per
-- wake, retry with doubling backoff, and one wake at a known due instant. Each
-- worker declares its service, actor and policies.
local process = require("process")
local channel = require("channel")
local time = require("time")
local cdc = require("cdc")
local demand = require("demand")
local seam = require("seam")
local M = {}
M.RETRY_FIRST_MS = 1000
M.RETRY_LAST_MS = 30000

-- false asks for a backoff retry.
type Pass = () -> boolean
type Options = {
    name: string?,
    wake: string?,
    -- Delay in ms until work falls due, by the storing clock, at least 1, or nil.
    due: (() -> integer?)?,
    pass: Pass,
    demand: boolean?,
    active: (() -> boolean)?,
    -- Tables whose committed rows are the work.
    changes: {string}?,
    -- Operations watched; default inserts and updates.
    change_ops: {string}?,
    -- Whether a watched commit calls for a pass; default every one does. Any
    -- commit lets the worker report that it has nothing left to do.
    calls: (({[string]: unknown}) -> boolean)?,
    -- Also pass on a monitored exit.
    exits: boolean?,
}

local function follow(tables: {string}, ops: {string}?)
    return assert(cdc.stream("bee:changes", {tables = tables, ops = ops or {"insert", "update"}}))
end
function M.run(options: Options)
    local lifecycle = assert(process.events())
    local wakes = options.wake and assert(process.listen(options.wake, {message = true})) or nil
    if options.name then
        local registered, register_error = process.registry.register(options.name)
        if not registered then error("register " .. options.name .. ": " .. tostring(register_error)) end
    end
    local demanded = options.demand and assert(process.listen(demand.WAKE, {message = true})) or nil
    if demanded and options.name then
        local _, cancelled = seam.hold("bee.process.worker.ready", {name = options.name}, lifecycle)
        if cancelled then return end
        demand.ready(options.name)
    end
    local due_wake: channel.Channel<any>? = nil
    local function arm()
        if not options.due then return end
        local delay = options.due()
        due_wake = nil
        if delay then
            -- A pass settles all due work, so remaining due work is a defect.
            if delay < 1 then error("worker " .. tostring(options.name) .. ": work is still due after its pass") end
            due_wake = seam.after("bee.process.worker.due", tostring(delay) .. "ms", {name = options.name})
        end
    end
    -- Subscribes before reading so no commit is missed.
    local tables = options.changes
    local stream = tables and follow(tables, options.change_ops) or nil
    local committed = stream and stream:channel() or nil
    local generation = 0
    local retry_ms = M.RETRY_FIRST_MS
    local function pass(): boolean
        if seam.call("bee.process.worker.pass", {name = options.name}) == true then return true end
        return options.pass()
    end
    local retrying = not pass()
    -- Armed once per failed pass, so an event that calls for no pass leaves it due.
    local retry_wake: channel.Channel<any>? = retrying and time.after(tostring(retry_ms) .. "ms") or nil
    arm()
    local function again()
        retrying = not pass()
        retry_ms = retrying and math.min(retry_ms * 2, M.RETRY_LAST_MS) or M.RETRY_FIRST_MS
        retry_wake = retrying and time.after(tostring(retry_ms) .. "ms") or nil
        arm()
    end
    while true do
        if demanded and options.name and generation > 0 and not retrying
            and (not options.active or not options.active()) then
            demand.quiet(options.name, generation)
        end
        local cases = {lifecycle:case_receive()}
        if wakes then cases[#cases + 1] = wakes:case_receive() end
        if demanded then cases[#cases + 1] = demanded:case_receive() end
        if committed then cases[#cases + 1] = committed:case_receive() end
        if due_wake then cases[#cases + 1] = due_wake:case_receive() end
        if retry_wake then cases[#cases + 1] = retry_wake:case_receive() end
        seam.call("bee.process.worker.idle", {name = options.name})
        local selected = channel.select(cases)
        if selected.channel == committed and (not selected.ok or type(selected.value) ~= "table") then
            -- An overflowed stream ends; the pass reads the tables.
            if stream then stream:close() end
            stream = tables and follow(tables, options.change_ops) or nil
            committed = stream and stream:channel() or nil
        elseif not selected.ok then break
        elseif selected.channel == committed and options.calls and not options.calls(selected.value :: {[string]: unknown}) then
            goto continue
        end
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
            if options.exits and selected.value.kind == process.event.EXIT then
                again()
            end
        else
            if selected.channel == demanded then
                local supervisor = process.registry.lookup(demand.SUPERVISOR, process.registry.LOCAL)
                local message = selected.value
                local value: unknown = message:payload():data()
                if not supervisor or tostring(message:from()) ~= tostring(supervisor)
                    or type(value) ~= "table" or type(value.generation) ~= "number" then goto continue end
                generation = math.floor(value.generation)
            end
            if selected.channel == due_wake then due_wake = nil end
            again()
        end
        ::continue::
    end
    if stream then stream:close() end
    if wakes then process.unlisten(wakes) end
end

function M.idle()
    local events = assert(process.events())
    while true do
        local selected = channel.select({events:case_receive()})
        if not selected.ok or selected.value.kind == process.event.CANCEL then return end
    end
end

return M

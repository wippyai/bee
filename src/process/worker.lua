-- MIT. The loop every background worker runs: it optionally holds a wake
-- name, runs one pass at start and on every wake, and retries a pass that
-- asked for it with doubling backoff, until the worker is cancelled. A worker
-- whose work becomes due at a known instant names it, and the loop wakes it
-- once at that instant. Each worker keeps its own declared service, actor and
-- policies.
local process = require("process")
local channel = require("channel")
local time = require("time")
local cdc = require("cdc")
local demand = require("demand")
local seam = require("seam")
local M = {}
M.RETRY_FIRST_MS = 1000
M.RETRY_LAST_MS = 30000

-- Pass runs the worker's work once; false asks for a retry with backoff.
type Pass = () -> boolean
type Options = {
    -- name is registered so wakes and owners can find the worker.
    name: string?,
    -- wake is the message topic that triggers a pass.
    wake: string?,
    -- due reads the delay in milliseconds after which stored work next
    -- becomes due, measured by the clock that stored it, or nil when none is;
    -- the loop arms one wake for it after each pass. The delay is at least
    -- one: a pass has settled all work that was due.
    due: (() -> integer?)?,
    pass: Pass,
    demand: boolean?,
    active: (() -> boolean)?,
    -- changes names the tables whose committed rows are the worker's work.
    changes: {string}?,
    -- change_ops limits them to these operations; without it inserted and
    -- updated rows are.
    change_ops: {string}?,
    -- exits runs a pass when a process the worker monitors exits.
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
            -- A pass settles everything due when it starts; work still due
            -- after it is a defect of the worker, not a reason to wake again.
            if delay < 1 then error("worker " .. tostring(options.name) .. ": work is still due after its pass") end
            due_wake = seam.after("bee.process.worker.due", tostring(delay) .. "ms", {name = options.name})
        end
    end
    -- Subscribed before the pass that reads the tables, so no commit falls
    -- between the two.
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
    arm()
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
        if retrying then cases[#cases + 1] = time.after(tostring(retry_ms) .. "ms"):case_receive() end
        local selected = channel.select(cases)
        if selected.channel == committed and (not selected.ok or type(selected.value) ~= "table") then
            -- A stream ends when a busy pass lets more commits pile up than it
            -- holds. The pass below reads what they left in the tables.
            if stream then stream:close() end
            stream = tables and follow(tables, options.change_ops) or nil
            committed = stream and stream:channel() or nil
        elseif not selected.ok then break end
        if selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then break end
            if options.exits and selected.value.kind == process.event.EXIT then
                retrying = not pass()
                retry_ms = retrying and math.min(retry_ms * 2, M.RETRY_LAST_MS) or M.RETRY_FIRST_MS
                arm()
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
            retrying = not pass()
            retry_ms = retrying and math.min(retry_ms * 2, M.RETRY_LAST_MS) or M.RETRY_FIRST_MS
            arm()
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

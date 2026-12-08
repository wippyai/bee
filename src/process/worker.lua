-- MIT. The loop every background worker runs: it optionally holds a wake
-- name, runs one pass at start and on every wake, and retries a pass that
-- asked for it with doubling backoff, until the worker is cancelled. A worker
-- whose work becomes due at a known instant names it, and the loop wakes it
-- once at that instant. Each worker keeps its own declared service, actor and
-- policies.
local process = require("process")
local channel = require("channel")
local time = require("time")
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
    -- due reads the next instant, in unix milliseconds, at which stored work
    -- becomes due, or nil when none is; the loop arms one wake for it after
    -- each pass.
    due: (() -> integer?)?,
    pass: Pass,
    demand: boolean?,
    active: (() -> boolean)?,
    dispatch: ((string, unknown) -> ())?,
    -- exits runs a pass when a process the worker monitors exits.
    exits: boolean?,
}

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
    local armed: integer? = nil
    local function arm()
        if not options.due then return end
        local at = options.due()
        if at == armed then return end
        armed = at
        due_wake = nil
        if at then
            local wait = math.max(1, at - math.floor(time.now():unix_nano() / 1000000))
            due_wake = seam.after("bee.process.worker.due", tostring(wait) .. "ms", {name = options.name})
        end
    end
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
        if due_wake then cases[#cases + 1] = due_wake:case_receive() end
        if retrying then cases[#cases + 1] = time.after(tostring(retry_ms) .. "ms"):case_receive() end
        local selected = channel.select(cases)
        if not selected.ok then break end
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
                if options.dispatch and type(value.requests) == "table" then
                    for _, request in ipairs(value.requests) do
                        if type(request.caller) == "string" then options.dispatch(request.caller, request.data) end
                    end
                    if #value.requests > 0 then goto continue end
                end
            end
            if selected.channel == due_wake then armed = nil; due_wake = nil end
            retrying = not pass()
            retry_ms = retrying and math.min(retry_ms * 2, M.RETRY_LAST_MS) or M.RETRY_FIRST_MS
            arm()
        end
        ::continue::
    end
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

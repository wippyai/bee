-- MIT. The runner of a managed window: the child has the terminal of the
-- process that opens it.
--
-- This is a library, because executor:terminal() consumes the terminal grant
-- of the calling process and no funcs.call boundary may lie between. The
-- caller keeps its own event loop and holds the window it gets.
local exec = require("exec")
local tty = require("tty")
local process = require("process")
local bounds = require("bounds")
local store = require("store")
local quote = require("quote")
local service = require("service")
local protocol = require("protocol")
local executors = require("executor")
local runs = require("run")
local reasons = require("reasons")

type Options = {width: integer, height: integer, term: string, expected_binding: string?, generation: integer?}
type Window = {
    send: (Window, tty.TTYEvent) -> (boolean, string?),
    done: (Window) -> exec.TerminalResultChannel,
    status: (Window) -> ("running" | "done", string?),
    close: (Window) -> (boolean, string?),
    finish: (Window, exec.TerminalResult?) -> (boolean, string?),
    acknowledge_exit: ((Window) -> (boolean, string?))?,
}

local M = {}
local MAX_WIDTH = 1000
local MAX_HEIGHT = 500

local function error_text(value: unknown): string?
    if value == nil then return nil end
    return tostring(value)
end

-- await says that this process is the window that will start the attempt.
-- Placement watches it from here on, so the attempt ends when the window goes
-- without starting it.
function M.await(attempt_id: string): string?
    local db, open_error = store.open()
    if not db then return open_error or "open placement store" end
    local waiting = store.transition(db, attempt_id, {change = "await", evidence = {kind = "start.awaited", detail = "a window is to start it"}})
    local row = waiting.ok and store.row(db, attempt_id) or nil
    if row then service.wake_supervision(db, attempt_id, row.placement_kind) end
    db:release()
    return not waiting.ok and (waiting.message or "name the window that starts the attempt") or nil
end

local function options(value: unknown): (Options?, string?)
    if type(value) ~= "table" then return nil, "window options must be an object" end
    local object = value
    for key in pairs(object) do
        if key ~= "width" and key ~= "height" and key ~= "term" and key ~= "expected_binding" and key ~= "generation" then
            return nil, "unknown window option " .. tostring(key)
        end
    end
    if type(object.width) ~= "number" or type(object.height) ~= "number" or type(object.term) ~= "string" then
        return nil, "window options require width, height and term"
    end
    local width_value: unknown = bounds.integer(object.width)
    local height_value: unknown = bounds.integer(object.height)
    if type(width_value) ~= "number" or type(height_value) ~= "number" then return nil, "window dimensions must be integers" end
    local width, height = math.floor(width_value), math.floor(height_value)
    local term = object.term
    if width < 1 or width > MAX_WIDTH or height < 1 or height > MAX_HEIGHT then return nil, "window dimensions are out of bounds" end
    if term == "" or #term > 64 or term:find("[%z%c]", 1) then return nil, "window term is invalid" end
    local expected_binding = bounds.id(object.expected_binding)
    if object.expected_binding ~= nil and not expected_binding then return nil, "expected_binding is invalid" end
    local generation = bounds.integer(object.generation)
    if object.generation ~= nil and (not generation or generation < 1) then return nil, "generation is invalid" end
    return {generation = generation, width = width, height = height, term = term, expected_binding = expected_binding}, nil
end

local function open_attempt(id: string, value: unknown, executor: executors.Executor): (Window?, string?)
    local chosen, option_error = options(value)
    if not chosen then return nil, option_error end
    local claimed, _, unclaimed = runs.claim(id, executor, "open_window", "managed window " .. process.pid())
    if not claimed then return nil, unclaimed or "the attempt cannot be opened" end
    local run: runs.Run = claimed
    if chosen.generation and (run.generation ~= chosen.generation or run.recipient ~= process.pid()) then
        return nil, runs.refuse(run, "window attachment generation is not admitted")
    end
    local key, unauthorized = service.authorize_materialization(run.attempt, assert(store.row(run.db, id)), run.spec, chosen.expected_binding)
    if unauthorized then return nil, runs.refuse(run, unauthorized.error and unauthorized.error.message or "launch authorization failed") end
    -- The handle exists only once executor:terminal() has returned. Until
    -- then supervision hears that the child is starting, and a stop is read
    -- from the committed row when the child is recorded.
    local terminal: exec.TerminalProcess? = nil
    local closing = false
    local finished = false
    local function close(): (boolean, string?)
        if closing or not terminal then return true, nil end
        local ok, close_error = terminal:close()
        if ok then
            closing = true
            local ready = run.ready
            if ready and ready.stop then ready.stop() end
        end
        return ok, error_text(close_error)
    end
    local controls = process.listen(protocol.TOPIC_CONTROL, {message = true})
    if not controls then return nil, runs.refuse(run, "window control listener unavailable") end
    coroutine.spawn(function()
        while not finished do
            local message, ok = controls:receive()
            if not ok or finished then return end
            local data = runs.control(run, message, function(): runs.Status
                local execution: protocol.Execution = not terminal and "starting" or terminal:status() == "done" and "exited" or closing and "stopping" or "running"
                return {execution = execution, eof_seen = 0, pending_outputs = 0, remembered_writes = 0, truncated = false}
            end)
            if data and data.command == "stop" then close() end
        end
    end)
    local function unlisten()
        finished = true
        process.unlisten(controls)
    end
    -- settle records the end of the child and cleans up after it.
    local function settle(result: exec.TerminalResult?, detail: string): (boolean, string?)
        local exit = result and result.exit
        detail = detail .. (exit and "; exit code " .. tostring(exit.code) or "; exit status unavailable") .. (exit and exit.signal and "; exit signal " .. tostring(exit.signal) or "")
        local ended = service.finish_child(run.db, id, {exit_source = "terminal", exit_code = exit and exit.code, exit_signal = exit and exit.signal}, detail, closing)
        if not ended.ok then return false, ended.message or "record terminal exit" end
        unlisten()
        runs.end_binding(run, "revoke", "terminal process completed")
        local unclean = runs.finish(run, true)
        return unclean == nil, unclean
    end
    local refused = runs.launch(run, chosen.expected_binding, key, true, function(ready: executors.Ready): runs.Opened
        local started, start_error = ready.runtime:terminal(quote.line(ready.argv), {work_dir = ready.options.work_dir, env = ready.options.env, mounts = ready.options.mounts,
            pty = {width = chosen.width, height = chosen.height, term = chosen.term}, process_group = ready.options.process_group})
        if not started then return {refused = reasons.recorded(id, "terminal_start", start_error)} end
        terminal = started
        run.close = function() started:close() end
        return {pid = (started:pid())}
    end)
    local started = terminal
    local running, unrecorded = nil, refused
    if not refused then running, unrecorded = runs.started(run, "managed PTY attached to the broker terminal grant") end
    if running == nil or not started then
        unlisten()
        return nil, runs.refuse(run, unrecorded or "start terminal")
    end
    if not running then
        close()
        local result = started:done():receive()
        local _, unsettled = settle(result, "terminal completed after a stop during startup")
        return nil, "window stopped during startup" .. (unsettled and "; " .. unsettled or "")
    end
    local ready = run.ready
    if ready and ready.release then ready.release() end
    service.wake_supervision(run.db, id, executor.kind)
    local settled = false
    return {
        send = function(_, event: tty.TTYEvent): (boolean, string?)
            local ok, send_error = started:send(event)
            return ok, error_text(send_error)
        end,
        done = function(_): exec.TerminalResultChannel
            return started:done()
        end,
        status = function(_): ("running" | "done", string?)
            local state: "running" | "done", status_error = started:status()
            return state, error_text(status_error)
        end,
        close = function(_): (boolean, string?)
            if closing then return true, nil end
            if executor.stop then
                local attempt = store.attempt(run.db, id)
                if not attempt then return false, "terminal attempt is unavailable" end
                local stopped, stop_error = executor.stop(attempt)
                if not stopped then return false, stop_error end
            end
            return close()
        end,
        finish = function(_, result: exec.TerminalResult?): (boolean, string?)
            if settled then return true, nil end
            if started:status() ~= "done" then return false, "terminal is still running" end
            settled = true
            local ok, problem = settle(result, "terminal process completed")
            if not finished then settled = false end
            return ok, problem
        end,
        acknowledge_exit = function(_): (boolean, string?)
            if executor.kind == "docker" then return true, nil end
            local acknowledged = service.acknowledge_window_exit(id)
            return acknowledged.ok, acknowledged.error and acknowledged.error.message or nil
        end,
    }, nil
end

-- guarded is the window whose methods raise only what is recorded.
local function guarded(id: string, window: Window): Window
    return {
        send = function(_, event: tty.TTYEvent): (boolean, string?)
            local ok, problem = false, nil
            reasons.contained(id, function() ok, problem = window:send(event) end)
            return ok, problem
        end,
        done = function(_): exec.TerminalResultChannel
            return window:done()
        end,
        status = function(_): ("running" | "done", string?)
            local state: "running" | "done", problem = "done", nil
            reasons.contained(id, function() state, problem = window:status() end)
            return state, problem
        end,
        close = function(_): (boolean, string?)
            local ok, problem = false, nil
            reasons.contained(id, function() ok, problem = window:close() end)
            return ok, problem
        end,
        finish = function(_, result: exec.TerminalResult?): (boolean, string?)
            local ok, problem = false, nil
            reasons.contained(id, function() ok, problem = window:finish(result) end)
            return ok, problem
        end,
        acknowledge_exit = function(_): (boolean, string?)
            local acknowledge = window.acknowledge_exit
            if not acknowledge then return true, nil end
            local ok, problem = false, nil
            reasons.contained(id, function() ok, problem = acknowledge(window) end)
            return ok, problem
        end,
    }
end

-- open_local claims the attempt for the calling process and starts its child
-- in that process's terminal.
function M.open_local(attempt_id: string, value: unknown, executor: executors.Executor): (Window?, string?)
    local id = bounds.id(attempt_id)
    if not id then return nil, "attempt_id is invalid" end
    local window: Window? = nil
    local refused: string? = nil
    reasons.contained(id, function() window, refused = open_attempt(id, value, executor) end)
    return window and guarded(id, window), refused
end

function M.open(attempt_id: string, value: unknown): (Window?, string?)
    return M.open_local(attempt_id, value, executors)
end

return M

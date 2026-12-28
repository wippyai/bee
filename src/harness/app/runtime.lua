-- MIT. Shared managed-window lifecycle for component-owned process entries.
--
-- The process entry supplies a constructor returning a process-local window. The broker grants
-- the terminal to that caller, so executor:terminal() runs in the actual app actor.
-- The window is its agent's carrier: it claims the attempt, commits the hooks the agent
-- reports and settles the attempt when the window ends.
local tty = require("tty")
local logger = require("logger")
local exec = require("exec")
local process = require("process")
local channel = require("channel")
local json = require("json")
local time = require("time")
local uuid = require("uuid")
local events = require("events")
local bounds = require("bounds")
local client = require("client")
local confirmation = require("confirmation")
local admission = require("admission")
local part_request = require("part_request")
local resolution = require("resolution")
local transport = require("transport")
local machine = require("machine")
local part_output = require("part_output")
local part_placement = require("part_placement")
local part_launch = require("part_launch")
local part_gateway = require("part_gateway")
local carrier_records = require("carrier_records")
local placement_window = require("placement_window")
local direct_launch = require("direct")
local recovery = require("recovery")
local terminal_view = require("terminal_view")
local launch_screen = require("launch_screen")
local restore_view = require("restore_view")
local window_end = require("window_end")
local agents = require("agents")
local sessions = require("sessions")
local text = require("text")
local gateway_hooks = require("gateway_hooks")
local appearance = require("appearance")
local frame_ui = require("frame")
local waiting = require("waiting")
local placement_decode = require("placement_decode")
local diagnostics = require("diagnostics")
local utf8_text = require("utf8_text")

local CLEAR = "bee.placement.native.binding:clear"
local START = "bee.session.window.start"
local RETRY = "bee.session.window.retry"
type Object = {[string]: unknown}
type Started = direct_launch.Started
type Screen = launch_screen.Screen
type Window = {
    send: (Window, tty.TTYEvent) -> (boolean, string?),
    done: (Window) -> exec.TerminalResultChannel,
    status: (Window) -> ("running" | "done", string?),
    close: (Window) -> (boolean, string?),
    finish: (Window, exec.TerminalResult?) -> (boolean, string?),
    acknowledge_exit: ((Window) -> (boolean, string?))?,
}
type Open = (string, unknown) -> (Window?, string?)

-- The open session of the workspace whose thread a saved window continues.
local function owning_session(workspace: string, thread_id: string): (string?, string?)
    local rows, list_error = agents.directory(sessions.client(), workspace, false)
    if not rows then return nil, list_error end
    for _, row in ipairs(rows) do
        if row.thread_ref == thread_id then return row.session, nil end
    end
    return nil, nil
end

-- exit_report states how the window process ended, from the runtime's
-- terminal result: its exit code, signal and process or terminal error.
local function exit_report(result: exec.TerminalResult?): string
    local parts: {string} = {}
    local exit = result and result.exit
    if exit then
        parts[#parts + 1] = "exit code " .. tostring(exit.code)
        if exit.signal then parts[#parts + 1] = "signal " .. tostring(exit.signal) end
        if exit.error then parts[#parts + 1] = "process error: " .. tostring(exit.error) end
    else
        parts[#parts + 1] = "exit status unavailable"
    end
    local terminal_error = result and result.terminal_error
    if terminal_error then parts[#parts + 1] = "terminal error: " .. tostring(terminal_error) end
    return table.concat(parts, ", ")
end

-- image_progress is what the image owner says about the image being prepared.
local function image_progress(message: process.Message): string?
    local data = placement_decode.preparation_progress(message:payload():data())
    if not data or tostring(message:from()) ~= tostring(process.registry.lookup("bee.placement.docker/image")) then return nil end
    return data.detail
end

-- Watch is the session owner a retained window runs under: it hears how the
-- start fared and asks for another one.
type Watch = {owner: string, retries: channel.Channel<process.Message>}
-- Ending is the start a window makes: its attempt, and who watches it.
type Ending = {attempt_id: string, watch: Watch?}

local function tell(watch: Watch?, message: Object)
    if not watch then return end
    local sent, send_error = process.send(watch.owner, START, message)
    if not sent then logger:error("The session owner did not hear of the start", {cause = tostring(send_error)}) end
end

-- report keeps why an agent did not start for the person, and tells the
-- session's owner, which fails what waits for that agent. kept: placement
-- already keeps the cause.
local function report(ending: Ending, status: string, kept: boolean?)
    logger:warn("Agent terminal did not start", {reason = status})
    if not kept and not diagnostics.keep({kind = "attempt", id = ending.attempt_id, stage = "start", label = "Agent launch failed",
        reason = "the agent did not start", cause = status}) then
        logger:error("Why an agent did not start was not kept", {attempt_id = ending.attempt_id})
    end
    tell(ending.watch, {attempt_id = ending.attempt_id, failure = utf8_text.cut(status, 4096)})
end

-- failed shows why no agent runs here. What the attempt still needs is done
-- meanwhile; the person need not wait for it. It answers true when the
-- session's owner asks for another start.
local function failed(screen: Screen, ending: Ending, status: string, settle: (() -> string)?, kept: boolean?): boolean
    report(ending, status, kept)
    local waits: {launch_screen.Wait} = {}
    local pending, asked = settle ~= nil, false
    local watch = ending.watch
    if watch then
        waits[1] = {channel = watch.retries, take = function(_: unknown): string?
            asked = true
            return not pending and "retry" or nil
        end}
    end
    if settle then
        local settled = channel.new(1)
        coroutine.spawn(function() settled:send(settle()) end)
        status = status .. " · settlement pending; closing leaves its result unconfirmed"
        waits[#waits + 1] = {channel = settled, take = function(message: unknown): string?
            status, pending = tostring(message), false
            return asked and "retry" or nil
        end}
    end
    launch_screen.hold(screen, function(width: integer, height: integer, preferences: appearance.Preferences): frame_ui.View
        return restore_view.failed(width, height, preferences, status, pending and "Cleanup pending; Esc closes without waiting" or "Esc or Ctrl+Q closes")
    end, waits)
    return asked and not pending
end

-- Answer is what a start came to. stuck: what an earlier agent left could not
-- be ended.
type Answer = {started: Started?, refused: resolution.Reply?, stuck: boolean}
-- withdraw is the one rule for a window closed while a start is under way: it
-- waits for that start's answer and ends the attempt it made, so nothing keeps
-- running or holds the session behind a window that is gone.
local function withdraw(io: machine.IO, completed: channel.Channel<Answer>)
    local late = completed:receive()
    local started = late and late.started
    if not started then return end
    if started.carrier then process.cancel(started.carrier, "window closed"); return end
    local spec, unread = machine.load(io, started.attempt_id)
    local stopped, unstopped = nil, unread
    if spec then stopped, unstopped = part_placement.stop(io, spec) end
    if not stopped then logger:warn("Agent of a closed window not withdrawn", {attempt_id = started.attempt_id, cause = unstopped}) end
end

-- progress_wait shows on the current screen how a container image is prepared.
local function progress_wait(show: (string) -> ()): launch_screen.Wait
    return {channel = assert(process.listen("bee.placement.image_progress", {message = true})), take = function(message: process.Message): string?
        local detail = image_progress(message)
        if detail then show(detail) end
        return nil
    end}
end

-- start starts a new agent and answers with its attempt, or shows why there is
-- none. A window closed meanwhile ends what the start made.
local function start(screen: Screen, io: machine.IO, request: part_request.Request, ending: Ending): Started?
    local status = "Preparing the Agent launch…"
    local progress = progress_wait(function(detail: string) status = detail end)
    request.progress_recipient = tostring(process.pid())
    local completed: channel.Channel<Answer> = channel.new(1)
    coroutine.spawn(function()
        local started, refused = direct_launch.start(request)
        completed:send({started = started, refused = refused, stuck = false})
    end)
    local answer: Answer? = nil
    launch_screen.hold(screen, function(width: integer, height: integer, preferences: appearance.Preferences): frame_ui.View
        return restore_view.draw(width, height, preferences, status, "Starting Agent", "Esc or Ctrl+Q closes")
    end, {progress, {channel = completed, take = function(value: Answer): string? answer = value; return "answered" end}})
    process.unlisten(progress.channel)
    if not answer then withdraw(io, completed); return nil end
    if answer.started then return answer.started end
    local fault = answer.refused and answer.refused.error
    if not failed(screen, ending, "Managed window admission: " .. (fault and fault.code .. ": " .. fault.message or "launch admission did not return a result")) then return nil end
    tell(ending.watch, {retrying = true})
    return start(screen, io, request, ending)
end

-- restore starts the agent that continues a saved window. Its earlier agent may
-- hold the session, and the person can answer for it: that it is gone, or that
-- what it left may end or stay. A window closed meanwhile ends what the
-- restore made.
local function restore(screen: Screen, io: machine.IO, request: part_request.Request, saved: recovery.Saved, ending: Ending): Started?
    local status = "Restoring Agent…"
    local progress = progress_wait(function(detail: string) status = detail end)
    request.progress_recipient = tostring(process.pid())
    local completed: channel.Channel<Answer> = channel.new(1)
    local pending = false
    local function attempt(answered: restore_view.Held?)
        pending = true
        coroutine.spawn(function()
            local answer: Answer = {started = nil, refused = nil, stuck = false}
            local ok, unexpected = pcall(function()
                if answered then
                    local gone, clear_error = part_output.ask(io, CLEAR, {attempt_id = saved.previous_attempt_id, leave = answered == "stuck"})
                    if not gone then
                        answer.refused, answer.stuck = resolution.fail("CONFLICT", tostring(clear_error)), answered == "leftovers"
                        return
                    end
                end
                local reason = resolution.resumable(saved.definition_ref, request.workspace_id, saved.saved_profile_id)
                if reason then answer.refused = resolution.fail("DENIED", reason)
                else answer.started, answer.refused = direct_launch.start(request) end
            end)
            if not ok then answer.refused = resolution.fail("UNAVAILABLE", tostring(unexpected)) end
            completed:send(answer)
        end)
    end
    attempt(nil)
    local started: Started? = nil
    local refused: string? = nil
    local held: restore_view.Held? = nil
    local waits: {launch_screen.Wait} = {progress, {channel = completed, take = function(answer: Answer): string?
        pending, started = false, answer.started
        if started then return "answered" end
        -- A person reads why the restore was refused; its code stays in the log.
        local fault = answer.refused and answer.refused.error
        local code = fault and fault.code
        refused = fault and fault.message or "launch admission did not return a result"
        held = code == admission.HELD and "agent" or code == admission.LEFTOVERS and "leftovers" or answer.stuck and "stuck" or nil
        logger:warn("Agent terminal cannot resume", {reason = refused, code = code, definition = request.definition_ref})
        -- What the person can answer for keeps the messages waiting.
        if not held then report(ending, "Recovery admission refused: " .. tostring(refused)) end
        return nil
    end}}
    local watch = ending.watch
    if watch then
        waits[#waits + 1] = {channel = watch.retries, take = function(_: unknown): string?
            tell(watch, {retrying = true})
            if refused and not held then
                refused = nil
                attempt(nil)
            end
            return nil
        end}
    end
    launch_screen.hold(screen, function(width: integer, height: integer, preferences: appearance.Preferences): frame_ui.View
        if refused then return restore_view.refused(width, height, preferences, refused, held) end
        return restore_view.draw(width, height, preferences, status)
    end, waits, function(key: string): string?
        if held and key == "c" then
            local answered = held
            refused, held = nil, nil
            attempt(answered)
        end
        return nil
    end)
    process.unlisten(progress.channel)
    if pending then withdraw(io, completed) end
    return started
end

-- login asks the person to sign in at the provider before its agent starts.
local function login(screen: Screen, notice: {code: "LOGIN_REQUIRED", provider: string, command: string}): boolean
    local launch = screen.launch
    local review = confirmation.new({workspace_id = launch.workspace_id, origin = {app_id = launch.definition_id, instance_id = launch.instance_id, attempt_id = launch.execution_id}})
    local target = {instance_id = launch.instance_id, definition_id = launch.definition_id, provider = notice.provider}
    local opened, err = confirmation.open(review, "login.acknowledge", target, "inline", "Login complete?", "Continue after signing in with " .. notice.provider)
    if not opened then error(err) end
    client.title(launch, notice.provider .. " · Login needed")
    local ended = launch_screen.hold(screen, function(width: integer, height: integer, preferences: appearance.Preferences): frame_ui.View
        return restore_view.login(width, height, preferences, notice)
    end, {}, function(key: string): string?
        if key ~= "enter" then return nil end
        local accepted, accept_error = confirmation.accept(review, target, "enter")
        if not accepted then error(accept_error) end
        return "accepted"
    end)
    if ended ~= "accepted" then confirmation.cancel(review) end
    return ended == "accepted"
end

-- batch shows a batch agent's window: how its carrier fares, until it is
-- closed.
local function batch(screen: Screen, carrier: string)
    assert(process.monitor(carrier))
    local status, completed = "Running batch…", false
    launch_screen.hold(screen, function(width: integer, height: integer, preferences: appearance.Preferences): frame_ui.View
        return restore_view.draw(width, height, preferences, status, "Batch Agent", "Esc or Ctrl+Q closes")
    end, {{channel = screen.lifecycle, take = function(event: process.Event): string?
        if event.kind == process.event.EXIT and tostring(event.from) == carrier then
            completed = true
            status = event.result and event.result.error and "Batch failed: " .. tostring(event.result.error) or "Batch completed"
        end
        return nil
    end}})
    if not completed then assert(process.cancel(carrier, "batch window closed")) end
    process.unmonitor(carrier)
end

-- requested reads what the window is asked to run: its owner's request, or
-- the definition the application was opened with.
local function requested(launch: client.Launch, supplied: part_request.Request?): part_request.Request?
    if supplied then return supplied end
    local arguments = launch.arguments
    local definition = arguments[1]
    if not definition or definition:sub(1, 1) == "{" then return nil end
    local brief, overrides = arguments[2] or "", nil
    if #arguments > 2 then
        local names: {[string]: string} = {["--resume"] = "resume_ref", ["--account"] = "account"}
        local chosen: Object = {}
        for index = 2, #arguments, 2 do
            local name = names[arguments[index]]
            if not name or chosen[name] ~= nil or not arguments[index + 1] then return nil end
            chosen[name] = arguments[index + 1]
        end
        brief, overrides = "", chosen :: part_request.Overrides
    end
    return {request_id = assert(uuid.v7()), definition_ref = definition, workspace_id = launch.workspace_id, thread_id = launch.thread_id, brief = brief, overrides = overrides,
        origin_view = {view_id = launch.view_id, instance_id = launch.instance_id}}
end

-- run is the window from its first screen to its agent's end. Request data
-- cannot supply executable callbacks or choose a constructor outside the
-- host-admitted placement plan.
local function run(screen: Screen, checkpoint_results: channel.Channel<process.Message>, constructors: {[string]: Open}, retained: boolean, session_operation_key: string?, supplied: part_request.Request?,
    watch: Watch?): window_end.Result?
    local launch, input, lifecycle, closes = screen.launch, screen.input, screen.lifecycle, screen.closes
    if launch.resume_schema ~= recovery.SCHEMA then error("Managed window resume schema is unsupported") end
    local io = transport.io()
    local ending: Ending = {attempt_id = admission.identities(launch.instance_id).attempt_id, watch = watch}
    local saved: recovery.Saved? = nil
    local request: part_request.Request?
    if launch.resume_state ~= "" and not supplied then
        local decoded, decode_error = json.decode(launch.resume_state)
        local restored, restore_error = recovery.decode(decoded)
        if not restored then error("Managed window restore: " .. tostring(restore_error or decode_error)) end
        saved = restored
        -- A session has one owner, which restores it once for every viewer. A
        -- desktop window holding a session's checkpoint shows the session
        -- through that owner instead of admitting a second continuation.
        if not retained then
            local session, view_error = owning_session(launch.workspace_id, restored.thread_id)
            local closing = false
            if session then
                client.ready(launch, {negotiate_close = true})
                screen.ready = true
                closing, view_error = terminal_view.run(launch, session, input, lifecycle, closes)
            end
            if view_error and not closing then failed(screen, ending, "Managed window restore: " .. view_error) end
            if session or view_error then return nil end
        end
        -- The continuation identity stays the checkpoint's; the plan is the one a
        -- new session of this definition and saved profile starts under today.
        request = {request_id = assert(uuid.v7()), definition_ref = restored.definition_ref, workspace_id = launch.workspace_id,
            brief = "", mode = "window", saved_profile_id = restored.saved_profile_id, overrides = restored.overrides,
            continuation = {origin_request_id = restored.origin_request_id, previous_attempt_id = restored.previous_attempt_id, thread_id = restored.thread_id},
            origin_view = {view_id = launch.view_id, instance_id = launch.instance_id}, session_key = session_operation_key}
    else
        if supplied then assert(retained and supplied.request_id == launch.instance_id and supplied.workspace_id == launch.workspace_id, "Invalid retained admission") end
        request = requested(launch, supplied)
    end
    if not request then failed(screen, ending, "Invalid managed window launch"); return nil end
    ending.attempt_id = admission.identities(request.request_id).attempt_id
    local started: Started? = nil
    if saved then started = restore(screen, io, request, saved, ending) else started = start(screen, io, request, ending) end
    if not started then return nil end
    ending.attempt_id = started.attempt_id
    local spec, spec_error = machine.load(io, started.attempt_id)
    if not spec then failed(screen, ending, "Managed window attempt: " .. tostring(spec_error)); return nil end
    if spec.mode == "batch" then
        if started.carrier then batch(screen, started.carrier) else failed(screen, ending, "Batch launch: no carrier runs it") end
        return nil
    end
    local open = constructors[spec.placement_binding.binding_id]
    local unfit = (spec.mode ~= "window" or spec.protocol ~= "pty") and "Managed window requires a PTY window profile"
        or not open and "window component does not support the selected placement binding" or nil
    if unfit then
        part_placement.stop(io, spec)
        failed(screen, ending, unfit)
        return nil
    end

    -- Each step of a start is recorded with its duration.
    local steps: {Object} = {}
    local step_name, step_started = "", 0
    local function step_done()
        if step_name == "" then return end
        steps[#steps + 1] = carrier_records.control("bee.carrier.startup", "startup:" .. launch.instance_id .. ":" .. tostring(#steps + 1),
            {phase = step_name, started_ms = step_started, ended_ms = io.now_ms()})
        step_name = ""
    end
    local function step(name: string)
        step_done()
        step_name, step_started = name, io.now_ms()
        launch_screen.paint(screen, name .. "…", "Starting Agent")
    end
    local unwatched = placement_window.await(spec.attempt_id)
    if unwatched then logger:warn("Attempt not watched for this window", {attempt_id = spec.attempt_id, cause = unwatched}) end
    step("Preparing process")
    local claimed, unclaimed = part_launch.claim(io, spec)
    if not claimed then failed(screen, ending, "Managed window preparation: " .. tostring(unclaimed)); return nil end
    local session: machine.Session = claimed
    local function abandon(reason: string, kept: boolean?): nil
        failed(screen, ending, reason, function(): string return part_launch.abandon(io, session, reason) end, kept)
        return nil
    end
    local unbound = part_launch.bind(io, session, steps)
    if unbound then return abandon("Managed window preparation: " .. unbound) end
    if spec.notice then
        step("Waiting for login-screen confirmation")
        if not login(screen, spec.notice) then
            part_launch.abandon(io, session, "the login notice was closed before the provider started")
            return nil
        end
    end
    step("Starting process")
    local width, height = tty.screen_size()
    local terminal, terminal_error = open(spec.attempt_id, {width = width, height = height, term = "xterm-256color",
        expected_binding = session.checkpoint.gateway_binding, generation = session.epoch})
    if not terminal then return abandon("managed window did not open: " .. tostring(terminal_error), true) end

    -- Hooks are taken from the gateway while the terminal is used: one drain
    -- at a time, again when the gateway signalled another meanwhile.
    type Drained = {complete: boolean, problem: string?, retry: boolean}
    local drained = channel.new(1)
    local draining, again, refused = false, false, false
    local retry: channel.Channel<time.Time>? = nil
    local function drain()
        again = draining
        if draining or refused then return end
        draining, retry = true, nil
        coroutine.spawn(function()
            local complete, problem, passes = part_gateway.drain_hooks(io, session)
            drained:send({complete = complete, problem = problem, retry = passes})
        end)
    end
    -- last_hooks collects what the ended agent still reported. The session has
    -- one writer at a time: a drain under way ends first, then this process
    -- collects, and only what it returns to writes the session again.
    local function last_hooks(limit_ms: integer?): boolean
        if draining then drained:receive(); draining = false end
        local complete = part_gateway.last_hooks(io, session, limit_ms)
        return complete
    end
    local started_error = part_launch.ran(io, session)
    if not started_error then
        step_done()
        local recorded, commit_error = part_output.commit(io, session, steps)
        if not recorded then started_error = commit_error or "commit" end
    end
    if started_error then
        terminal:close()
        local result = terminal:done():receive()
        last_hooks()
        terminal:finish(result)
        return abandon("native window started but its start was not recorded: " .. started_error)
    end

    local encoded, checkpoint_error = recovery.encode({overrides = request.overrides, definition_ref = request.definition_ref, saved_profile_id = request.saved_profile_id,
        origin_request_id = saved and saved.origin_request_id or request.request_id, previous_attempt_id = spec.attempt_id, thread_id = spec.thread_id})
    local checkpoint_id: string? = nil
    if encoded and not retained then checkpoint_id, checkpoint_error = client.checkpoint(launch, encoded) end
    local checkpoint_deadline = checkpoint_id and time.after("6s") or nil
    local published_title: string? = nil
    local function publish_title()
        local suffix = spec.notice and " · Login needed" or ""
        if session.activity then suffix = suffix .. " · " .. session.activity end
        if checkpoint_error then suffix = suffix .. " · Save unconfirmed" end
        local title = text.bound(agents.label(spec.driver_id, spec.title), 77 - #suffix) .. suffix
        if title ~= published_title and client.title(launch, title) then published_title = title end
    end
    publish_title()

    local review_events = not retained and assert(events.subscribe("bee.attention")) or nil
    local reviews = review_events and review_events:channel()
    local review_key = ""
    local function publish_review()
        if retained then return end
        local review, err = waiting.read(spec.thread_id)
        if err then logger:warn("Waiting request lookup failed", {error = err}); return end
        local key = review and (review.approval_id .. review.title) or ""
        if key ~= review_key then
            local sent, send_error = client.review(launch, review)
            if not sent then error(send_error) end
            review_key = key
        end
    end
    publish_review()
    local done = terminal:done()
    local terminal_result: exec.TerminalResult? = nil
    local closing, cancelled = false, false
    -- Hooks queued before the subscription are taken by the first drain; each
    -- later one wakes this window as the gateway queues it.
    local signals = part_gateway.takes_hooks(session) and assert(events.subscribe(gateway_hooks.signal(assert(session.checkpoint.gateway_binding)), gateway_hooks.QUEUED)) or nil
    local queued = signals and signals:channel()
    if queued then drain() end
    while true do
        local cases = {input:case_receive(), lifecycle:case_receive(), closes:case_receive(), done:case_receive(), checkpoint_results:case_receive(), drained:case_receive()}
        if queued then cases[#cases + 1] = queued:case_receive() end
        if reviews then cases[#cases + 1] = reviews:case_receive() end
        if checkpoint_deadline then cases[#cases + 1] = checkpoint_deadline:case_receive() end
        if retry then cases[#cases + 1] = retry:case_receive() end
        local selected = channel.select(cases)
        if checkpoint_deadline and selected.channel == checkpoint_deadline then
            checkpoint_id, checkpoint_deadline, checkpoint_error = nil, nil, "application checkpoint acknowledgement timed out"
            publish_title()
        elseif selected.channel == drained then
            local outcome: Drained = selected.value
            draining = false
            if not outcome.complete then
                logger:warn("Agent hooks not collected", {attempt_id = spec.attempt_id, cause = outcome.problem or "the gateway no longer answers for them"})
                if outcome.retry then retry = time.after(tostring(part_gateway.RETRY_MS) .. "ms") else refused = true end
            end
            publish_title()
            if again and not retry then drain() end
        elseif retry and selected.channel == retry then
            drain()
        elseif queued and selected.channel == queued then
            if selected.ok then drain() else queued = nil end
        elseif reviews and selected.channel == reviews then
            if not selected.ok then reviews = nil
            elseif waiting.concerns(selected.value, spec.thread_id) then publish_review() end
        elseif selected.channel == done then
            if selected.ok then terminal_result = selected.value end
            break
        elseif not selected.ok then
            break
        elseif selected.channel == checkpoint_results then
            local acknowledged, result_error = false, nil
            if checkpoint_id then
                acknowledged, result_error = recovery.acknowledged(launch, tostring(selected.value:from()), selected.value:payload():data(), checkpoint_id)
            end
            if acknowledged or result_error then
                checkpoint_id, checkpoint_deadline, checkpoint_error = nil, nil, result_error
                publish_title()
            end
        elseif selected.channel == lifecycle then
            if selected.value.kind == process.event.CANCEL then
                closing, cancelled = true, true
                break
            end
        elseif selected.channel == closes then
            local close = client.close_request(launch, tostring(selected.value:from()), selected.value:payload():data())
            if close then
                closing = true
                terminal:close()
                client.close_reply(launch, close.request_id, {action = "accept"})
                break
            end
        elseif selected.channel == input then
            -- An untrusted channel value is not terminal input.
            local event = frame_ui.decode(selected.value)
            if event and event.type == "close" then
                closing = true
                break
            elseif event and event.type ~= "start" and not terminal:send(event) then break end
        end
    end
    if review_events then review_events:close(); client.review(launch, nil) end
    if signals then signals:close() end
    terminal:close()
    if not terminal_result then terminal_result = done:receive() end
    -- A cancelled process is ended soon, whether it is done or not.
    local complete = last_hooks(cancelled and 1000 or nil)
    local finished, finish_error = terminal:finish(terminal_result)
    if not finished then error("Managed window finish: " .. tostring(finish_error)) end
    -- A PTY only says the native UI completed. It never proves an agent turn
    -- succeeded, so completion becomes an explicit uncertain receipt. An
    -- explicit close is the one case that truthfully records cancellation.
    local outcome: "cancelled" | "uncertain" = closing and complete and "cancelled" or "uncertain"
    local reason = not complete and "the managed native window ended with unresolved hook delivery"
        or closing and "the managed native window was closed" or "the managed native window completed without a logical turn result"
    local fault = {code = outcome == "cancelled" and "native_window_closed" or "native_window_unobserved", message = reason .. " (" .. exit_report(terminal_result) .. ")", retryable = false}
    if not retained then
        local settle_error = part_launch.settle(io, session, outcome, fault)
        if settle_error then error("Managed window receipt: " .. settle_error) end
    end
    local detach_error: string? = nil
    if started.session_ref then
        local raw, call_error = io.call("bee.threads.sessions.binding:detach", {session = started.session_ref,
            attempt_id = spec.attempt_id, operation_key = "window-detach:" .. spec.attempt_id})
        local detached = bounds.object(raw)
        if not detached or detached.ok ~= true then
            local refused = detached and bounds.object(detached.error)
            detach_error = call_error or refused and tostring(refused.code) .. ": " .. tostring(refused.message) or "Sessions did not answer"
            if not retained then error("Managed Session detach: " .. detach_error) end
        end
        local acknowledge_exit = terminal.acknowledge_exit
        if not detach_error and acknowledge_exit then
            local acknowledged, acknowledgement_error = acknowledge_exit(terminal)
            if not acknowledged then logger:warn("Session exit acknowledgement deferred", {error = acknowledgement_error}) end
        end
    end
    -- A retained window's session owner holds its screen: it commits this
    -- receipt with the last screen lines when it observes this process end,
    -- then raises a refused detach.
    if not retained then return nil end
    if detach_error then fault.message = fault.message .. "; session detach refused: " .. detach_error end
    return window_end.result(part_launch.receipt(session, outcome, fault), detach_error)
end

local function main(value: unknown, constructors: {[string]: Open}, retained: boolean?, session_operation_key: string?, supplied: part_request.Request?): window_end.Result?
    local launch = client.launch(value)
    if not launch then error("Invalid application launch") end
    local input = assert(tty.events())
    local lifecycle = assert(process.events())
    local closes = assert(process.listen("bee.app.close", {message = true}))
    local checkpoint_results = assert(process.listen("bee.app.checkpoint_result", {message = true}))
    local retries = retained == true and assert(process.listen(RETRY, {message = true})) or nil
    local watch: Watch? = retries and {owner = launch.broker_pid, retries = retries} or nil
    assert(tty.start())
    local ok, result = pcall(run, launch_screen.new(launch, input, lifecycle, closes), checkpoint_results, constructors, retained == true, session_operation_key, supplied, watch)
    tty.stop()
    if retries then process.unlisten(retries) end
    process.unlisten(closes)
    process.unlisten(checkpoint_results)
    if not ok then error(result, 0) end
    return result
end

return {main = main}

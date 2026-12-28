-- MIT. The runner of an attempt whose child has pipes: one process per
-- attempt that owns the executor handle, pumps bounded output to the bound
-- recipient, accepts acknowledged input, signals on request, and records the
-- exit it observed.
local process = require("process")
local channel = require("channel")
local time = require("time")
local exec = require("exec")
local store = require("store")
local resources = require("resources")
local protocol = require("protocol")
local quote = require("quote")
local materialization = require("materialization")
local output_buffer = require("output_buffer")
local service = require("service")
local executors = require("executor")
local runs = require("run")
local bounds = require("bounds")
local seam = require("seam")
local reasons = require("reasons")
type Stream = "stdout" | "stderr"
type Chunk = {stream: Stream, data: string?, eof: boolean}
type Pending = {sequence: integer, stream: Stream, data: string?, eof: boolean, bytes: integer, truncated: boolean?}
-- adopt places this runner under the runner service, which cancels it when
-- the node stops, before the attempt is claimed.
local function adopt(events: channel.Channel<process.Event>, attempt_id: string): string?
    local owner = process.registry.lookup(resources.RUNNERS, process.registry.LOCAL)
    if not owner or not process.monitor(owner) then return "the runner service is not running" end
    local adopted = assert(process.listen(resources.RUNNERS_ADOPTED, {message = true}))
    local refusal: string? = nil
    if not process.send(owner, resources.RUNNERS_ADOPT, {attempt_id = attempt_id}) then refusal = "the runner service is not running" end
    while not refusal do
        local selected = channel.select({adopted:case_receive(), events:case_receive()})
        if not selected.ok then refusal = "runner adoption was interrupted"
        elseif selected.channel == adopted then
            local message = selected.value
            if tostring(message:from()) == tostring(owner) then
                local value = bounds.object(message:payload():data())
                if value and value.adopted == true then break end
                refusal = "the runner service is stopping"
            end
        else
            local event = selected.value
            if event.kind == process.event.CANCEL then refusal = "runner adoption was cancelled"
            elseif tostring(event.from) == tostring(owner) then refusal = "the runner service stopped" end
        end
    end
    process.unlisten(adopted)
    process.unmonitor(owner)
    return refusal
end
-- supervise takes a claimed attempt to its end.
local function supervise(run: runs.Run, events: channel.Channel<process.Event>, controls: channel.Channel<process.Message>, executor: executors.Executor,
    starter: string, reply_topic: string, expected_binding: string?, materialization_key: string?)
    local attempt_id, db, spec = run.attempt_id, run.db, run.spec
    local recipient, generation = run.recipient, run.generation
    local function note(kind: string, detail: string) runs.note(run, kind, detail) end
    service.wake_supervision(db, attempt_id, executor.kind)
    process.send(starter, reply_topic, {ok = true, value = run.attempt})
    local initial_carrier_loss = false
    if recipient then
        local monitored, monitor_error = process.monitor(recipient)
        if not monitored then
            initial_carrier_loss = true
            note("carrier.lost", "monitor carrier " .. recipient .. ": " .. tostring(monitor_error))
        end
    end
    local child: exec.Process? = nil
    local stdout, stderr
    local refused = runs.launch(run, expected_binding, materialization_key, false, function(ready: executors.Ready): runs.Opened
        local options = ready.options
        local created = ready.runtime:exec(quote.line(ready.argv), {work_dir = options.work_dir, env = options.env, mounts = options.mounts, process_group = options.process_group})
        -- The executor's own text is not recorded: it may quote the command
        -- or the environment it refused.
        if not created then return {refused = "executor refused the command", absent = true} end
        -- A host process gives its pipes before it starts, a container after.
        local host = executor.kind == "native"
        if host then stdout, stderr = created:stdout_stream(), created:stderr_stream() end
        local started, start_error = created:start()
        if not started then
            if not host then created:close(true) end
            return {refused = reasons.recorded(attempt_id, "command_start", start_error), absent = host}
        end
        if not host then stdout, stderr = created:stdout_stream(), created:stderr_stream() end
        child = created
        run.close = function() created:close(true) end
        return {pid = (created:pid())}
    end)
    local running: boolean? = nil
    if not refused then running, refused = runs.started(run, "runtime process handle") end
    local proc = child
    if running == nil or not proc then
        runs.refuse(run, refused or "start child")
        return service.tell_carrier(attempt_id)
    end
    service.tell_carrier(attempt_id)
    local stdin_closed = false
    local input = spec.launch.stdin
    if run.ready and run.ready.input_given then
        stdin_closed = true
        note("stdin.materialized", "initial input supplied through an admitted source with EOF")
    elseif input then
        -- The complete initial input goes first, then stdin is closed once
        -- for a launch that reads until end of file; each step leaves
        -- evidence so accepted input, closure and uncertainty stay distinct.
        local accepted = proc:write_stdin(input)
        if accepted then note("stdin.accepted", tostring(#input) .. " bytes of initial input") else note("stdin.uncertain", "initial input write failed") end
        if accepted and spec.launch.stdin_eof == true then
            if proc:close_stdin() then
                stdin_closed = true
                note("stdin.closed", "stdin closed after the initial input")
            else
                note("stdin.uncertain", "stdin close failed")
            end
        end
    end
    -- Pumps hand chunks to the loop through a small channel; a full channel
    -- blocks the pump, and a blocked pump blocks the child. The exit is
    -- learned independently from the runtime's done channel.
    local chunks: channel.Channel<Chunk> = channel.new(4)
    local function pump(name: Stream, stream)
        coroutine.spawn(function()
            while true do
                local data = stream:read(protocol.MAX_CHUNK_BYTES)
                if not data or #tostring(data) == 0 then break end
                chunks:send({stream = name, data = tostring(data), eof = false})
            end
            chunks:send({stream = name, data = nil, eof = true})
        end)
    end
    pump("stdout", stdout)
    pump("stderr", stderr)
    local exits = assert(proc:done())
    -- The recipient is watched: a carrier that dies while the child lives
    -- has its binding retired here, independently of any replacement.
    if recipient then
        process.send(recipient, protocol.TOPIC_ATTACHED, {attempt_id = attempt_id, generation = generation})
    end
    local pending: {Pending} = {}
    local spooled = 0
    local next_sequence = 1
    local sent_through = 0
    local consumed_through = 0
    -- Pipe reads can be much smaller than the requested read size. A short
    -- coalescing window keeps line-oriented providers from turning each
    -- flushed JSON line into a separate durable carrier commit.
    local coalesce_timer = time.after("1ms")
    local coalesce_armed = false
    local buffered = output_buffer.new()
    local function enqueue(stream: Stream, data: string?, eof: boolean, marked: boolean?)
        local bytes = data and #data or 0
        pending[#pending + 1] = {sequence = next_sequence, stream = stream, data = data, eof = eof, bytes = bytes, truncated = marked}
        next_sequence = next_sequence + 1
    end
    local function flush_buffer(stream: Stream)
        local item = output_buffer.flush(buffered, stream)
        if item then enqueue(item.stream, item.data, false, nil) end
    end
    local function flush_buffers()
        flush_buffer("stdout")
        flush_buffer("stderr")
    end
    local function buffer_data(stream: Stream, data: string)
        if data == "" then return end
        spooled = spooled + #data
        for _, item in ipairs(output_buffer.append(buffered, stream, data)) do
            enqueue(item.stream, item.data, false, nil)
        end
        if not coalesce_armed then
            coalesce_timer = time.after(tostring(output_buffer.COALESCE_WINDOW_MS) .. "ms")
            coalesce_armed = true
        end
    end
    local remembered: {string} = {}
    local remembered_set: {[string]: boolean} = {}
    local inputs = assert(process.listen(protocol.TOPIC_INPUT, {message = true}))
    local acks = assert(process.listen(protocol.TOPIC_ACK, {message = true}))
    local kill_timer = time.after("1ms")
    local kill_armed = false
    local kill_why = ""
    -- Unacknowledged output outlives the child only for the retention
    -- deadline; past it the loss is recorded, never mistaken for consumption.
    local retain_timer = time.after("1ms")
    local retain_armed = false
    -- An independently observed exit while descendants hold the pipes open
    -- drains for a bounded time, then the streams are closed and the drain
    -- is recorded. Time spent with pipe reads paused by spool backpressure
    -- does not consume this drain budget; retention still bounds that wait.
    local drain_point = {attempt_id = attempt_id, environment = spec.environment}
    local function drain_now(): time.Time
        return seam.now("bee.placement.native.service.runner.drain_clock", drain_point)
    end
    local drain_timer = time.after("1ms")
    local drain_armed = false
    local drain_expired = false
    local drain_remaining = spec.timeouts.drain_ms
    local drain_started = drain_now()
    -- A lost carrier's binding outlives it only for the takeover grace: a
    -- replacement that attaches under a newer generation inherits it, and
    -- nothing else keeps it alive.
    local takeover_timer = time.after("1ms")
    local takeover_armed = false
    local lost_generation = 0
    if initial_carrier_loss and run.binding then
        lost_generation = generation
        takeover_timer = time.after(tostring(protocol.TAKEOVER_GRACE_MS) .. "ms")
        takeover_armed = true
    end
    local streams_closed = false
    local truncated = false
    local function close_streams()
        if streams_closed then return end
        streams_closed = true
        stdout:close()
        stderr:close()
    end
    local eof_seen = 0
    local exited = false
    local exit_code: integer? = nil
    local function flush()
        if not recipient then return end
        local outstanding = sent_through - consumed_through
        for _, item in ipairs(pending) do
            if item.sequence > sent_through then
                if outstanding >= protocol.MAX_OUTSTANDING_CHUNKS then return end
                process.send(recipient, protocol.TOPIC_OUTPUT, {attempt_id = attempt_id, generation = generation, stream = item.stream, sequence = item.sequence, data = item.data, eof = item.eof, truncated = item.truncated})
                sent_through = item.sequence
                outstanding = outstanding + 1
            end
        end
    end
    local function unacknowledged(): integer
        local count = 0
        for _, item in ipairs(pending) do
            if item.sequence > consumed_through then count = count + 1 end
        end
        return count
    end
    local function acknowledge(through: integer)
        if through <= consumed_through or through > sent_through then return end
        consumed_through = through
        local kept: {Pending} = {}
        spooled = 0
        for _, item in ipairs(pending) do
            -- A takeover replays acknowledged EOF markers because the carrier
            -- checkpoint records complete output, not individual stream ends.
            if item.sequence > through or item.eof then
                kept[#kept + 1] = item
                spooled = spooled + item.bytes
            end
        end
        spooled = spooled + output_buffer.size(buffered)
        pending = kept
    end
    local function signal(number: integer, kind: string, why: string)
        local ok, err = proc:signal(number)
        local detail = why .. (ok and "" or ("; signal failed: " .. tostring(err)))
        if run.group then detail = detail .. "; delivered to the group" else detail = detail .. "; delivered to the direct process only" end
        store.transition(db, attempt_id, {change = "stop", evidence = {kind = kind, detail = detail}})
    end
    local stop_requested = false
    local cancelled = false
    local function report_exit(to: string)
        process.send(to, protocol.TOPIC_EXIT, {attempt_id = attempt_id, generation = generation, code = exit_code, signal = nil, uncertain = exit_code == nil, stopped = stop_requested})
    end
    local function status(): runs.Status
        return {execution = exited and "exited" or kill_armed and "stopping" or "running", exit_code = exit_code, eof_seen = eof_seen,
            pending_outputs = unacknowledged(), remembered_writes = #remembered, truncated = truncated}
    end
    local function request_stop(mode: string, grace_ms: integer, why: string)
        if stop_requested and mode ~= "forced" then return end
        stop_requested = true
        if mode == "forced" then
            signal(9, "signal.kill", why)
        else
            signal(15, "signal.term", why)
            kill_timer = time.after(tostring(grace_ms) .. "ms")
            kill_armed = true
            kill_why = why
        end
    end
    while true do
        local reads_paused = spooled >= protocol.MAX_SPOOL_BYTES
        if reads_paused then
            seam.call("bee.placement.native.service.runner.spool_full", {attempt_id = attempt_id, environment = spec.environment, spooled = spooled})
        end
        if retain_armed and eof_seen < 2 and not reads_paused then retain_armed = false end
        if drain_armed and reads_paused then
            drain_remaining = math.floor(math.max(0, drain_remaining - drain_now():sub(drain_started):milliseconds()))
            drain_armed = false
        elseif exited and eof_seen < 2 and not reads_paused and not drain_armed and not streams_closed then
            drain_started = drain_now()
            drain_timer = seam.after("bee.placement.native.service.runner.drain_timer", tostring(math.max(1, drain_remaining)) .. "ms", drain_point)
            drain_armed = true
            drain_expired = false
        end
        seam.call("bee.placement.native.service.runner.drain_state", {attempt_id = attempt_id, environment = spec.environment, exited = exited,
            reads_paused = reads_paused, remaining = drain_remaining, armed = drain_armed, spooled = spooled})
        local cases = {controls:case_receive(), inputs:case_receive(), acks:case_receive(), events:case_receive()}
        if not exited then cases[#cases + 1] = exits:case_receive() end
        if spooled < protocol.MAX_SPOOL_BYTES and eof_seen < 2 then cases[#cases + 1] = chunks:case_receive() end
        if coalesce_armed then cases[#cases + 1] = coalesce_timer:case_receive() end
        if kill_armed then cases[#cases + 1] = kill_timer:case_receive() end
        if retain_armed then cases[#cases + 1] = retain_timer:case_receive() end
        if drain_armed and not drain_expired then cases[#cases + 1] = drain_timer:case_receive() end
        if drain_armed and drain_expired then cases.default = true end
        if takeover_armed then cases[#cases + 1] = takeover_timer:case_receive() end
        local drain_only = drain_armed and not drain_expired
            and seam.call("bee.placement.native.service.runner.drain_only", {environment = spec.environment}) == true
        local selected = channel.select(drain_only and {drain_timer:case_receive()} or cases)
        if drain_armed and selected.default then selected = {ok = true, channel = drain_timer} end
        if not selected.ok then break end
        if drain_armed and selected.channel == drain_timer then
            drain_expired = true
            if not reads_paused and eof_seen < 2 then
                local queued = channel.select({chunks:case_receive(), default = true})
                if not queued.default and queued.ok then selected = queued end
            end
        end
        if drain_armed and selected.channel == drain_timer then
            drain_armed = false
            if eof_seen < 2 then
                truncated = true
                note("output.drain_elapsed", "drain of " .. tostring(spec.timeouts.drain_ms) .. " ms elapsed after exit with " .. tostring(2 - eof_seen) .. " stream(s) still open; the streams are closed, which is forced truncation, not observed end of output")
                close_streams()
            end
        elseif retain_armed and selected.channel == retain_timer then
            flush_buffers()
            local bytes = spooled
            note("output.lost", "retention of " .. tostring(spec.timeouts.retain_ms) .. " ms elapsed with " .. tostring(unacknowledged()) .. " unacknowledged chunks (" .. tostring(bytes) .. " bytes); consumed through " .. tostring(consumed_through) .. ", sent through " .. tostring(sent_through) .. (eof_seen < 2 and "; unread pipe output is also lost" or ""))
            pending = {}
            break
        end
        if coalesce_armed and selected.channel == coalesce_timer then
            coalesce_armed = false
            flush_buffers()
            flush()
        elseif selected.channel == chunks then
            local chunk = selected.value
            if chunk.data then buffer_data(chunk.stream, chunk.data) end
            if chunk.eof then
                flush_buffer(chunk.stream)
                enqueue(chunk.stream, nil, true, truncated or nil)
                eof_seen = eof_seen + 1
            end
            flush()
        elseif selected.channel == exits then
            local outcome = selected.value
            exited = true
            if type(outcome.code) == "number" then exit_code = math.floor(outcome.code) end
            local detail = exit_code and ("exit code " .. tostring(exit_code)) or ("wait returned no code: " .. tostring(outcome.error))
            service.finish_child(db, attempt_id, {exit_code = exit_code, exit_source = "runner"}, detail, stop_requested)
            service.wake_supervision(db, attempt_id, executor.kind)
            -- The child's end seals intake; the carrier drains what was
            -- accepted and revokes when it closes.
            runs.end_binding(run, "seal", "child exited")
            kill_armed = false
            if recipient then report_exit(recipient) end
        elseif kill_armed and selected.channel == kill_timer then
            if not exited then signal(9, "signal.kill", "grace elapsed after " .. kill_why) end
            kill_armed = false
        elseif selected.channel == controls then
            local message = selected.value
            local sender = tostring(message:from())
            local asked = bounds.object(message:payload():data())
            local data = runs.control(run, message, status)
            -- The bound carrier may ask only whether its pending write was seen.
            if recipient ~= nil and sender == recipient and asked and asked.command == "write_status" and type(asked.write_id) == "string" then
                process.send(sender, protocol.TOPIC_WRITE_STATUS, {attempt_id = attempt_id, generation = generation, write_id = asked.write_id,
                    status = remembered_set[asked.write_id] and "accepted" or "unknown"})
            elseif data then
                if data.command == "stop" and not exited then
                    local mode = data.mode == "forced" and "forced" or "cooperative"
                    local grace = type(data.grace_ms) == "number" and math.floor(data.grace_ms) or spec.timeouts.stop_grace_ms
                    request_stop(mode, grace, mode .. " stop requested")
                elseif data.command == "attach" and type(data.recipient) == "string" and type(data.generation) == "number" then
                    local next_generation = math.floor(data.generation)
                    local installed = false
                    local refusal_reason: string? = nil
                    seam.hold("bee.placement.native.service.runner.attach_installing", {environment = spec.environment})
                    if next_generation > generation then
                        local same_recipient = recipient == data.recipient
                        local monitored, monitor_error = true, nil
                        if not same_recipient then monitored, monitor_error = process.monitor(data.recipient) end
                        if monitored then
                            if recipient and not same_recipient then process.unmonitor(recipient) end
                            if takeover_armed then
                                takeover_armed = false
                                note("carrier.replaced", "generation " .. tostring(next_generation) .. " took over from lost generation " .. tostring(lost_generation) .. "; gateway binding kept")
                            end
                            generation = next_generation
                            run.generation = generation
                            recipient = data.recipient
                            -- Installation and its durable evidence precede both acknowledgements.
                            note("attach.fenced", "runner installed generation " .. tostring(generation))
                            installed = true
                            process.send(recipient, protocol.TOPIC_ATTACHED, {attempt_id = attempt_id, generation = generation})
                            for _, item in ipairs(pending) do
                                if item.eof and item.sequence <= consumed_through then
                                    process.send(recipient, protocol.TOPIC_OUTPUT, {attempt_id = attempt_id, generation = generation,
                                        stream = item.stream, sequence = item.sequence, eof = true, truncated = item.truncated})
                                end
                            end
                            sent_through = consumed_through
                            flush()
                            if exited then report_exit(recipient) end
                        else
                            refusal_reason = "recipient is not monitorable: " .. tostring(monitor_error)
                            note("attach.refused", "generation " .. tostring(next_generation) .. " recipient is not monitorable: " .. tostring(monitor_error))
                        end
                    else
                        refusal_reason = "generation is not newer than the attached generation"
                    end
                    -- The fence answer goes to the service that asked: from here on
                    -- only the named generation writes or acknowledges.
                    seam.hold("bee.placement.native.service.runner.attach_installed", {environment = spec.environment})
                    process.send(sender, protocol.TOPIC_FENCED, {attempt_id = attempt_id, generation = next_generation,
                        fenced = installed, refused = not installed, reason = refusal_reason})
                elseif data.command == "close_stdin" and data.attempt_id == attempt_id and type(data.probe) == "string" then
                    -- The owner ends a settled session by closing stdin; the
                    -- fact is recorded apart from input acceptance and exit.
                    local closed_now = false
                    local reason: string? = nil
                    if stdin_closed then
                        closed_now = true
                    elseif exited then
                        reason = "the child has exited"
                    else
                        local closed, close_error = proc:close_stdin()
                        if closed then
                            stdin_closed = true
                            closed_now = true
                            note("stdin.closed", "stdin closed at the owner's request after settlement")
                        else
                            reason = "stdin close failed: " .. tostring(close_error)
                            note("stdin.uncertain", reason)
                        end
                    end
                    process.send(sender, protocol.TOPIC_STDIN, {attempt_id = attempt_id, generation = generation, probe = data.probe, closed = closed_now, reason = reason})
                end
            end
        elseif selected.channel == inputs then
            local message = selected.value
            local data: unknown = message:payload():data()
            local sender = tostring(message:from())
            if type(data) == "table" and type(data.write_id) == "string" and type(data.data) == "string" then
                local write_id = data.write_id
                -- The answer names the requester's generation so a fenced sender
                -- can record its refusal; the runner's own generation decides.
                local asked: integer = generation
                if type(data.generation) == "number" then asked = math.floor(data.generation) end
                local reply = {attempt_id = attempt_id, generation = asked, write_id = write_id, accepted = false, reason = nil}
                if sender ~= recipient or data.generation ~= generation then
                    reply.reason = "not the bound recipient"
                elseif #(data.data) > protocol.MAX_WRITE_BYTES then
                    reply.reason = "write exceeds " .. tostring(protocol.MAX_WRITE_BYTES) .. " bytes"
                elseif remembered_set[write_id] then
                    reply.accepted = true
                elseif exited then
                    reply.reason = "the child has exited"
                elseif spec.launch.stdin_eof == true or stdin_closed then
                    reply.reason = "stdin is closed after its input"
                elseif (store.row(db, attempt_id) or {}).execution_state ~= "running" then
                    -- A requested stop is committed before its control message
                    -- arrives; from then on nothing more is written.
                    reply.reason = "the attempt is stopping"
                else
                    local written, write_error = proc:write_stdin(data.data)
                    if written then
                        reply.accepted = true
                        remembered[#remembered + 1] = write_id
                        remembered_set[write_id] = true
                        if #remembered > protocol.MAX_REMEMBERED_WRITES then
                            local oldest = table.remove(remembered, 1)
                            remembered_set[oldest] = nil
                        end
                    else
                        reply.reason = "write failed: " .. tostring(write_error)
                    end
                end
                process.send(sender, protocol.TOPIC_ACK, reply)
            end
        elseif selected.channel == acks then
            local message = selected.value
            local data: unknown = message:payload():data()
            if type(data) == "table" and tostring(message:from()) == recipient and data.generation == generation and type(data.consumed_through) == "number" then
                acknowledge(math.floor(data.consumed_through))
                flush()
            end
        elseif selected.channel == events then
            local event = selected.value
            if event.kind == process.event.CANCEL then
                cancelled = true
                if not exited then request_stop("forced", 0, "runner cancelled") end
                runs.end_binding(run, "revoke", "runner cancelled")
            elseif event.kind == process.event.EXIT and recipient ~= nil and tostring(event.from) == recipient then
                -- A carrier that returns has closed the attempt; one that ends
                -- in an error, a crash or a termination, is lost, whether or
                -- not the child has exited, so the order in which the runner
                -- observes the two exits decides nothing.
                local result: unknown = event.result
                local closed = type(result) == "table" and (result).error == nil
                if run.binding and not takeover_armed and not closed then
                    lost_generation = generation
                    takeover_timer = time.after(tostring(protocol.TAKEOVER_GRACE_MS) .. "ms")
                    takeover_armed = true
                    note("carrier.lost", "carrier " .. tostring(recipient) .. " exited under generation " .. tostring(generation) .. "; gateway binding retired unless a newer generation attaches within " .. tostring(protocol.TAKEOVER_GRACE_MS) .. " ms")
                end
            elseif event.kind == process.event.EXIT then
                note("carrier.stale_exit", "exit of " .. tostring(event.from) .. " is not the attached generation " .. tostring(generation) .. "; ignored")
            end
        elseif takeover_armed and selected.channel == takeover_timer then
            takeover_armed = false
            runs.end_binding(run, "revoke", "carrier lost under generation " .. tostring(lost_generation) .. "; no takeover within " .. tostring(protocol.TAKEOVER_GRACE_MS) .. " ms")
        end
        -- A cancelled runner has sent what its child wrote and waits for nobody.
        if exited and eof_seen >= 2 and (cancelled or unacknowledged() == 0) then break end
        if exited and (eof_seen >= 2 or spooled >= protocol.MAX_SPOOL_BYTES) and not retain_armed then
            retain_timer = seam.after("bee.placement.native.service.runner.retention", tostring(spec.timeouts.retain_ms) .. "ms", {attempt_id = attempt_id, environment = spec.environment})
            retain_armed = true
        end
    end
    close_streams()
    if executor.kind == "native" then proc:close(true) end
    if exited and #run.writebacks > 0 then
        local gone, scope_error = executor.gone(spec)
        if gone then
            for _, result in ipairs(materialization.write_back(run.home_path, run.writebacks, attempt_id)) do
                if result.ok then
                    note("credential.write_back", "credential " .. result.name .. (result.written and " refreshed token persisted" or " token unchanged"))
                else
                    note("credential.write_back_failed", "credential " .. result.name .. ": " .. tostring(result.message))
                end
            end
        else
            for _, candidate in ipairs(run.writebacks) do
                note("credential.write_back_failed", "credential " .. candidate.name .. ": " .. tostring(scope_error or "the child is not gone"))
            end
        end
    end
    -- Supervision removes what an ended attempt leaves only once no runner is
    -- named, and its last wake comes with the end of the run.
    store.transition(db, attempt_id, {change = "release", evidence = {kind = "runner.finished", detail = "pending chunks " .. tostring(unacknowledged()) .. ", consumed through " .. tostring(consumed_through)}})
    runs.finish(run, false)
end
local function main(attempt_id: string, starter: string, reply_topic: string, expected_binding: string?, materialization_key: string?, given: executors.Executor?)
    local executor = given or executors
    local events = assert(process.events())
    local controls = assert(process.listen(protocol.TOPIC_CONTROL, {message = true}))
    local function refuse_claim(code: string, message: string)
        process.send(starter, reply_topic, {ok = false, error = {code = code, message = message}})
    end
    local claimed: runs.Run? = nil
    reasons.contained(attempt_id, function()
        local unowned = adopt(events, attempt_id)
        if unowned then return refuse_claim("UNAVAILABLE", unowned) end
        local held, code, unclaimed = runs.claim(attempt_id, executor, "claim", "runner " .. process.pid())
        if not held then return refuse_claim(code or "STORAGE", unclaimed or "claim attempt") end
        claimed = held
    end)
    if not claimed then return end
    local run: runs.Run = claimed
    runs.settling(run, function()
        supervise(run, events, controls, executor, starter, reply_topic, expected_binding, materialization_key)
    end)
end
return {main = main}

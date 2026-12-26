-- SPDX-License-Identifier: MIT
local process = require("process")
local bounds = require("bounds")
local image = require("image")
local channel = require("channel")
local environment = require("environment")
local service = require("service")
local task = require("task")
local daemon = require("daemon")
local clock = require("clock")
local time = require("time")
local cdc = require("cdc")
local logger = require("logger")
local M = {}
type Request = {sender: string, id: string}
-- The Docker owner is a permanent service. It serializes Docker operations
-- and supervises Docker attempts; with no attempt live it holds no event
-- stream, no timer and reads nothing. A wake on image.WAKE makes it supervise,
-- and its stop settles what the stopped holders of containers left.
function M.main()
    local requests = assert(process.listen(image.REQUEST, {message = true}))
    local wakes = assert(process.listen(image.WAKE, {message = true}))
    assert(process.registry.register(image.OWNER))
    local events = assert(process.events())
    local queue: {Request} = {}
    local stopping = false
    local cancel = channel.new(1)
    local build: task.Task = task.new("Docker operation", function(): boolean
        local request = table.remove(queue, 1)
        if not request then return true end
        local profile, reason, recipient, operation, workspace, wait_ms, requester_session = image.authorized_request(request.id, request.sender)
        local digest, route, failure = nil, nil, reason
        if profile then
            local called, built, interactive, problem = pcall(function(): (string?, string?, string?)
                if operation and workspace then
                    local address, cause = environment.run(profile.ref, profile.digest, profile.profile.network or "none", workspace, recipient, cancel, operation == "revoke", wait_ms, requester_session)
                    return address, nil, cause
                end
                return image.build(profile, recipient, cancel)
            end)
            if called then digest, route, failure = built, interactive, problem
            else failure = tostring(built) end
        end
        process.send(request.sender, image.REPLY, {version = 1, request_id = request.id, image = digest, route = route, error = failure})
        return true
    end)
    build.pending = false
    local renew_in: integer? = nil
    local sweep: task.Task = task.new("Docker supervision", function(): boolean
        local swept = service.sweep()
        local value = swept.ok and bounds.object(swept.value) or nil
        renew_in = value and bounds.count(value.renew_in_ms) or nil
        return swept.ok and not (value and value.renewal_failed == true)
    end)
    -- A live container's exit arrives from the Docker daemon's event stream;
    -- the stream is open while attempts are live and reopened, at a doubling
    -- delay, when it ends.
    local container_events: channel.Channel<string> = channel.new(64)
    local close_events: (() -> ())? = nil
    -- A revoked grant or replaced credential marks the attempts it ends; the
    -- pass it wakes stops their containers.
    local grant_changes: channel.Channel<unknown>? = nil
    local close_grants: (() -> ())? = nil
    local reopen_ms = 1000
    local reopen_at: integer? = nil
    local live = service.pending()
    sweep.pending = live
    local function watch()
        if (stopping or not live) and close_events then close_events(); close_events = nil end
        if (stopping or not live) and close_grants then close_grants(); close_grants, grant_changes = nil, nil end
        if live and not stopping and not grant_changes then
            local stream = assert(cdc.stream("bee:changes", {tables = {"bee_approval_grants", "bee_secret_sources", "bee_secret_values"}, ops = {"update", "delete"}}))
            grant_changes, close_grants = assert(stream:channel()), function() stream:close() end
        end
        if stopping or not live or close_events or (reopen_at and reopen_at > clock.milliseconds()) then return end
        local closer, watch_error = daemon.events(container_events)
        if closer then
            close_events, reopen_at = closer, nil
            task.wake(sweep)
        else
            logger:warn("Docker event stream unavailable", {cause = tostring(watch_error)})
            reopen_at, reopen_ms = clock.milliseconds() + reopen_ms, math.min(reopen_ms * 2, 30000)
        end
    end
    local function enqueue(sender: string, raw: unknown)
        local value = bounds.object(raw)
        local id = value and bounds.id(value.request_id)
        if value and value.version == 1 and id and id:match("^[0-9a-f-]+$")
            and not bounds.fields(value, {"version", "request_id"}) then
            queue[#queue + 1] = {sender = sender, id = id}
            task.wake(build)
        end
    end
    while true do
        -- The pass an opened stream requests starts in this iteration, before
        -- the owner waits for anything else.
        watch()
        if not stopping then task.advance(build) end
        task.advance(sweep)
        if stopping and not build.active and not sweep.active and not sweep.pending then break end
        local cases = {requests:case_receive(), wakes:case_receive(), events:case_receive(),
            build.completed:case_receive(), sweep.completed:case_receive(), container_events:case_receive()}
        if live and not stopping and not close_events and reopen_at then
            cases[#cases + 1] = time.after(tostring(math.max(1, reopen_at - clock.milliseconds())) .. "ms"):case_receive()
        end
        local grant_updates = grant_changes
        if grant_updates then cases[#cases + 1] = grant_updates:case_receive() end
        local build_retry, sweep_retry = task.deadline(build), task.deadline(sweep)
        if build_retry and not stopping then cases[#cases + 1] = build_retry:case_receive() end
        if sweep_retry and not stopping then cases[#cases + 1] = sweep_retry:case_receive() end
        local selected = channel.select(cases)
        if grant_updates and selected.channel == grant_updates then
            if not selected.ok then grant_changes, close_grants = nil, nil end
            task.wake(sweep)
        elseif not selected.ok or (selected.channel == events and selected.value.kind == process.event.CANCEL) then
            if not stopping then
                stopping = true
                cancel:send(true)
                -- One last pass settles the attempts whose holders stopped
                -- before this owner.
                if live then task.wake(sweep) end
            end
            if not selected.ok then break end
        elseif selected.channel == build.completed then
            task.finish(build, selected.value == true)
            if #queue > 0 then task.wake(build) end
        elseif selected.channel == container_events then
            if selected.value == "" then
                if close_events then close_events(); close_events = nil end
                reopen_at, reopen_ms = clock.milliseconds() + reopen_ms, math.min(reopen_ms * 2, 30000)
            else
                reopen_ms = 1000
            end
            task.wake(sweep)
        elseif selected.channel == sweep.completed then
            -- A stopping owner makes no further attempt after its last pass.
            task.finish(sweep, stopping or selected.value == true)
            if selected.value == true or stopping then
                live = service.pending()
                if live and renew_in and not sweep.pending and not stopping then task.defer(sweep, renew_in) end
            end
        elseif selected.channel == requests then
            if stopping then
                local value = bounds.object(selected.value:payload():data())
                local id = value and bounds.id(value.request_id)
                if id then process.send(tostring(selected.value:from()), image.REPLY, {version = 1, request_id = id, error = "Docker owner is stopping"}) end
            else
                enqueue(tostring(selected.value:from()), selected.value:payload():data())
            end
        elseif selected.channel == wakes then
            live = true
            task.wake(sweep)
        end
    end
    if close_events then close_events() end
    if close_grants then close_grants() end
    process.registry.unregister(image.OWNER)
    process.unlisten(requests)
    process.unlisten(wakes)
end
return M

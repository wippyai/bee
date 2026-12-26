-- MIT. How a part of this node asks the person and waits. The request is
-- filed once under its key; the wait reads it, then again on every change the
-- approval owner announces, until it ends.
local events = require("events")
local channel = require("channel")
local time = require("time")
local bounds = require("bounds")
local M = {}
type Object = {[string]: unknown}
type Invoke = (string, Object) -> (unknown, unknown)
-- Changes are heard from before the request is read. next blocks until the
-- named request changes and returns why it cannot wait on.
type Changes = {next: (string) -> string?, close: () -> ()}
type Wait = {cancel: channel.Channel<any>?, within_ms: integer?}
M.CANCELLED = "the wait was cancelled"
M.WAITING = "the request still waits in Needs you"
-- call runs one approval operation; a refusal is returned as its message and code.
function M.call(invoke: Invoke, operation: string, request: Object): (Object?, string?, string?)
    local raw, err = invoke("bee.approvals.binding:" .. operation, request)
    local reply = bounds.object(raw)
    local value = reply and reply.ok == true and bounds.object(reply.value)
    if not err and value then return value, nil, nil end
    local fault = reply and bounds.object(reply.error)
    return nil, tostring(err or (fault and fault.message) or "Needs you did not answer"), fault and bounds.id(fault.code) or "UNAVAILABLE"
end
function M.changes(wait: Wait?): (Changes?, string?)
    local subscription, err = events.subscribe("bee.attention")
    if not subscription then return nil, "Needs you announcements are unavailable: " .. tostring(err) end
    local cancel = wait and wait.cancel
    local deadline = wait and wait.within_ms and wait.within_ms > 0 and time.after(tostring(wait.within_ms) .. "ms") or nil
    return {close = function() subscription:close() end, next = function(approval_id: string): string?
        while true do
            local cases = {subscription:channel():case_receive()}
            if cancel then cases[#cases + 1] = cancel:case_receive() end
            if deadline then cases[#cases + 1] = deadline:case_receive() end
            local selected = channel.select(cases)
            if cancel and selected.channel == cancel then return M.CANCELLED end
            if deadline and selected.channel == deadline then return M.WAITING end
            if not selected.ok then
                -- Announcements end when more pile up than they hold; the
                -- request is read again under a new subscription.
                subscription:close()
                local renewed, renew_error = events.subscribe("bee.attention")
                if not renewed then return "Needs you announcements are unavailable: " .. tostring(renew_error) end
                subscription = renewed
                return nil
            end
            local event = bounds.object(selected.value)
            local data = event and bounds.object(event.data)
            local changed = data and bounds.object(data.request)
            if changed and changed.approval_id == approval_id then return nil end
        end
    end}, nil
end
-- await follows a request to its end.
function M.await(invoke: Invoke, changes: Changes, approval_id: string): (Object?, string?)
    while true do
        local view, err = M.call(invoke, "read", {approval_id = approval_id})
        if not view then return nil, err end
        if view.approval_id ~= approval_id then return nil, "Needs you returned another request" end
        if view.state ~= "pending" then return view, nil end
        local stopped = changes.next(approval_id)
        if stopped then return nil, stopped end
    end
end
-- person files one request and follows it to its end.
function M.person(invoke: Invoke, open: () -> (Changes?, string?), request: Object): (Object?, string?)
    local changes, open_error = open()
    if not changes then return nil, open_error end
    local view, err = M.call(invoke, "request", request)
    local id = view and bounds.id(view.approval_id)
    if view and not id then view, err = nil, "Needs you returned no request" end
    if view and id and view.state == "pending" then view, err = M.await(invoke, changes, id) end
    changes.close()
    return view, err
end
return M

-- MIT. The owner worker: on every committed change of a request and at the next instant stored work
-- falls due, it expires due requests, forgets what retention allows,
-- announces each committed change to the node's attention events, wakes the
-- owners whose rows a decision wrote and tells the asking sessions.
local process = require("process")
local logger = require("logger")
local bounds = require("bounds")
local worker = require("worker")
local service = require("service")
local dispatch = require("dispatch")
local M = {}
type Reconcile = () -> service.Reply
type Drain = () -> string?
function M.run_pass(reconcile: Reconcile, drain: Drain): string?
    while true do
        local reply = reconcile()
        if not reply.ok then
            local fault = reply.error
            if fault then return fault.code .. ": " .. fault.message end
            return "reconcile returned a malformed refusal"
        end
        local settled = bounds.object(reply.value)
        if not settled or settled.more ~= true then break end
    end
    return drain()
end
type Position = {announced: integer}
function M.pass(position: Position): string?
    return M.run_pass(function(): service.Reply
        return service.reconcile({})
    end, function(): string?
        local db, open_error = service.open()
        if not db then return "open approval store: " .. tostring(open_error or "unavailable") end
        local reached, announce_error = service.announce_changes(db, position.announced)
        position.announced = reached
        local notification_error = dispatch.notify_sessions(db)
        db:release()
        return announce_error or notification_error
    end)
end
-- A failed pass is reported and runs again after the worker's backoff.
local function pass_and_report(position: Position): boolean
    local pass_error = M.pass(position)
    if pass_error then logger:error("Approval worker pass failed", {cause = pass_error}) end
    return pass_error == nil
end
-- due reads when stored work next falls due; an unreadable store retries
-- through the next pass.
local function due(): integer?
    local db, open_error = service.open()
    if not db then
        logger:error("Approval worker deadline unreadable", {cause = tostring(open_error or "unavailable")})
        return nil
    end
    local at, read_error = service.next_deadline(db)
    db:release()
    if read_error then logger:error("Approval worker deadline unreadable", {cause = read_error}) end
    return at
end
-- The worker announces what changes from its start on; decisions an owner has
-- not acted on yet are that owner's startup backlog.
local function main()
    local db, open_error = service.open()
    if not db then error("open approval store: " .. tostring(open_error)) end
    local head, head_error = service.head(db)
    db:release()
    if not head then error("read approval changes: " .. tostring(head_error)) end
    local position: Position = {announced = head}
    worker.run({name = service.WORKER_NAME, changes = {"bee_approval_requests"}, due = due, pass = function(): boolean return pass_and_report(position) end})
end
return {main = main, pass = M.pass, run_pass = M.run_pass}

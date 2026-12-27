-- MIT. Approval-transition hints: a durable subscription to the thread whose
-- pages are only reasons to read the approval owner. The projected decision
-- never authorizes consumption or a write, a lost subscription is reopened at
-- a doubling delay, and a page is acknowledged only after its hints were
-- processed, which certifies nothing about consumption or child input.
local bounds = require("bounds")
local service_reply = require("service_reply")
local part_output = require("part_output")
type Object = part_output.Object
type IO = part_output.IO
type Session = part_output.Session
local M = {}
-- ask is one operation of the attempt's subscription: its value, which names
-- that subscription, or the owner's code and message.
local function ask(io: IO, session: Session, operation: string, fields: Object): (Object?, string?, string?)
    fields.thread_id = session.spec.thread_id
    local raw, call_error = io.call(part_output.THREADS .. ":" .. operation, fields)
    local reply, reply_error = nil, call_error
    if not call_error then reply, reply_error = service_reply.decode(raw) end
    if not reply then return nil, "INTERNAL", tostring(reply_error) end
    if not reply.ok then return nil, reply.error.code, reply.error.message end
    local value = bounds.object(reply.value)
    local subscription_id = value and bounds.id(value.subscription_id)
    if not value or not subscription_id then return nil, "INTERNAL", operation .. " answered without a subscription" end
    if fields.subscription_id ~= nil and subscription_id ~= fields.subscription_id then return nil, "INTERNAL", operation .. " answered for another subscription" end
    return value, nil, nil
end
-- open_hints: resume the checkpointed subscription under this carrier's
-- lease, or subscribe afresh.
function M.open_hints(io: IO, session: Session): string?
    local spec, point = session.spec, session.checkpoint
    if not spec.exchange then return nil end
    local key = "launch:" .. spec.attempt_id .. ":hints:" .. tostring(session.epoch)
    local existing = point.hint_subscription
    if existing then
        if ask(io, session, "resume", {idempotency_key = key, subscription_id = existing}) then return nil end
        -- A subscription that cannot be resumed is closed before another is
        -- opened, so superseded rows never accumulate.
        local closed, code, message = ask(io, session, "unsubscribe", {idempotency_key = key .. ":close", subscription_id = existing})
        if not closed and code ~= "NOT_FOUND" and code ~= "INVALID_STATE" and code ~= "CONFLICT" then return "delivery unsubscribe: " .. tostring(code) .. ": " .. tostring(message) end
        point.hint_subscription = nil
    end
    -- One consumer identity per attempt: a second open subscription under it
    -- is refused by the owner, and the carrier reopens the subscription at a
    -- doubling delay.
    local created, code, message = ask(io, session, "subscribe", {idempotency_key = key, consumer_id = "carrier:" .. spec.attempt_id,
        after_sequence = 0, filter = {kinds = {"approval.transition"}}, durability = "durable"})
    if not created then return code ~= "CONFLICT" and tostring(code) .. ": " .. tostring(message) or nil end
    point.hint_subscription = bounds.id(created.subscription_id)
    local committed, commit_error = part_output.commit(io, session, {})
    if not committed then return commit_error end
    part_output.step(io, "hints_opened")
    return nil
end
-- take_hints: the outstanding or next page; true when it carries any
-- transition, which is the one reason to read the owner. A lost
-- subscription is reopened by the carrier's next read of the owner.
function M.take_hints(io: IO, session: Session): (boolean, string?)
    local subscription = session.checkpoint.hint_subscription
    if not subscription then return false, nil end
    local page, code, message = ask(io, session, "page", {subscription_id = subscription, limit = 64})
    if not page then
        if code == "NOT_FOUND" or code == "INVALID_STATE" or code == "DENIED" then session.checkpoint.hint_subscription = nil end
        return false, code == "INTERNAL" and "delivery page: " .. tostring(message) or nil
    end
    local page_id, identified = bounds.optional_id(page, "page_id")
    local from, scanned, found = bounds.count(page.from_sequence), bounds.count(page.scanned_through), bounds.array(page.records, 64)
    if not identified then return false, "delivery page is malformed: page_id is not an identifier" end
    if not from or not scanned or scanned < from then return false, "delivery page is malformed: its cursors are invalid" end
    if not found then return false, "delivery page is malformed: its records are no list" end
    -- Without an id nothing can be acknowledged, so such a page moves nothing.
    if not page_id and (#found > 0 or scanned ~= from) then return false, "delivery page is malformed: it moves the cursor without an id" end
    if page_id then session.pending_hint = {page_id = page_id, scanned_through = scanned} end
    return #found > 0, nil
end
-- acknowledge_hints: after the hints were processed; an acknowledgment the
-- owner refuses for an earlier incarnation is answered by resuming the
-- subscription under a new lease.
function M.acknowledge_hints(io: IO, session: Session): (boolean, string?)
    local pending, subscription = session.pending_hint, session.checkpoint.hint_subscription
    session.pending_hint = nil
    if not pending or not subscription then return true, nil end
    local acknowledged, code = ask(io, session, "ack_page", {idempotency_key = io.key(), subscription_id = subscription, page_id = pending.page_id, scanned_through = pending.scanned_through})
    if acknowledged then
        local after = bounds.count(acknowledged.after_sequence)
        if not after then return false, "delivery acknowledgment is malformed: after_sequence is not a count" end
        if after ~= pending.scanned_through then return false, "delivery acknowledgment advanced to another cursor" end
        return true, nil
    end
    if code == "CONFLICT" then
        local resumed, _, resume_error = ask(io, session, "resume", {idempotency_key = io.key(), subscription_id = subscription})
        return resumed ~= nil, resume_error
    end
    session.checkpoint.hint_subscription = nil
    return true, nil
end
function M.close_hints(io: IO, session: Session)
    local subscription = session.checkpoint.hint_subscription
    if not subscription then return end
    ask(io, session, "unsubscribe", {idempotency_key = "launch:" .. session.spec.attempt_id .. ":hints:close:" .. tostring(session.epoch), subscription_id = subscription})
    session.checkpoint.hint_subscription = nil
end
return M

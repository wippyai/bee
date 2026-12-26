-- MIT. The approval ingress: a decision and the thread record that tells of it
-- commit in one transaction. The approval owner calls it with its own actor
-- and event id; it commits no decision, settles nothing and writes no other
-- family. A notice addresses the requester, because only a message commit owes
-- a recipient anything.
local sql = require("sql")
local bounds = require("bounds")
local record_types = require("types")
local approval = require("approval")
local message = require("message")
local reader = require("reader")
local transaction = require("transaction")
local authority = require("authority")
local M = {}
type Result = transaction.Result
type Kind = "approval.request" | "approval.transition" | "message"
type Event = {thread_id: string, event_id: string, kind: Kind, body: {[string]: unknown}, context: {[string]: unknown}?}
local function decode(actor: string, event: Event): (record_types.RecordPayload?, string?)
    if event.kind == "approval.request" then
        local body, body_error = approval.request(event.body)
        if not body then return nil, tostring(body_error) end
        return {kind = "approval.request", body = body}, nil
    end
    if event.kind == "approval.transition" then
        local body, body_error = approval.transition(event.body)
        if not body then return nil, tostring(body_error) end
        return {kind = "approval.transition", body = body}, nil
    end
    -- An ingress with no membership may only notify: nobody could be held to
    -- answer a request placed here.
    local submission: {[string]: unknown} = {}
    for field, item in pairs(event.body) do submission[field] = item end
    if submission.sender_id ~= nil and submission.sender_id ~= actor then return nil, "sender_id must be the calling authority" end
    submission.sender_id = actor
    if submission.message_kind ~= "notification" then return nil, "message_kind must be notification" end
    if #(bounds.ids(submission.recipient_ids) or {}) == 0 then return nil, "recipient_ids names at least one recipient" end
    local body, body_error = message.decode(submission)
    if not body then return nil, tostring(body_error) end
    return {kind = "message", body = body}, nil
end
-- project commits one approval record keyed by the owner's event id; the same
-- event replays its record and other content under it conflicts.
function M.project(tx: sql.Transaction, actor: string, event: Event): Result
    local decoded, invalid = decode(actor, event)
    if not decoded then return transaction.failure("INVALID_ARGUMENT", event.kind .. ": " .. tostring(invalid)) end
    local head, head_err = reader.head(tx, event.thread_id)
    if head_err then return transaction.failure("INTERNAL", head_err) end
    if not head then return transaction.failure("NOT_FOUND", "thread does not exist") end
    if head.state ~= "open" then return transaction.failure("INVALID_STATE", "thread is closed") end
    local context, context_error = authority.context(tx, event.thread_id, event.context)
    if not context then return context_error or transaction.failure("INVALID_ARGUMENT", "invalid context") end
    local scope = "approval/" .. actor
    if decoded.kind == "message" then
        return authority.project_message(tx, head, actor, decoded.body, context, scope, event.event_id)
    end
    return authority.commit_keyed(tx, head, actor, "bee", decoded, context, scope, event.event_id)
end
return M

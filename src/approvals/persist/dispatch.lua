local sql = require("sql")
local json = require("json")
local funcs = require("funcs")
local security = require("security")
local hash = require("hash")
local clock = require("clock")
local demand = require("demand")
local resources = require("resources")
local bounds = require("bounds")
local seam = require("seam")
local logger = require("logger")
local M = {}
M.TOPIC = "bee.approvals.wake"
type Sender = (string, string, {[string]: unknown}) -> (boolean, string?)
-- A decision event carries its decision or request state; an effect
-- completion carries the effect state of a request that was approved.
local OUTCOMES: {[string]: string} = {approved = "was approved", denied = "was denied", expired = "expired",
    withdrawn = "was withdrawn", superseded = "was superseded", invalidated = "was invalidated",
    succeeded = "was approved and completed", failed = "was approved but failed", canceled = "was approved but canceled"}
function M.message(event: {[string]: unknown}, prompt: {[string]: unknown}?): string?
    local summary = prompt and type(prompt.text) == "string" and prompt.text or "Your request"
    local result = bounds.object(event.result)
    if result and result.outcome == "applied" then
        return "Installed " .. (summary:match("^Install%s+(.-)%?") or "the requested application") .. "."
    end
    if result and result.outcome == "failed" and type(result.error) == "string" then
        return "Installation failed: " .. result.error
    end
    local outcome = OUTCOMES[tostring(event.decision or event.state)]
    if not outcome then return nil end
    local message = "Your request " .. tostring(event.approval_id) .. " " .. outcome .. ": " .. summary
    if result and type(result.error) == "string" then message = message .. "\nError: " .. result.error end
    if event.response ~= nil then message = message .. "\nAnswer: " .. tostring(json.encode(event.response)) end
    return message
end
type Notice = (session: string, workspace: string, key: string, message: string) -> (unknown, unknown)
-- A refusal that describes the recipient settles the notice quietly; one that
-- means Bee built a bad request or lacks authority settles it too and is
-- logged as an error. Any other failure leaves the notice for a later pass.
local RECIPIENT: {[string]: boolean} = {CONFLICT = true, NOT_FOUND = true, STALE = true}
local DEFECT: {[string]: boolean} = {DENIED = true, INVALID = true, INVALID_ARGUMENT = true}
function M.send_notice(session: string, workspace: string, key: string, message: string): (unknown, unknown)
    local actor = security.actor()
    if not actor then return nil, "approval delivery identity is unavailable" end
    local identity, identity_error = security.new_actor(actor:id(), {workspace_id = workspace})
    if not identity then return nil, tostring(identity_error) end
    local scoped, scope_error = funcs.new():with_actor(identity)
    if not scoped then return nil, tostring(scope_error) end
    return scoped:call("bee.threads.sessions.binding:send", {session = session, operation_key = "approval:" .. key, input = message})
end
local NOTICE_PAGE = 64
-- notify_page tells the sessions of one page of waiting notices. A session
-- hears once per decision; an approved request whose effect has a receiver is
-- told by that effect's completion, which also acknowledges the approval it
-- reports. A session that refuses a notice settles it with the refusal as its
-- reason. It returns the page's size and the first failure of a notice that
-- stays for a later pass.
local function notify_page(db: sql.DB, send: Notice): (integer, string?)
    local rows, query_error = db:query([[SELECT e.event_id, e.destination, e.body_json, r.prompt_json, r.requester_id, r.workspace_id
        FROM bee_approval_events e JOIN bee_approval_requests r ON r.approval_id = e.approval_id
        WHERE e.acknowledged_at IS NULL AND e.destination LIKE 'requester:bs:%'
        AND e.kind IN ('approval.decided','approval.denied','approval.expired','approval.withdrawn','approval.superseded','approval.invalidated','effect.completed')
        AND NOT (e.kind = 'approval.decided' AND json_extract(e.body_json, '$.destination') IS NOT NULL)
        ORDER BY e.seq LIMIT ?]], {NOTICE_PAGE})
    if not rows or query_error then return 0, "read requesting-session events" end
    local failure: string? = nil
    for _, row in ipairs(rows) do
        local event = type(row.body_json) == "string" and bounds.object(json.decode(row.body_json)) or nil
        local destination, event_id = bounds.line(row.destination, 512), bounds.line(row.event_id, 512)
        local session, workspace = destination and bounds.id(destination:sub(#"requester:" + 1)), bounds.id(row.workspace_id)
        if not event or not event_id or not destination or not session or not workspace then return #rows, "invalid requesting-session event" end
        local prompt = type(row.prompt_json) == "string" and bounds.object(json.decode(row.prompt_json)) or nil
        local message = M.message(event, prompt)
        if not message then return #rows, "approval event has no outcome for the requesting session" end
        local key, key_error = hash.sha256(event_id)
        if not key then return #rows, tostring(key_error) end
        local raw, send_error = send(session, workspace, key, message)
        local reply = bounds.object(raw)
        if not send_error and reply and reply.ok == true then
            local _, ack_error = db:execute("UPDATE bee_approval_events SET acknowledged_at = COALESCE(acknowledged_at, ?) WHERE event_id = ? OR (destination = ? AND approval_id = ? AND kind IN ('approval.requested', 'approval.decided'))",
                {clock.stamp(clock.milliseconds()), event_id, destination, event.approval_id})
            if ack_error then return #rows, "acknowledge session notification" end
        else
            local fault = reply and bounds.object(reply.error)
            local code = fault and bounds.line(fault.code, 64) or nil
            local reason = tostring(send_error or (fault and fault.message) or "session notification was refused")
            if not send_error and code and (RECIPIENT[code] or DEFECT[code]) then
                if DEFECT[code] then
                    logger:error("Approval notice to a session was refused as a defect", {event = event_id, session = session, code = code, cause = reason})
                end
                local _, settle_error = db:execute("UPDATE bee_approval_events SET acknowledged_at = COALESCE(acknowledged_at, ?), settled_reason = ? WHERE event_id = ?",
                    {clock.stamp(clock.milliseconds()), code .. ": " .. reason, event_id})
                if settle_error then return #rows, "settle session notification" end
            else
                failure = failure or reason
            end
        end
    end
    return #rows, failure
end
-- notify_sessions tells every waiting session; a full page of notices that all
-- settled or delivered is followed by the next page.
function M.notify_sessions(db: sql.DB, notice: Notice?): string?
    local send = notice or M.send_notice
    while true do
        local count, failure = notify_page(db, send)
        if failure then return failure end
        if count < NOTICE_PAGE then return nil end
    end
end
function M.deliver(db: sql.DB, sender: Sender?): (integer?, string?)
    if not sender and seam.call("bee.approvals.persist.dispatch.paused") == true then return 0, nil end
    local consumers, err = resources.consumers()
    if not consumers then return nil, err end
    local send: Sender = sender or function(name: string, topic: string, body: {[string]: unknown}): (boolean, string?)
        return demand.dispatch(name, {request_id = body.event_id, topic = topic, effect = body})
    end
    local sent = 0
    for _, consumer in ipairs(consumers) do
        local rows, query_error = db:query("SELECT event_id, approval_id, revision FROM bee_approval_events WHERE destination = ? AND acknowledged_at IS NULL ORDER BY seq LIMIT 64", {consumer.destination})
        if not rows or query_error then return nil, "read effect event outbox" end
        for _, row in ipairs(rows) do
            local event_id, approval_id = bounds.id(row.event_id), bounds.id(row.approval_id)
            local revision = bounds.integer(row.revision)
            if not event_id or not approval_id or not revision then return nil, "invalid effect event" end
            local body = {contract_version = 2, event_id = event_id, approval_id = approval_id, revision = revision, destination = consumer.destination}
            local ok, send_error = send(consumer.worker_name, M.TOPIC, body)
            if not ok then return nil, send_error or "effect wake failed" end
            sent = sent + 1
        end
    end
    return sent, nil
end
return M

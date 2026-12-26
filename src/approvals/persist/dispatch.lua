-- MIT. Tells an agent session what became of a request it asked for. The
-- outcome owed is a mark on the request, written with the change it tells of;
-- a repeated send carries the same operation key, so a session hears it once.
local sql = require("sql")
local json = require("json")
local funcs = require("funcs")
local security = require("security")
local hash = require("hash")
local logger = require("logger")
local bounds = require("bounds")
local store = require("store")
local M = {}
-- An approved request whose work is done is worded by its outcome.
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
-- that refuses a notice settles it. It returns the page's size and the first
-- failure of a notice that stays for a later pass.
local function notify_page(db: sql.DB, send: Notice): (integer, string?)
    local rows, read_error = store.notices(db, NOTICE_PAGE)
    if not rows then return 0, read_error end
    local failure: string? = nil
    for _, raw in ipairs(rows) do
        local row = bounds.object(raw)
        local id, revision = row and bounds.id(row.approval_id), row and bounds.integer(row.notice_revision)
        local session, workspace = row and bounds.id(row.requesting_session), row and bounds.id(row.workspace_id)
        if not row or not id or not revision or not session or not workspace then return #rows, "invalid approval notice" end
        local function stored(key: string): unknown return type(row[key]) == "string" and json.decode(row[key]) or nil end
        local message = M.message({approval_id = id, decision = row.effect_state == nil and row.decision or nil, state = row.effect_state or row.state,
            response = stored("response_json"), result = stored("effect_result_json")}, bounds.object(stored("prompt_json")))
        if not message then return #rows, "approval has no outcome for the requesting session" end
        local key, key_error = hash.sha256(id .. ":" .. tostring(revision))
        if not key then return #rows, tostring(key_error) end
        local answer, send_error = send(session, workspace, key, message)
        local reply = bounds.object(answer)
        local fault = reply and bounds.object(reply.error)
        local code = fault and bounds.line(fault.code, 64) or nil
        local reason = tostring(send_error or (fault and fault.message) or "session notification was refused")
        local told = not send_error and reply ~= nil and reply.ok == true
        if not send_error and code and DEFECT[code] then
            logger:error("Approval notice to a session was refused as a defect", {approval_id = id, session = session, code = code, cause = reason})
        end
        if told or (not send_error and code and (RECIPIENT[code] or DEFECT[code])) then
            local settle_error = store.noticed(db, id, revision)
            if settle_error then return #rows, settle_error end
        else failure = failure or reason end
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
return M

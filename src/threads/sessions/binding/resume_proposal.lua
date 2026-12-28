-- MIT. An autonomous MCP caller resumes an existing host conversation only
-- after the person approved that exact conversation in Needs you.
local sql = require("sql")
local funcs = require("funcs")
local hash = require("hash")
local bounds = require("bounds")
local canonical = require("canonical")
local clock = require("clock")
local database = require("database")
local transaction = require("transaction")
local ask = require("ask")
local outcome = require("outcome")
local M = {}
M.REF = "bee.threads.sessions:resume"
M.REVISION = "1"
M.POLICY = "session-resume"
type Object = {[string]: unknown}
type Target = {
    workspace_id: string,
    requester: string,
    definition: string,
    resume_ref: string,
    account: string?,
    profile: Object?,
    workdir: Object?,
}
type ProposalReceipt = {
    status: "approval_required",
    approval_id: string,
    definition: string,
    resume_ref: string,
    summary: string,
}
local function payload_of(target: Target): Object
    return {workspace_id = target.workspace_id, requester = target.requester, definition = target.definition, resume_ref = target.resume_ref,
        account = target.account, profile = target.profile, workdir = target.workdir}
end
function M.prompt(target: Target): string
    local parts: {string} = {
        "Resume existing conversation " .. target.resume_ref .. " in " .. target.definition .. "?",
        "Requested by: " .. target.requester,
        "Workspace: " .. target.workspace_id,
    }
    if target.account then parts[#parts + 1] = "Account: " .. target.account end
    return table.concat(parts, "\n")
end
-- propose asks as the caller itself; the same payload asks once.
local function propose(workspace_id: string, ref: string, payload: Object, text: string, origin: Object?): (string?, string?, string?)
    local digest, digest_error = canonical.digest({ref = ref, payload = payload})
    if not digest then return nil, "INVALID", tostring(digest_error) end
    local view, err, code = ask.call(function(operation: string, request: Object): (unknown, unknown) return funcs.call(operation, request) end, "request", {
        workspace_id = workspace_id, idempotency_key = "session-resume:" .. digest, request_kind = "permission", policy = M.POLICY,
        proposal = {kind = "operation", ref = ref, revision = M.REVISION, payload = payload}, prompt = {text = text}, origin = origin})
    local approval_id = view and bounds.id(view.approval_id)
    if not approval_id then return nil, code or "UNAVAILABLE", err or "approval authority omitted approval_id" end
    return approval_id, nil, nil
end
-- spend uses the person's approval of this exact payload for one operation;
-- the same operation spends it once.
local function spend(workspace_id: string, requester: string, ref: string, payload: Object, approval_id: string, operation_key: string): (boolean, string?, string?)
    local db, open_error = database.open()
    if not db then return false, "UNAVAILABLE", open_error end
    local spent = transaction.release(db, "resume approval", transaction.write(db, "resume approval", function(tx: sql.Transaction): transaction.Result
        local decision, refused = outcome.spend(tx, approval_id, workspace_id, requester, "session-resume-open:" .. assert(hash.sha256(operation_key)), clock.milliseconds())
        if not decision then
            local code, message = tostring(refused):match("^([A-Z_]+): (.*)$")
            return transaction.failure(code or "UNAVAILABLE", message or tostring(refused))
        end
        if decision.proposal.ref ~= ref or canonical.encode(decision.proposal.payload) ~= canonical.encode(payload) then
            return transaction.failure("CONFLICT", "requested conversation resume differs from the approved Needs-you request")
        end
        return transaction.success(true, false)
    end))
    return spent.ok, spent.code, spent.message
end
function M.propose(target: Target): (ProposalReceipt?, string?, string?)
    local text = M.prompt(target)
    local approval_id, code, err = propose(target.workspace_id, M.REF, payload_of(target), text)
    if not approval_id then return nil, code, err end
    return {status = "approval_required", approval_id = approval_id, definition = target.definition, resume_ref = target.resume_ref, summary = text}, nil, nil
end
function M.consume(target: Target, approval_id: string, operation_key: string): (boolean, string?, string?)
    return spend(target.workspace_id, target.requester, M.REF, payload_of(target), approval_id, operation_key)
end
-- A Wider restart is a session that starts again and may then do more than
-- its last approved start: more is what the person reads.
M.WIDER = "bee.threads.sessions:wider_restart"
M.MAX_LISTED = 20
type Wider = {workspace_id: string, requester: string, session: string, attempt_id: string, title: string, more: {string}}
local function wider_payload(target: Wider): Object
    return {session = target.session, attempt_id = target.attempt_id, more = target.more}
end
function M.propose_wider(target: Wider): (string?, string?, string?)
    local lines: {string} = {"Restart " .. target.title .. " with more rights than you approved for it?", "It may now also:"}
    for index, power in ipairs(target.more) do
        if index > M.MAX_LISTED then lines[#lines + 1] = "and " .. tostring(#target.more - M.MAX_LISTED) .. " more"; break end
        lines[#lines + 1] = "- " .. power
    end
    return propose(target.workspace_id, M.WIDER, wider_payload(target), table.concat(lines, "\n"), {session_id = target.session})
end
function M.consume_wider(target: Wider, approval_id: string, operation_key: string): (boolean, string?, string?)
    return spend(target.workspace_id, target.requester, M.WIDER, wider_payload(target), approval_id, operation_key)
end
return M

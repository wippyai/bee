-- MIT. Exact-target Needs-you approval flow for autonomous MCP callers
-- resuming an existing host conversation through session_open.
local funcs = require("funcs")
local hash = require("hash")
local security = require("security")
local bounds = require("bounds")
local canonical = require("canonical")
local M = {}

M.REF = "bee.threads.sessions:resume"
M.REVISION = "1"
M.OWNER_ACTOR = "bee.sessions.resume.owner"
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

local function call_approval(method: string, request: Object, workspace_id: string): (Object?, string?, string?, Object?)
    local owner, actor_error = security.new_actor(M.OWNER_ACTOR, {workspace_id = workspace_id, actor_kind = "bee_owner"})
    if not owner then return nil, "UNAVAILABLE", tostring(actor_error or "resume approval owner unavailable"), nil end
    local executor, exec_error = funcs.new():with_actor(owner)
    if not executor then return nil, "UNAVAILABLE", tostring(exec_error or "resume approval executor unavailable"), nil end
    local raw, call_error = executor:call("bee.approvals.binding:" .. method, request)
    local reply = bounds.object(raw)
    if call_error or not reply then
        return nil, "UNAVAILABLE", tostring(call_error or "approval authority unavailable"), nil
    end
    if reply.ok ~= true then
        local fault = bounds.object(reply.error)
        local code = fault and bounds.id(fault.code) or "UNAVAILABLE"
        local message = fault and bounds.text(fault.message, 4096) or "approval authority refused"
        return nil, code, message, reply
    end
    local value = bounds.object(reply.value)
    if not value then return nil, "UNAVAILABLE", "approval authority returned malformed data", reply end
    return value, nil, nil, reply
end

local function canonical_payload(target: Target): (Object?, string?, string?)
    local payload: Object = {
        workspace_id = target.workspace_id,
        requester = target.requester,
        definition = target.definition,
        resume_ref = target.resume_ref,
    }
    if target.account ~= nil then payload.account = target.account end
    if target.profile ~= nil then payload.profile = target.profile end
    if target.workdir ~= nil then payload.workdir = target.workdir end
    local encoded, encode_error = canonical.encode(payload)
    if not encoded then return nil, nil, tostring(encode_error or "encode resume proposal") end
    local digest, hash_error = hash.sha256(encoded)
    if not digest or hash_error then return nil, nil, tostring(hash_error or "hash resume proposal") end
    return payload, encoded, digest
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

-- propose submits (or deduplicates) a Needs-you permission request bound to
-- the exact (workspace, requester, definition, resume_ref, account, profile, workdir).
function M.propose(target: Target): (ProposalReceipt?, string?, string?)
    local payload, _, digest = canonical_payload(target)
    if not payload or not digest then return nil, "INVALID", tostring(digest) end
    local text = M.prompt(target)
    local key = "session-resume:" .. digest
    local origin: Object? = nil
    if target.requester:match("^bs:") then origin = {session_id = target.requester} end
    local view, code, err = call_approval("request", {
        workspace_id = target.workspace_id,
        idempotency_key = key,
        request_kind = "permission",
        policy = M.POLICY,
        origin = origin,
        proposal = {kind = "operation", ref = M.REF, revision = M.REVISION, payload = payload},
        prompt = {text = text},
    }, target.workspace_id)
    if not view then return nil, code or "UNAVAILABLE", err or "resume approval request failed" end
    local approval_id = bounds.id(view.approval_id)
    if not approval_id then return nil, "UNAVAILABLE", "approval authority omitted approval_id" end
    return {
        status = "approval_required",
        approval_id = approval_id,
        definition = target.definition,
        resume_ref = target.resume_ref,
        summary = text,
    }, nil, nil
end

-- consume verifies that approval_id is an approved Needs-you decision for the
-- exact target and consumes it once under operation_key.
function M.consume(target: Target, approval_id: string, operation_key: string): (boolean, string?, string?)
    local _, expected_encoded, digest = canonical_payload(target)
    if not expected_encoded or not digest then return false, "INVALID", tostring(digest) end
    local view, read_code, read_err = call_approval("read", {approval_id = approval_id}, target.workspace_id)
    if not view then return false, read_code or "NOT_FOUND", read_err or "approval request not found" end
    if view.workspace_id ~= target.workspace_id then
        return false, "DENIED", "approval belongs to another workspace"
    end
    local proposal = bounds.object(view.proposal)
    if not proposal or proposal.kind ~= "operation" or proposal.ref ~= M.REF or proposal.revision ~= M.REVISION then
        return false, "DENIED", "approval is not a conversation resume decision"
    end
    local recorded_encoded = canonical.encode(proposal.payload)
    if not recorded_encoded or recorded_encoded ~= expected_encoded then
        return false, "CONFLICT", "requested conversation resume differs from the approved Needs-you request"
    end
    if view.state == "pending" then
        return false, "CONFLICT", "conversation resume approval is still pending in Needs you"
    end
    if view.state ~= "decided" or view.decision ~= "approved" then
        return false, "DENIED", "conversation resume request was not approved (" .. tostring(view.decision or view.state) .. ")"
    end
    local op_digest, op_error = hash.sha256(operation_key)
    if not op_digest or op_error then return false, "UNAVAILABLE", "cannot derive resume effect key" end
    local effect: Object = {
        approval_id = approval_id,
        proposal_digest = view.proposal_digest,
        effect_key = "session-resume-open:" .. op_digest,
        owner_incarnation = view.owner_incarnation,
    }
    local consumed, consume_code, consume_err, refusal = call_approval("consume", effect, target.workspace_id)
    if not consumed and consume_code == "REVALIDATE" then
        local evidence = refusal and bounds.object(refusal.value)
        local current = evidence and bounds.integer(evidence.current_incarnation)
        if not current then return false, "UNAVAILABLE", "approval authority incarnation is unavailable" end
        local checked, reval_code, reval_err = call_approval("revalidate", {
            approval_id = approval_id,
            proposal_digest = view.proposal_digest,
            owner_incarnation = current,
        }, target.workspace_id)
        if not checked then return false, reval_code or "DENIED", reval_err or "approval revalidation failed" end
        effect.owner_incarnation = current
        consumed, consume_code, consume_err = call_approval("consume", effect, target.workspace_id)
    end
    if not consumed then
        return false, consume_code or "CONFLICT", consume_err or "approval could not be consumed"
    end
    return true, nil, nil
end

return M

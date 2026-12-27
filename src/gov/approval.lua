-- SPDX-License-Identifier: MIT
-- The person's approval of an install: propose files one request for an exact
-- review and generation; decided writes the install row inside the
-- transaction that records the person's answer.
local funcs = require("funcs")
local hash = require("hash")
local bounds = require("bounds")
local admission = require("admission")
local store = require("store")
local ended = require("ended")

local M = {}

local REQUEST = "bee.approvals.binding:request"
local READ = "bee.approvals.binding:read"
local END_REQUEST = "bee.approvals.binding:end_request"
local ESTABLISH_REF = "bee.gov:establish-overlay"

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type Proposal = {slot: admission.Slot, expected_generation: integer, artifact: string, review: admission.Review}
type Outcome = {install: store.InstallRow, phase: "waiting for you" | "installed" | "left out" | "removed"}
type ProposeOptions = {
    policy: string?, prev_review: admission.Review?, requesting_session: string?,
    executor: funcs.Executor?, lease: store.SlotLease?,
    now_ms: store.ClockSource?, ttl_ms: integer?,
}

local function request_key(slot: admission.Slot, generation: integer, review_digest: string): string
    return "gov:" .. assert(hash.sha256(slot.workspace .. "\0" .. slot.name .. "\0" .. tostring(generation) .. "\0" .. review_digest))
end

local function build_approval_payload(review: admission.Review, review_digest: string, target_generation: integer, prev_review: admission.Review?): (Object, string)
    local payload: Object = {
        workspace_id = review.slot.workspace, overlay_owner = review.owner,
        source_node = review.origin.node, source_workspace = review.slot.name,
        version = review.origin.version, artifact_digest = review.artifact,
        install_generation = target_generation,
        title = review.title, maker = review.origin.maker,
    }
    if #review.drivers > 0 then payload.subject = "driver"
    elseif review.replaces and #review.replaces > 0 then payload.subject = "self_edit"; payload.replaces = review.replaces end
    if review.capability_lines and #review.capability_lines > 0 then
        payload.resolved_capabilities = review.capability_lines
        local held: {[string]: boolean} = {}
        for _, line in ipairs(prev_review and prev_review.capability_lines or {}) do held[line] = true end
        local added: {string} = {}
        for _, line in ipairs(review.capability_lines) do
            if not held[line] then added[#added + 1] = line end
        end
        payload.permission_changes = added
    end
    if #review.migrations > 0 then
        local rows: {Object} = {}
        for _, m in ipairs(review.migrations) do rows[#rows + 1] = {id = m.id, target_db = m.database} end
        payload.migrations = rows
    end
    if prev_review then payload.grant_predecessor_digest = prev_review.artifact end
    local subject = (#review.drivers > 0 and ("agent driver " .. review.slot.name)) or review.title
    local extra = ""
    if review.executables and #review.executables > 0 then
        extra = " It runs " .. table.concat(review.executables, ", ") .. " with your user's access."
    end
    if review.reads and #review.reads > 0 then
        extra = extra .. " It reads " .. table.concat(review.reads, ", ") .. " in your home folder."
    end
    if review.capability_lines and #review.capability_lines > 0 then
        extra = extra .. " Permissions: " .. table.concat(review.capability_lines, "; ") .. "."
    end
    if #review.migrations > 0 then
        local names: {string} = {}
        for _, m in ipairs(review.migrations) do names[#names + 1] = m.id .. " on " .. m.database end
        extra = extra .. " It runs " .. tostring(#review.migrations) .. " database migration(s): " .. table.concat(names, ", ") .. "."
    end
    local prompt = "Install " .. subject .. " " .. review.origin.version .. "?" .. extra
        .. " Applies to this exact version in this workspace until replaced or removed."
    return {kind = "operation", ref = ESTABLISH_REF, revision = review_digest,
        input_digest = review_digest, payload = payload}, prompt
end

function M.validate_proposal(proposal: Proposal): (admission.Review?, string?, integer?, Refusal?)
    local slot = bounds.object(proposal and proposal.slot)
    local exp_gen = bounds.integer(proposal and proposal.expected_generation)
    local art_dig = bounds.digest_hex(proposal and proposal.artifact)
    if not slot or not bounds.id(slot.workspace) or not bounds.id(slot.name) or not exp_gen or exp_gen < 0 or not art_dig then
        return nil, nil, nil, admission.refusal("INVALID", nil, "install proposal is malformed")
    end
    local rev, rerr = admission.decode_review(proposal.review)
    if not rev then return nil, nil, nil, rerr or admission.refusal("INVALID", tostring(slot.name), "proposal review is malformed") end
    if not admission.review_matches_slot(rev, {workspace = tostring(slot.workspace), name = tostring(slot.name)}, art_dig) then
        return nil, nil, nil, admission.refusal("INVALID", tostring(slot.name), "proposal review does not match slot or artifact")
    end
    local _, review_digest, enc_err = admission.encode_review(rev)
    if not review_digest then return nil, nil, nil, enc_err end
    return rev, review_digest, exp_gen, nil
end

local function call_rpc(exec: funcs.Executor, endpoint: string, req: Object, err_target: string,
    default_code: string, default_msg: string): (Object?, Refusal?)
    local raw, cerr = exec:call(endpoint, req)
    local rep = bounds.object(raw)
    if cerr or not rep then
        return nil, admission.refusal("UNAVAILABLE", err_target, tostring(cerr or default_msg))
    end
    if rep.ok ~= true then
        local fault = bounds.object(rep.error)
        local code = fault and type(fault.code) == "string" and (fault.code :: string) or default_code
        return nil, admission.refusal(code, err_target, tostring(fault and fault.message or default_msg))
    end
    return rep, nil
end

-- supersede ends a request a newer choice replaced. The row that named it has
-- moved on, so an answer that arrives first is refused by decided.
function M.supersede(approval_id: string, reason: string, executor: funcs.Executor?): (boolean, Refusal?)
    local exec = executor or funcs.new()
    local rep, err = call_rpc(exec, READ, {approval_id = approval_id}, approval_id, "UNAVAILABLE", "cannot read approval")
    local view = rep and bounds.object(rep.value) or nil
    if not view then return false, err or admission.refusal("INVALID", approval_id, "approval authority view is malformed") end
    if view.state ~= "pending" then return true, nil end
    local closed, end_error = call_rpc(exec, END_REQUEST, {
        approval_id = approval_id, expected_revision = view.revision,
        proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest,
        outcome = "superseded", reason = reason,
    }, approval_id, "UNAVAILABLE", "cannot end superseded approval")
    return closed ~= nil, end_error
end

-- propose files one request for the exact review at the next generation and
-- records it as the slot's wanted choice; the same proposal waits on the
-- request it already filed.
function M.propose(proposal: Proposal, opts: ProposeOptions?): (Outcome?, Refusal?)
    local rev, review_digest, exp_gen, verr = M.validate_proposal(proposal)
    if not rev or not review_digest or not exp_gen then return nil, verr end
    local cfg = opts or {}
    local exec = cfg.executor or funcs.new()
    local slot = proposal.slot
    local out, err = store.with_slot_lock(slot, "propose", {lease = cfg.lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms},
        function(lease: store.SlotLease): (Outcome?, Refusal?)
            local current, gerr = store.get_install(slot)
            if gerr then return nil, gerr end
            if (current and current.generation or 0) ~= exp_gen then
                return nil, admission.refusal("CONFLICT", slot.name, "install generation changed before filing approval")
            end
            if current and current.approval_id and current.wanted_digest == proposal.artifact and current.review and not current.review_malformed then
                local stored = admission.decode_review(current.review)
                if stored and admission.review_equal(stored, rev) then return {install = current, phase = "waiting for you"}, nil end
            end
            local generation = exp_gen + 1
            local appr_proposal, prompt = build_approval_payload(rev, review_digest, generation, cfg.prev_review)
            local rep, req_err = call_rpc(exec, REQUEST, {
                workspace_id = slot.workspace, idempotency_key = request_key(slot, generation, review_digest),
                request_kind = "permission", policy = cfg.policy or "workspace-application-delivery",
                proposal = appr_proposal, contract_version = 2,
                origin = cfg.requesting_session and {session_id = cfg.requesting_session} or nil,
                prompt = {text = prompt},
            }, slot.name, "APPROVAL_FAILED", "approval owner refused request")
            local val = rep and bounds.object(rep.value) or nil
            local aid = val and bounds.id(val.approval_id) or nil
            if not aid then
                return nil, admission.refusal("APPROVAL_FAILED", slot.name, req_err and req_err.message or "approval owner refused request")
            end
            local updated, cas_err = store.cas_install(slot, exp_gen, {
                wanted_digest = proposal.artifact, set_wanted = true,
                approval_id = aid, set_approval = true,
                review = rev, set_review = true,
                problem = nil, set_problem = true,
            }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms})
            if not updated then
                M.supersede(aid, "superseded", exec)
                return nil, cas_err
            end
            if current and current.approval_id and current.approval_id ~= aid then M.supersede(current.approval_id, "superseded", exec) end
            return {install = updated, phase = "waiting for you"}, nil
        end)
    return out :: Outcome?, err
end

-- decided writes what the person's answer means for the slot. An approval
-- authorizes the generation and review it named, or is refused when the slot
-- has moved on; any other ending returns the slot to what is installed.
function M.decided(rows: store.ApprovalRows, request: ended.Ended): string?
    local payload = request.payload
    if request.outcome ~= "approved" then
        return rows.close(request.approval_id, admission.refusal("DENIED", bounds.id(payload.source_workspace),
            "installation approval " .. request.outcome, "propose installation again"))
    end
    local workspace, name = bounds.id(payload.workspace_id), bounds.id(payload.source_workspace)
    local generation = bounds.integer(payload.install_generation)
    if not workspace or workspace ~= request.workspace_id or not name or not generation or not request.input_digest then
        return "INVALID_STATE: the installation request is malformed"
    end
    return rows.approve(request.approval_id, {workspace = workspace, name = name}, generation, request.input_digest)
end

return M

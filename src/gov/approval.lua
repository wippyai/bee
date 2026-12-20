-- SPDX-License-Identifier: MIT
-- Single isolated bridge to src/approvals for Part 1. Two commits (approvals
-- decision + gov_install generation-checked update) are fenced by expected_generation.
local funcs = require("funcs")
local bounds = require("bounds")
local canonical = require("canonical")
local admission = require("admission")
local store = require("store")

local M = {}

local REQUEST = "bee.approvals.binding:request"
local READ = "bee.approvals.binding:read"
local EFFECT = "bee.approvals.binding:effect"

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type Proposal = {slot: admission.Slot, expected_generation: integer, artifact: string, review: admission.Review}
type Outcome = {install: store.InstallRow, phase: "waiting for you" | "installed" | "left out" | "removed"}

local function build_approval_payload(review: admission.Review, review_digest: string, prev_review: admission.Review?): (Object, string)
    local payload: Object = {
        workspace_id = review.slot.workspace, overlay_owner = review.owner,
        source_node = review.origin.node, source_workspace = review.slot.name,
        version = review.origin.version, artifact_digest = review.artifact,
        title = review.title, maker = review.origin.maker,
    }
    if #review.drivers > 0 then payload.subject = "driver"
    elseif review.replaces and #review.replaces > 0 then payload.subject = "self_edit"; payload.replaces = review.replaces end
    if review.capability_lines and #review.capability_lines > 0 then
        payload.resolved_capabilities = review.capability_lines
        payload.permission_changes = review.capability_lines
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
    return {kind = "operation", ref = "bee.gov:establish-overlay", revision = review_digest,
        input_digest = review_digest, payload = payload}, prompt
end

-- Single approval exchange function: files a request (approval_id == nil) or
-- settles/checks a pending request (approval_id ~= nil), fenced by generation.
function M.exchange(proposal: Proposal, approval_id: string?, opts: {
    policy: string?, prev_review: admission.Review?, requesting_session: string?, executor: funcs.Executor?,
}?): (Outcome?, Refusal?)
    local cfg = opts or {}
    local exec = cfg.executor or funcs.new()
    local _, review_digest, enc_err = admission.encode_review(proposal.review)
    if not review_digest then return nil, enc_err end
    local effect_key = "gov:" .. proposal.slot.workspace .. ":" .. proposal.slot.name .. ":" .. tostring(proposal.expected_generation) .. ":" .. review_digest:sub(1, 16)

    if approval_id == nil then
        local current, gerr = store.get_install(proposal.slot)
        if gerr then return nil, gerr end
        local cur_gen = current and current.generation or 0
        if cur_gen ~= proposal.expected_generation then
            return nil, admission.refusal("CONFLICT", proposal.slot.name, "install generation changed before filing approval")
        end
        local appr_proposal, prompt = build_approval_payload(proposal.review, review_digest, cfg.prev_review)
        local raw, cerr = exec:call(REQUEST, {
            workspace_id = proposal.slot.workspace, idempotency_key = effect_key,
            request_kind = "permission", policy = cfg.policy or "workspace-application-delivery",
            proposal = appr_proposal, contract_version = 2,
            continuation = {destination = "gov.activation", effect_id = effect_key, context = {}},
            origin = cfg.requesting_session and {session_id = cfg.requesting_session} or nil,
            prompt = {text = prompt},
        })
        local rep = bounds.object(raw)
        local val = rep and rep.ok == true and bounds.object(rep.value) or nil
        local aid = val and bounds.id(val.approval_id) or nil
        if cerr or not aid then
            local fault = rep and bounds.object(rep.error) or nil
            return nil, admission.refusal("APPROVAL_FAILED", proposal.slot.name,
                tostring(cerr or (fault and fault.message) or "approval owner refused request"))
        end
        local updated, cas_err = store.cas_install(proposal.slot, proposal.expected_generation, {
            wanted_digest = proposal.artifact, set_wanted = true,
            approval_id = aid, set_approval = true,
            review = proposal.review, set_review = true,
            problem = nil, set_problem = true,
        })
        if not updated then return nil, cas_err end
        return {install = updated, phase = "waiting for you"}, nil
    end

    -- Check or claim an existing approval, fenced by generation and approval_id.
    local current, gerr = store.get_install(proposal.slot)
    if gerr then return nil, gerr end
    if not current or current.generation ~= proposal.expected_generation or current.approval_id ~= approval_id then
        return nil, admission.refusal("CONFLICT", proposal.slot.name, "stale approval does not match current install generation")
    end
    local raw, cerr = exec:call(READ, {approval_id = approval_id})
    local rep = bounds.object(raw)
    local view = rep and rep.ok == true and bounds.object(rep.value) or nil
    if cerr or not view then
        return nil, admission.refusal("UNAVAILABLE", approval_id, tostring(cerr or "cannot read approval"))
    end
    if view.state == "pending" then return {install = current, phase = "waiting for you"}, nil end
    if view.state == "decided" and view.decision == "approved" then
        if view.consumed_effect == nil then
            local c_raw, c_err = exec:call(EFFECT, {operation = "claim", approval_id = approval_id,
                proposal_digest = view.proposal_digest, effect_key = effect_key, owner_incarnation = view.owner_incarnation})
            local c_rep = bounds.object(c_raw)
            if c_err or not c_rep or c_rep.ok ~= true then
                return nil, admission.refusal("APPROVAL_CLAIM_FAILED", approval_id, tostring(c_err or "could not claim approval"))
            end
        end
        return {install = current, phase = "installed"}, nil
    end
    exec:call(EFFECT, {operation = "complete", approval_id = approval_id, proposal_digest = view.proposal_digest, result = {closed = true}})
    local reason = view.state == "decided" and "denied" or tostring(view.state)
    local prob = admission.refusal("DENIED", proposal.slot.name, "installation approval " .. reason, "propose installation again")
    local updated = store.cas_install(proposal.slot, current.generation, {
        wanted_digest = current.applied_digest, set_wanted = true,
        approval_id = nil, set_approval = true,
        problem = prob, set_problem = true, bump_generation = false,
    })
    return {install = updated or current, phase = "left out"}, nil
end

function M.complete(approval_id: string, result: Object, executor: funcs.Executor?)
    local exec = executor or funcs.new()
    local raw = exec:call(READ, {approval_id = approval_id})
    local view = bounds.object(raw) and bounds.object((raw :: Object).value) or nil
    if view and view.proposal_digest then
        exec:call(EFFECT, {operation = "complete", approval_id = approval_id, proposal_digest = view.proposal_digest, result = result})
    end
end

return M

-- SPDX-License-Identifier: MIT
-- Single isolated bridge to src/approvals for Part 1. Two commits (approvals
-- decision + gov_install generation-checked update) are fenced by expected_generation
-- and cross-process slot lease without holding a DB write lock across RPCs.
local funcs = require("funcs")
local hash = require("hash")
local bounds = require("bounds")
local admission = require("admission")
local store = require("store")

local M = {}

local REQUEST = "bee.approvals.binding:request"
local READ = "bee.approvals.binding:read"
local EFFECT = "bee.approvals.binding:effect"
local END_REQUEST = "bee.approvals.binding:end_request"
local EFFECT_QUEUE = "bee.approvals.binding:effect_queue"
local EVENTS = "bee.approvals.binding:events"
local GRANT = "bee.approvals.binding:grant"
local DESTINATION = "gov.activation"
local ESTABLISH_REF = "bee.gov:establish-overlay"

local VALID_STATES: {[string]: boolean} = {
    pending = true, decided = true, expired = true,
    withdrawn = true, superseded = true, invalidated = true,
}

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type Proposal = {slot: admission.Slot, expected_generation: integer, artifact: string, review: admission.Review}
type Outcome = {install: store.InstallRow, phase: "waiting for you" | "installed" | "left out" | "removed"}
type ExchangeOptions = {
    policy: string?, prev_review: admission.Review?, requesting_session: string?,
    executor: funcs.Executor?, lease: store.SlotLease?,
    now_ms: store.ClockSource?, ttl_ms: integer?,
    before_effect: ((string, store.SlotLease) -> ())?,
}

function M.effect_key(slot: admission.Slot, target_generation: integer, review_digest: string): string
    local raw = slot.workspace .. "\0" .. slot.name .. "\0" .. tostring(target_generation) .. "\0" .. review_digest
    return "gov:" .. assert(hash.sha256(raw))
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
    return {kind = "operation", ref = ESTABLISH_REF, revision = review_digest,
        input_digest = review_digest, payload = payload}, prompt
end

local function validate_proposal(proposal: Proposal): (admission.Review?, string?, integer?, Refusal?)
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

local function validate_view(view: Object, approval_id: string, proposal: Proposal, review: admission.Review,
    review_digest: string, effect_key: string, target_generation: integer): Refusal?
    if bounds.id(view.approval_id) ~= approval_id then
        return admission.refusal("INVALID", approval_id, "approval authority identity mismatch")
    end
    if bounds.id(view.workspace_id) ~= proposal.slot.workspace then
        return admission.refusal("INVALID", approval_id, "approval authority workspace mismatch")
    end
    if not bounds.digest_hex(view.proposal_digest) then
        return admission.refusal("INVALID", approval_id, "approval authority proposal digest is malformed")
    end
    local state = type(view.state) == "string" and (view.state :: string) or nil
    if not state or not VALID_STATES[state] then
        return admission.refusal("INVALID", approval_id, "approval authority state is malformed")
    end
    if state == "decided" and view.decision ~= "approved" and view.decision ~= "denied" then
        return admission.refusal("INVALID", approval_id, "approval authority decision is malformed")
    end
    local appr_prop = bounds.object(view.proposal)
    local payload = appr_prop and bounds.object(appr_prop.payload) or nil
    if not appr_prop or not payload or appr_prop.ref ~= ESTABLISH_REF
        or appr_prop.revision ~= review_digest or appr_prop.input_digest ~= review_digest then
        return admission.refusal("CONFLICT", approval_id, "approval authority does not match exact review digest")
    end
    if payload.workspace_id ~= proposal.slot.workspace or payload.overlay_owner ~= review.owner
        or payload.source_workspace ~= proposal.slot.name or payload.artifact_digest ~= proposal.artifact then
        return admission.refusal("CONFLICT", approval_id, "approval authority payload does not match slot or artifact")
    end
    if payload.install_generation ~= nil and bounds.integer(payload.install_generation) ~= target_generation then
        return admission.refusal("CONFLICT", approval_id, "approval authority generation does not match slot generation")
    end
    if view.effect ~= nil then
        local eff = bounds.object(view.effect)
        if not eff then return admission.refusal("INVALID", approval_id, "approval authority effect metadata is malformed") end
        if eff.effect_id ~= nil and eff.effect_id ~= effect_key then
            return admission.refusal("CONFLICT", approval_id, "approval authority effect key does not match generation and review")
        end
    end
    return nil
end

local function call_read(exec: funcs.Executor, approval_id: string): (Object?, Refusal?)
    local raw, cerr = exec:call(READ, {approval_id = approval_id})
    local rep = bounds.object(raw)
    if cerr or not rep or type(rep.ok) ~= "boolean" then
        return nil, admission.refusal("UNAVAILABLE", approval_id, tostring(cerr or "cannot read approval"))
    end
    if rep.ok ~= true then
        local fault = bounds.object(rep.error)
        return nil, admission.refusal("UNAVAILABLE", approval_id, tostring(fault and fault.message or "cannot read approval"))
    end
    local view = bounds.object(rep.value)
    if not view then
        return nil, admission.refusal("INVALID", approval_id, "approval authority view is malformed")
    end
    return view, nil
end

local function call_complete(exec: funcs.Executor, view: Object, approval_id: string, result: Object,
    effect_key: string?, state: string?): (boolean, Refusal?)
    if view.effect_completed_at ~= nil then return true, nil end
    if not bounds.digest_hex(view.proposal_digest) then
        return false, admission.refusal("INVALID", approval_id, "approval proposal digest is malformed")
    end
    local req: Object = {
        operation = "complete", approval_id = approval_id,
        proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest,
        effect_key = effect_key or view.consumed_effect,
        result = result,
    }
    if state then req.state = state end
    local raw, cerr = exec:call(EFFECT, req)
    local rep = bounds.object(raw)
    if cerr or not rep or rep.ok ~= true then
        local fault = rep and bounds.object(rep.error) or nil
        local code = fault and type(fault.code) == "string" and (fault.code :: string) or "UNAVAILABLE"
        return false, admission.refusal(code, approval_id,
            tostring(cerr or (fault and fault.message) or "could not complete approval effect"))
    end
    return true, nil
end

-- End/cancel an unwanted approval (pending, already-canceled, claimed, or unclaimed approved)
-- and acknowledge its activation events. Idempotent on replay.
function M.cancel(approval_id: string, reason: string, executor: funcs.Executor?, effect_key: string?): (boolean, Refusal?)
    if not bounds.id(approval_id) then
        return false, admission.refusal("INVALID", approval_id, "approval_id is malformed")
    end
    local exec = executor or funcs.new()
    local receipt: Object = {ok = false, applied = false, reason = reason}

    for _ = 1, 2 do
        local view, rerr = call_read(exec, approval_id)
        if not view then return false, rerr end
        if view.effect_completed_at ~= nil then return true, nil end

        local eff = bounds.object(view.effect)
        local eff_state = eff and type(eff.state) == "string" and (eff.state :: string) or nil
        local eff_id = effect_key or (eff and bounds.id(eff.effect_id) or nil)
        local state = type(view.state) == "string" and (view.state :: string) or nil

        if state == "pending" then
            local raw, cerr = exec:call(END_REQUEST, {
                approval_id = approval_id,
                expected_revision = view.revision,
                proposal_digest = view.proposal_digest,
                reviewed_digest = view.reviewed_digest,
                outcome = "superseded",
                reason = reason,
            })
            local rep = bounds.object(raw)
            if cerr or not rep then
                return false, admission.refusal("UNAVAILABLE", approval_id, tostring(cerr or "cannot end superseded approval"))
            end
            if rep.ok ~= true then
                local fault = bounds.object(rep.error)
                local code = fault and type(fault.code) == "string" and (fault.code :: string) or "UNAVAILABLE"
                if code ~= "CONFLICT" then
                    return false, admission.refusal(code, approval_id,
                        tostring(fault and fault.message or "cannot end superseded approval"))
                end
                -- Concurrent decision or revision advance; re-read once and handle the new state.
            else
                local ended = bounds.object(rep.value)
                if ended and ended.effect_completed_at ~= nil then return true, nil end
                if ended then
                    local ended_eff = bounds.object(ended.effect)
                    local ended_id = effect_key or (ended_eff and bounds.id(ended_eff.effect_id) or nil)
                    return call_complete(exec, ended, approval_id, receipt, ended_id, "canceled")
                end
            end
        elseif eff_state == "canceled" then
            return call_complete(exec, view, approval_id, receipt, eff_id, "canceled")
        elseif view.consumed_effect ~= nil then
            return call_complete(exec, view, approval_id, receipt, tostring(view.consumed_effect), "canceled")
        elseif state == "decided" and view.decision == "approved" then
            local grant_id = approval_id .. ":grant"
            local g_raw, g_err = exec:call(GRANT, {operation = "read", grant_id = grant_id})
            local g_rep = bounds.object(g_raw)
            local g_val = g_rep and g_rep.ok == true and bounds.object(g_rep.value) or nil
            local g_row = g_val and bounds.object(g_val.grant) or nil
            local g_rev = g_row and bounds.integer(g_row.revision) or nil
            if g_err or not g_rep or g_rep.ok ~= true or not g_rev then
                local fault = g_rep and bounds.object(g_rep.error) or nil
                local code = fault and type(fault.code) == "string" and (fault.code :: string) or "CONFLICT"
                return false, admission.refusal(code, approval_id,
                    tostring(g_err or (fault and fault.message) or "superseded approval grant unavailable"))
            end
            local r_raw, r_err = exec:call(GRANT, {
                operation = "revoke", grant_id = grant_id,
                expected_revision = g_rev, workspace_id = view.workspace_id,
            })
            local r_rep = bounds.object(r_raw)
            if r_err or not r_rep or r_rep.ok ~= true then
                local fault = r_rep and bounds.object(r_rep.error) or nil
                local code = fault and type(fault.code) == "string" and (fault.code :: string) or "CONFLICT"
                return false, admission.refusal(code, approval_id,
                    tostring(r_err or (fault and fault.message) or "cannot revoke superseded approval grant"))
            end
            -- Re-read next iteration: effect is canceled and will be completed and acked.
        else
            return false, admission.refusal("CONFLICT", approval_id,
                "cannot cancel approval in state " .. tostring(state) .. " / effect " .. tostring(eff_state))
        end
    end
    return false, admission.refusal("CONFLICT", approval_id, "superseded approval changed concurrently; retry")
end

-- Single approval exchange function: files a request (approval_id == nil) or
-- settles/checks a pending request (approval_id ~= nil), fenced by generation and slot lease.
function M.exchange(proposal: Proposal, approval_id: string?, opts: ExchangeOptions?): (Outcome?, Refusal?, string?)
    local rev, review_digest, exp_gen, verr = validate_proposal(proposal)
    if not rev or not review_digest or not exp_gen then return nil, verr, nil end
    if approval_id ~= nil and not bounds.id(approval_id) then
        return nil, admission.refusal("INVALID", proposal.slot.name, "approval_id is malformed"), nil
    end

    local cfg = opts or {}
    local exec = cfg.executor or funcs.new()
    local lock_opts: store.SlotOptions = {lease = cfg.lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
    local op_name = approval_id == nil and "propose" or "exchange"

    local effect_key_out: string? = nil
    local out, err = store.with_slot_lock(proposal.slot, op_name, lock_opts, function(lease: store.SlotLease): (Outcome?, Refusal?)
        local fence_opts: store.SlotOptions = {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}

        if approval_id == nil then
            local current, gerr = store.get_install(proposal.slot)
            if gerr then return nil, gerr end
            local cur_gen = current and current.generation or 0
            if cur_gen ~= exp_gen then
                return nil, admission.refusal("CONFLICT", proposal.slot.name, "install generation changed before filing approval")
            end
            if current and current.approval_id and current.wanted_digest == proposal.artifact
                and current.review and not current.review_malformed then
                local stored_rev = admission.decode_review(current.review)
                if stored_rev and admission.review_equal(stored_rev, rev) then
                    local live_key = M.effect_key(proposal.slot, cur_gen, review_digest)
                    local view = call_read(exec, current.approval_id)
                    if view and not validate_view(view, current.approval_id, proposal, rev, review_digest, live_key, cur_gen) then
                        local eff = bounds.object(view.effect)
                        local eff_state = eff and type(eff.state) == "string" and (eff.state :: string) or nil
                        if view.state == "pending" or (view.state == "decided" and view.decision == "approved" and eff_state ~= "canceled") then
                            effect_key_out = live_key
                            return {install = current, phase = "waiting for you"}, nil
                        end
                    end
                end
            end
            local prev_approval = current and current.approval_id or nil
            local target_gen = exp_gen + 1
            local effect_key = M.effect_key(proposal.slot, target_gen, review_digest)
            local appr_proposal, prompt = build_approval_payload(rev, review_digest, target_gen, cfg.prev_review)
            local raw, cerr = exec:call(REQUEST, {
                workspace_id = proposal.slot.workspace, idempotency_key = effect_key,
                request_kind = "permission", policy = cfg.policy or "workspace-application-delivery",
                proposal = appr_proposal, contract_version = 2,
                continuation = {destination = DESTINATION, effect_id = effect_key, context = {}},
                origin = cfg.requesting_session and {session_id = cfg.requesting_session} or nil,
                prompt = {text = prompt},
            })
            local rep = bounds.object(raw)
            local val = rep and rep.ok == true and bounds.object(rep.value) or nil
            local aid = val and bounds.id(val.approval_id) or nil
            if cerr or not aid or (val and val.workspace_id ~= nil and val.workspace_id ~= proposal.slot.workspace) then
                local fault = rep and bounds.object(rep.error) or nil
                return nil, admission.refusal("APPROVAL_FAILED", proposal.slot.name,
                    tostring(cerr or (fault and fault.message) or "approval owner refused request"))
            end
            local updated, cas_err = store.cas_install(proposal.slot, exp_gen, {
                wanted_digest = proposal.artifact, set_wanted = true,
                approval_id = aid, set_approval = true,
                review = rev, set_review = true,
                problem = nil, set_problem = true,
            }, fence_opts)
            if not updated then
                -- Do not leak the newly filed approval when CAS loses the race.
                M.cancel(aid, "superseded", exec, effect_key)
                return nil, cas_err
            end
            if prev_approval and prev_approval ~= aid then
                M.cancel(prev_approval, "superseded", exec)
            end
            effect_key_out = effect_key
            return {install = updated, phase = "waiting for you"}, nil
        end

        -- Check or claim an existing approval, fenced by generation, review digest, and approval_id.
        local current, gerr = store.get_install(proposal.slot)
        if gerr then return nil, gerr end
        if not current or current.generation ~= exp_gen or current.approval_id ~= approval_id or current.wanted_digest ~= proposal.artifact then
            return nil, admission.refusal("CONFLICT", proposal.slot.name, "stale approval does not match current install generation")
        end
        if current.review_malformed or not current.review then
            return nil, admission.refusal("INVALID", proposal.slot.name, "persisted review is missing or malformed")
        end
        local stored_rev, sr_err = admission.decode_review(current.review)
        if not stored_rev or not admission.review_equal(stored_rev, rev) then
            return nil, sr_err or admission.refusal("CONFLICT", proposal.slot.name, "approval review does not match persisted review")
        end

        local target_gen = current.generation
        local effect_key = M.effect_key(proposal.slot, target_gen, review_digest)
        local view, rerr = call_read(exec, approval_id)
        if not view then return nil, rerr end
        local auth_err = validate_view(view, approval_id, proposal, rev, review_digest, effect_key, target_gen)
        if auth_err then return nil, auth_err end

        local expect: store.FenceExpectation = {
            generation = target_gen,
            check_wanted = true, wanted_digest = proposal.artifact,
            check_approval = true, approval_id = approval_id,
            review_digest = review_digest,
        }

        if view.state == "pending" then
            local ok_f, ferr = store.prove_slot_fence(lease, expect, fence_opts)
            if not ok_f then return nil, ferr end
            effect_key_out = effect_key
            return {install = current, phase = "waiting for you"}, nil
        end

        local eff = bounds.object(view.effect)
        local eff_state = eff and type(eff.state) == "string" and (eff.state :: string) or nil

        if view.state == "decided" and view.decision == "approved" and eff_state ~= "canceled" then
            local inc = bounds.integer(view.owner_incarnation)
            if not inc or inc < 1 then
                return nil, admission.refusal("INVALID", approval_id, "approval authority incarnation is malformed")
            end
            if cfg.before_effect then cfg.before_effect("claim", lease) end
            if view.consumed_effect ~= nil then
                local ok_f, ferr = store.prove_slot_fence(lease, expect, fence_opts)
                if not ok_f then return nil, ferr end
                if view.consumed_effect ~= effect_key then
                    return nil, admission.refusal("CONFLICT", approval_id, "approval was already consumed for a different effect")
                end
            else
                local c_raw: unknown = nil
                local c_err: unknown = nil
                local ok_eff, eff_err = store.run_slot_effect(lease, expect, fence_opts, function(): (boolean, Refusal?)
                    c_raw, c_err = exec:call(EFFECT, {
                        operation = "claim", approval_id = approval_id,
                        proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest,
                        effect_key = effect_key, owner_incarnation = inc,
                    })
                    return true, nil
                end)
                if not ok_eff then return nil, eff_err end
                local c_rep = bounds.object(c_raw)
                if c_err or not c_rep or c_rep.ok ~= true then
                    local fault = c_rep and bounds.object(c_rep.error) or nil
                    return nil, admission.refusal("APPROVAL_CLAIM_FAILED", approval_id,
                        tostring(c_err or (fault and fault.message) or "could not claim approval"))
                end
            end
            effect_key_out = effect_key
            return {install = current, phase = "installed"}, nil
        end

        -- Terminal rejection (denied, superseded, expired, withdrawn, invalidated, or canceled effect):
        -- restore applied intent and review, bump generation, never clear live applied overlay.
        local reason = eff_state == "canceled" and (view.state == "decided" and view.decision == "approved" and "canceled" or (view.state == "decided" and "denied" or tostring(view.state)))
            or (view.state == "decided" and "denied" or tostring(view.state))
        local prob = admission.refusal("DENIED", proposal.slot.name, "installation approval " .. reason, "propose installation again")
        local restored_wanted = current.applied_digest
        local restored_review = (restored_wanted ~= nil and not current.applied_review_malformed) and current.applied_review or nil
        local cas_opts: store.SlotOptions = {
            lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
            check_wanted = true, expected_wanted = proposal.artifact,
            check_approval = true, expected_approval = approval_id,
            expected_review_digest = review_digest,
        }
        local updated, cas_err = store.cas_install(proposal.slot, target_gen, {
            wanted_digest = restored_wanted, set_wanted = true,
            review = restored_review, set_review = true,
            approval_id = nil, set_approval = true,
            problem = prob, set_problem = true,
            bump_generation = true,
        }, cas_opts)
        if not updated then return nil, cas_err end
        call_complete(exec, view, approval_id, {closed = true, reason = reason}, effect_key, "canceled")
        effect_key_out = effect_key
        return {install = updated, phase = "left out"}, nil
    end)
    return out :: Outcome?, err, effect_key_out
end

function M.complete(approval_id: string, result: Object, executor: funcs.Executor?, effect_key: string?, state: string?): (boolean, Refusal?)
    local exec = executor or funcs.new()
    local view, rerr = call_read(exec, approval_id)
    if not view then return false, rerr end
    return call_complete(exec, view, approval_id, result, effect_key, state)
end

-- Drain orphaned/canceled activation effects and acknowledge completed activation events.
function M.drain_activation(executor: funcs.Executor?): (boolean, Refusal?)
    local exec = executor or funcs.new()
    local q_raw, q_err = exec:call(EFFECT_QUEUE, {destination = DESTINATION, limit = 64})
    local q_rep = bounds.object(q_raw)
    local q_val = q_rep and q_rep.ok == true and bounds.object(q_rep.value) or nil
    local effects = q_val and bounds.array(q_val.effects, 64) or nil
    if q_err or not effects then
        local fault = q_rep and bounds.object(q_rep.error) or nil
        return false, admission.refusal("UNAVAILABLE", DESTINATION,
            tostring(q_err or (fault and fault.message) or "cannot read activation effect queue"))
    end

    local first_err: Refusal? = nil
    for _, item in ipairs(effects) do
        local view = bounds.object(item)
        local aid = view and bounds.id(view.approval_id) or nil
        if view and aid and view.effect_completed_at == nil then
            local eff = bounds.object(view.effect)
            local eff_state = eff and type(eff.state) == "string" and (eff.state :: string) or nil
            local active_slot, ferr = store.find_by_approval(aid)
            if ferr then
                if not first_err then first_err = ferr end
            elseif active_slot then
                -- Owned by a live gov_install row; reconcile.drain handles it via approval.exchange.
            elseif view.consumed_effect ~= nil then
                local prop = bounds.object(view.proposal)
                local payload = prop and bounds.object(prop.payload) or nil
                local ws = payload and bounds.id(payload.workspace_id) or nil
                local name = payload and bounds.id(payload.source_workspace) or nil
                local art_dig = payload and bounds.digest_hex(payload.artifact_digest) or nil
                local gen = payload and bounds.integer(payload.install_generation) or nil
                local slot_row = (ws and name) and store.get_install({workspace = ws, name = name}) or nil
                local applied_here = slot_row ~= nil and art_dig ~= nil and gen ~= nil
                    and slot_row.applied_digest == art_dig and slot_row.generation == gen
                local ok_c, cerr = nil, nil
                if applied_here then
                    ok_c, cerr = call_complete(exec, view, aid, {ok = true, applied = true, digest = art_dig}, tostring(view.consumed_effect), "succeeded")
                else
                    ok_c, cerr = call_complete(exec, view, aid, {ok = false, applied = false, reason = "superseded"}, tostring(view.consumed_effect), "canceled")
                end
                if not ok_c and not first_err then first_err = cerr end
            elseif eff_state == "canceled" then
                local eff_id = eff and bounds.id(eff.effect_id) or nil
                local ok_c, cerr = call_complete(exec, view, aid, {ok = false, applied = false, reason = "superseded"}, eff_id, "canceled")
                if not ok_c and not first_err then first_err = cerr end
            else
                local ok_c, cerr = M.cancel(aid, "superseded", exec)
                if not ok_c and not first_err then first_err = cerr end
            end
        end
    end

    local cursor = 0
    while true do
        local ev_raw, ev_err = exec:call(EVENTS, {destination = DESTINATION, cursor = cursor, limit = 64})
        local ev_rep = bounds.object(ev_raw)
        local ev_val = ev_rep and ev_rep.ok == true and bounds.object(ev_rep.value) or nil
        local evs = ev_val and bounds.array(ev_val.events, 64) or nil
        local next_cursor = ev_val and bounds.count(ev_val.cursor) or nil
        if ev_err or not evs or not next_cursor then
            local fault = ev_rep and bounds.object(ev_rep.error) or nil
            if not first_err then
                first_err = admission.refusal("UNAVAILABLE", DESTINATION,
                    tostring(ev_err or (fault and fault.message) or "cannot read activation events"))
            end
            break
        end
        local acks: {string} = {}
        for _, item in ipairs(evs) do
            local ev = bounds.object(item)
            local eid = ev and bounds.line(ev.event_id, 512) or nil
            local body = ev and bounds.object(ev.body) or nil
            local aid = body and bounds.id(body.approval_id) or nil
            if eid and aid and ev.acknowledged_at == nil then
                local view = call_read(exec, aid)
                if view and view.effect_completed_at ~= nil then
                    acks[#acks + 1] = eid
                end
            end
        end
        if #acks > 0 then
            local a_raw, a_err = exec:call(EVENTS, {destination = DESTINATION, acknowledge = acks})
            local a_rep = bounds.object(a_raw)
            if a_err or not a_rep or a_rep.ok ~= true then
                local fault = a_rep and bounds.object(a_rep.error) or nil
                if not first_err then
                    first_err = admission.refusal("UNAVAILABLE", DESTINATION,
                        tostring(a_err or (fault and fault.message) or "cannot acknowledge activation events"))
                end
                break
            end
        end
        if #evs < 64 then break end
        cursor = next_cursor
    end
    return first_err == nil, first_err
end

function M.has_activation_backlog(executor: funcs.Executor?): boolean
    local exec = executor or funcs.new()
    local q_raw, q_err = exec:call(EFFECT_QUEUE, {destination = DESTINATION, limit = 1})
    local q_rep = bounds.object(q_raw)
    local q_val = q_rep and q_rep.ok == true and bounds.object(q_rep.value) or nil
    local effects = q_val and bounds.array(q_val.effects, 1) or nil
    if not q_err and effects and #effects > 0 then return true end
    local cursor = 0
    while true do
        local ev_raw, ev_err = exec:call(EVENTS, {destination = DESTINATION, cursor = cursor, limit = 64})
        local ev_rep = bounds.object(ev_raw)
        local ev_val = ev_rep and ev_rep.ok == true and bounds.object(ev_rep.value) or nil
        local evs = ev_val and bounds.array(ev_val.events, 64) or nil
        local next_cursor = ev_val and bounds.count(ev_val.cursor) or nil
        if ev_err or not evs or not next_cursor then return false end
        for _, item in ipairs(evs) do
            local ev = bounds.object(item)
            if ev and ev.acknowledged_at == nil then return true end
        end
        if #evs < 64 then break end
        cursor = next_cursor
    end
    return false
end

return M

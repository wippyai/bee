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

local function validate_view(view: Object, approval_id: string, proposal: Proposal, review: admission.Review,
    review_digest: string, effect_key: string, target_generation: integer): Refusal?
    local function bad(code: string, msg: string): Refusal return admission.refusal(code, approval_id, msg) end
    if bounds.id(view.approval_id) ~= approval_id then return bad("INVALID", "approval authority identity mismatch") end
    if bounds.id(view.workspace_id) ~= proposal.slot.workspace then return bad("INVALID", "approval authority workspace mismatch") end
    if not bounds.digest_hex(view.proposal_digest) then return bad("INVALID", "approval authority proposal digest is malformed") end
    local state = type(view.state) == "string" and (view.state :: string) or nil
    if not state or not VALID_STATES[state] then return bad("INVALID", "approval authority state is malformed") end
    if state == "decided" and view.decision ~= "approved" and view.decision ~= "denied" then
        return bad("INVALID", "approval authority decision is malformed")
    end
    local appr_prop = bounds.object(view.proposal)
    local payload = appr_prop and bounds.object(appr_prop.payload) or nil
    if not appr_prop or not payload or appr_prop.ref ~= ESTABLISH_REF
        or appr_prop.revision ~= review_digest or appr_prop.input_digest ~= review_digest then
        return bad("CONFLICT", "approval authority does not match exact review digest")
    end
    if payload.workspace_id ~= proposal.slot.workspace or payload.overlay_owner ~= review.owner
        or payload.source_workspace ~= proposal.slot.name or payload.artifact_digest ~= proposal.artifact then
        return bad("CONFLICT", "approval authority payload does not match slot or artifact")
    end
    if payload.install_generation ~= nil and bounds.integer(payload.install_generation) ~= target_generation then
        return bad("CONFLICT", "approval authority generation does not match slot generation")
    end
    if view.effect ~= nil then
        local eff = bounds.object(view.effect)
        if not eff then return bad("INVALID", "approval authority effect metadata is malformed") end
        if eff.effect_id ~= nil and eff.effect_id ~= effect_key then
            return bad("CONFLICT", "approval authority effect key does not match generation and review")
        end
    end
    return nil
end

local function effect_state_of(view: Object): (Object?, string?)
    local eff = bounds.object(view.effect)
    local st = eff and type(eff.state) == "string" and (eff.state :: string) or nil
    return eff, st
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

local function call_read(exec: funcs.Executor, approval_id: string): (Object?, Refusal?)
    local rep, err = call_rpc(exec, READ, {approval_id = approval_id}, approval_id, "UNAVAILABLE", "cannot read approval")
    if not rep then return nil, err end
    local view = bounds.object(rep.value)
    if not view then return nil, admission.refusal("INVALID", approval_id, "approval authority view is malformed") end
    return view, nil
end

local function fetch_events(exec: funcs.Executor, cursor: integer, limit: integer): ({unknown}?, integer?, Refusal?)
    local rep, err = call_rpc(exec, EVENTS, {destination = DESTINATION, cursor = cursor, limit = limit}, DESTINATION, "UNAVAILABLE", "cannot read activation events")
    if not rep then return nil, nil, err end
    local val = bounds.object(rep.value)
    local evs = val and bounds.array(val.events, limit) or nil
    local next_cursor = val and bounds.count(val.cursor) or nil
    if not evs or not next_cursor then
        return nil, nil, admission.refusal("UNAVAILABLE", DESTINATION, "cannot read activation events")
    end
    return evs, next_cursor, nil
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
        effect_key = effect_key or view.consumed_effect, result = result,
    }
    if state then req.state = state end
    local rep, err = call_rpc(exec, EFFECT, req, approval_id, "UNAVAILABLE", "could not complete approval effect")
    return rep ~= nil, err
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

        local eff, eff_state = effect_state_of(view)
        local eff_id = effect_key or (eff and bounds.id(eff.effect_id) or nil)
        local state = type(view.state) == "string" and (view.state :: string) or nil

        if state == "pending" then
            local rep, err = call_rpc(exec, END_REQUEST, {
                approval_id = approval_id, expected_revision = view.revision,
                proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest,
                outcome = "superseded", reason = reason,
            }, approval_id, "UNAVAILABLE", "cannot end superseded approval")
            if not rep then
                -- Concurrent decision or revision advance; re-read once and handle the new state.
                if err and err.code ~= "CONFLICT" then return false, err end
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
            local g_rep, g_err = call_rpc(exec, GRANT, {operation = "read", grant_id = grant_id}, approval_id, "CONFLICT", "superseded approval grant unavailable")
            local g_val = g_rep and bounds.object(g_rep.value) or nil
            local g_row = g_val and bounds.object(g_val.grant) or nil
            local g_rev = g_row and bounds.integer(g_row.revision) or nil
            if not g_rep or not g_rev then
                return false, g_err or admission.refusal("CONFLICT", approval_id, "superseded approval grant unavailable")
            end
            local r_rep, r_err = call_rpc(exec, GRANT, {
                operation = "revoke", grant_id = grant_id, expected_revision = g_rev, workspace_id = view.workspace_id,
            }, approval_id, "CONFLICT", "cannot revoke superseded approval grant")
            if not r_rep then return false, r_err end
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
    local rev, review_digest, exp_gen, verr = M.validate_proposal(proposal)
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
                        local _, eff_state = effect_state_of(view)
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
            local rep, req_err = call_rpc(exec, REQUEST, {
                workspace_id = proposal.slot.workspace, idempotency_key = effect_key,
                request_kind = "permission", policy = cfg.policy or "workspace-application-delivery",
                proposal = appr_proposal, contract_version = 2,
                continuation = {destination = DESTINATION, effect_id = effect_key, context = {}},
                origin = cfg.requesting_session and {session_id = cfg.requesting_session} or nil,
                prompt = {text = prompt},
            }, proposal.slot.name, "APPROVAL_FAILED", "approval owner refused request")
            local val = rep and bounds.object(rep.value) or nil
            local aid = val and bounds.id(val.approval_id) or nil
            if not rep or not aid or (val and val.workspace_id ~= nil and val.workspace_id ~= proposal.slot.workspace) then
                return nil, admission.refusal("APPROVAL_FAILED", proposal.slot.name,
                    req_err and req_err.message or "approval owner refused request")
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

        local _, eff_state = effect_state_of(view)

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
                local claim_err: Refusal? = nil
                local ok_eff, eff_err = store.run_slot_effect(lease, expect, fence_opts, function(): (boolean, Refusal?)
                    local rep, err = call_rpc(exec, EFFECT, {
                        operation = "claim", approval_id = approval_id,
                        proposal_digest = view.proposal_digest, reviewed_digest = view.reviewed_digest,
                        effect_key = effect_key, owner_incarnation = inc,
                    }, approval_id, "APPROVAL_CLAIM_FAILED", "could not claim approval")
                    if not rep then claim_err = err end
                    return true, nil
                end)
                if not ok_eff then return nil, eff_err end
                if claim_err then
                    return nil, admission.refusal("APPROVAL_CLAIM_FAILED", approval_id, claim_err.message)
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
    local q_rep, q_err = call_rpc(exec, EFFECT_QUEUE, {destination = DESTINATION, limit = 64}, DESTINATION, "UNAVAILABLE", "cannot read activation effect queue")
    local q_val = q_rep and bounds.object(q_rep.value) or nil
    local effects = q_val and bounds.array(q_val.effects, 64) or nil
    if not q_rep or not effects then
        return false, q_err or admission.refusal("UNAVAILABLE", DESTINATION, "cannot read activation effect queue")
    end

    local first_err: Refusal? = nil
    local function note_err(err: Refusal?)
        if err and not first_err then first_err = err end
    end
    for _, item in ipairs(effects) do
        local view = bounds.object(item)
        local aid = view and bounds.id(view.approval_id) or nil
        if view and aid and view.effect_completed_at == nil then
            local eff, eff_state = effect_state_of(view)
            local active_slot, ferr = store.find_by_approval(aid)
            if ferr then
                note_err(ferr)
            elseif active_slot then
                -- Owned by a live gov_install row; reconcile.drain handles it via approval.exchange.
            elseif view.consumed_effect ~= nil then
                local prop = bounds.object(view.proposal)
                local payload = prop and bounds.object(prop.payload) or nil
                local ws, name = payload and bounds.id(payload.workspace_id) or nil, payload and bounds.id(payload.source_workspace) or nil
                local art_dig, gen = payload and bounds.digest_hex(payload.artifact_digest) or nil, payload and bounds.integer(payload.install_generation) or nil
                local slot_row = (ws and name) and store.get_install({workspace = ws, name = name}) or nil
                local applied_here = slot_row ~= nil and art_dig ~= nil and gen ~= nil
                    and slot_row.applied_digest == art_dig and slot_row.generation == gen
                local res: Object = applied_here and {ok = true, applied = true, digest = art_dig} or {ok = false, applied = false, reason = "superseded"}
                local ok_c, cerr = call_complete(exec, view, aid, res, tostring(view.consumed_effect), applied_here and "succeeded" or "canceled")
                if not ok_c then note_err(cerr) end
            elseif eff_state == "canceled" then
                local ok_c, cerr = call_complete(exec, view, aid, {ok = false, applied = false, reason = "superseded"}, eff and bounds.id(eff.effect_id) or nil, "canceled")
                if not ok_c then note_err(cerr) end
            else
                local ok_c, cerr = M.cancel(aid, "superseded", exec)
                if not ok_c then note_err(cerr) end
            end
        end
    end

    local cursor = 0
    while true do
        local evs, next_cursor, ev_err = fetch_events(exec, cursor, 64)
        if not evs or not next_cursor then note_err(ev_err); break end
        local acks: {string} = {}
        for _, item in ipairs(evs) do
            local ev = bounds.object(item)
            local eid = ev and bounds.line(ev.event_id, 512) or nil
            local body = ev and bounds.object(ev.body) or nil
            local aid = body and bounds.id(body.approval_id) or nil
            if eid and aid and ev.acknowledged_at == nil then
                local view = call_read(exec, aid)
                if view and view.effect_completed_at ~= nil then acks[#acks + 1] = eid end
            end
        end
        if #acks > 0 then
            local a_rep, a_err = call_rpc(exec, EVENTS, {destination = DESTINATION, acknowledge = acks}, DESTINATION, "UNAVAILABLE", "cannot acknowledge activation events")
            if not a_rep then note_err(a_err); break end
        end
        if #evs < 64 then break end
        cursor = next_cursor
    end
    return first_err == nil, first_err
end

function M.has_activation_backlog(executor: funcs.Executor?): boolean
    local exec = executor or funcs.new()
    local q_rep = call_rpc(exec, EFFECT_QUEUE, {destination = DESTINATION, limit = 1}, DESTINATION, "UNAVAILABLE", "cannot read activation effect queue")
    local q_val = q_rep and bounds.object(q_rep.value) or nil
    local effects = q_val and bounds.array(q_val.effects, 1) or nil
    if effects and #effects > 0 then return true end
    local cursor = 0
    while true do
        local evs, next_cursor = fetch_events(exec, cursor, 64)
        if not evs or not next_cursor then return false end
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

-- SPDX-License-Identifier: MIT
-- Public install owner (Install, Proposal, Choice, Outcome) and public MCP /
-- Library facades (destination_call, delivery_call, publish_call, kernel_area).
local security = require("security")
local system = require("system")
local registry = require("registry")
local funcs = require("funcs")
local bounds = require("bounds")
local transaction = require("transaction")
local demand = require("demand")
local artifact = require("artifact")
local admission = require("admission")
local materialize = require("materialize")
local migrate = require("migrate")
local store = require("store")
local approval = require("approval")
local reconcile = require("reconcile")
local share = require("share")
local author = require("author")
local guide = require("guide")

local M = {}

type Object = {[string]: unknown}
type Refusal = admission.Refusal
type Install = store.InstallRow
type Proposal = {slot: admission.Slot, expected_generation: integer, artifact: string, review: admission.Review}
type Choice = {slot: admission.Slot, expected_generation: integer, operation: "install" | "remove" | "back", proposal: Proposal?}
type Outcome = {install: Install, phase: "waiting for you" | "installed" | "left out" | "removed"}
type InstallOptions = {
    requesting_session: string?, workspace_folder: Object?,
    lease: store.SlotLease?, now_ms: store.ClockSource?, ttl_ms: integer?,
    executor: funcs.Executor?, before_effect: ((string, store.SlotLease) -> ())?,
    clear_overlay: ((string) -> (boolean, Refusal?))?,
    apply_overlay: ((artifact.Artifact, admission.Review, integer, string, Object?) -> (boolean, Refusal?))?,
    run_migrations: ((artifact.Artifact, admission.Review) -> (boolean, Refusal?))?,
}

local function wake_worker()
    pcall(demand.wake, "bee.gov.activation_worker")
end

local function phase_of(row: Install): "waiting for you" | "installed" | "left out" | "removed"
    if row.approval_id ~= nil then return "waiting for you" end
    if row.wanted_digest == nil then
        if row.applied_digest ~= nil or row.problem ~= nil then return "left out" end
        return "removed"
    end
    if row.problem ~= nil or row.applied_digest ~= row.wanted_digest then return "left out" end
    return "installed"
end

local function resolve_owner(slot: admission.Slot, row: Install?): string?
    local owner = admission.overlay_owner(slot.workspace, slot.name)
    if owner then return owner end
    local app_rev = row and row.applied_review or nil
    if app_rev and bounds.id((app_rev :: Object).owner) then return bounds.id((app_rev :: Object).owner) end
    local rev = row and row.review or nil
    if rev and bounds.id((rev :: Object).owner) then return bounds.id((rev :: Object).owner) end
    return nil
end

function M.get(slot: admission.Slot): (Install?, Refusal?)
    local row, err = store.get_install(slot)
    if err then return nil, err end
    if not row then return nil, admission.refusal("NOT_FOUND", slot.name, "slot is not installed") end
    return row, nil
end

function M.list(workspace: string): ({Install}?, Refusal?)
    if not bounds.id(workspace) then return nil, admission.refusal("INVALID", nil, "workspace is required") end
    return store.list_installs(workspace)
end

-- Propose an admitted artifact for installation (always requires person approval, G2 & G3).
function M.propose(proposal: Proposal, opts: InstallOptions?): (Outcome?, Refusal?)
    local cfg = opts or {}
    local slot_obj = bounds.object(proposal and proposal.slot)
    local exp_gen = bounds.integer(proposal and proposal.expected_generation)
    local art_dig = bounds.digest_hex(proposal and proposal.artifact)
    if not slot_obj or not bounds.id(slot_obj.workspace) or not bounds.id(slot_obj.name) or not exp_gen or exp_gen < 0 or not art_dig then
        return nil, admission.refusal("INVALID", nil, "install proposal is malformed")
    end
    local slot: admission.Slot = {workspace = tostring(slot_obj.workspace), name = tostring(slot_obj.name)}
    local prop_rev, rerr = admission.decode_review(proposal.review)
    if not prop_rev or not admission.review_matches_slot(prop_rev, slot, art_dig) then
        return nil, rerr or admission.refusal("INVALID", slot.name, "proposal review does not match slot or artifact")
    end
    local node_id = bounds.id(system.node.id())
    if not node_id then
        return nil, admission.refusal("UNAVAILABLE", slot.name, "local node identity is unavailable")
    end
    local lock_opts: store.SlotOptions = {lease = cfg.lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
    local out, err = store.with_slot_lock(slot, "propose", lock_opts, function(lease: store.SlotLease): (Outcome?, Refusal?)
        local existing, gerr = store.get_install(slot)
        if gerr then return nil, gerr end
        local cur_gen = existing and existing.generation or 0
        if cur_gen ~= exp_gen then
            return nil, admission.refusal("CONFLICT", slot.name,
                "install generation changed (expected " .. tostring(exp_gen) .. ", found " .. tostring(cur_gen) .. ")")
        end
        local art, aerr = artifact.load(art_dig)
        if not art then return nil, aerr end
        local ws_folder = cfg.workspace_folder or reconcile.workspace_folder(slot.workspace)
        local profile, perr = admission.profile_for(slot.workspace, slot.name, art.origin.node,
            {local_node = node_id, workspace_folder = ws_folder})
        if not profile then return nil, perr end

        -- G2: verify proposed Review matches current host admission.
        local live_review, adm_err = admission.admission(art, profile, {workspace_folder = ws_folder})
        if not live_review then return nil, adm_err end
        if not admission.review_equal(live_review, prop_rev) then
            return nil, admission.refusal("POLICY_CHANGED", slot.name,
                "proposal review does not match current host admission", "re-run admission and propose again")
        end

        local prev_review: admission.Review? = nil
        if existing and existing.applied_review and not existing.applied_review_malformed then
            prev_review = admission.decode_review(existing.applied_review)
        end
        return approval.exchange({slot = slot, expected_generation = exp_gen, artifact = art_dig, review = prop_rev}, nil, {
            policy = profile.approval_policy, prev_review = prev_review,
            requesting_session = cfg.requesting_session, executor = cfg.executor,
            lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
        })
    end)
    if not out then return nil, err end
    wake_worker()
    return out :: Outcome, nil
end

-- Choose install, remove, or back for one slot (generation-fenced and lease-serialized, G1/G4/G5).
function M.choose(choice: Choice, opts: InstallOptions?): (Outcome?, Refusal?)
    local slot_obj = bounds.object(choice and choice.slot)
    local exp_gen = bounds.integer(choice and choice.expected_generation)
    if not slot_obj or not bounds.id(slot_obj.workspace) or not bounds.id(slot_obj.name) or not exp_gen or exp_gen < 0 then
        return nil, admission.refusal("INVALID", nil, "install choice is malformed")
    end
    local slot: admission.Slot = {workspace = tostring(slot_obj.workspace), name = tostring(slot_obj.name)}
    local cfg = opts or {}

    if choice.operation == "install" then
        if not choice.proposal then return nil, admission.refusal("INVALID", slot.name, "install choice requires a proposal") end
        local p = choice.proposal
        if not p.slot or p.slot.workspace ~= slot.workspace or p.slot.name ~= slot.name or p.expected_generation ~= exp_gen then
            return nil, admission.refusal("INVALID", slot.name, "install choice proposal does not match slot or expected generation")
        end
        return M.propose(p, opts)
    end

    if choice.operation == "remove" then
        local lock_opts: store.SlotOptions = {lease = cfg.lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
        local clear_fn = cfg.clear_overlay or materialize.clear
        local out, err = store.with_slot_lock(slot, "remove", lock_opts, function(lease: store.SlotLease): (Outcome?, Refusal?)
            local fence_opts: store.SlotOptions = {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms}
            local current, gerr = store.get_install(slot)
            if gerr then return nil, gerr end
            if not current then return nil, admission.refusal("NOT_FOUND", slot.name, "slot is not installed") end
            if current.generation ~= exp_gen then
                return nil, admission.refusal("CONFLICT", slot.name,
                    "install generation changed (expected " .. tostring(exp_gen) .. ", found " .. tostring(current.generation) .. ")")
            end
            local owner = resolve_owner(slot, current)
            if not owner then return nil, admission.refusal("INVALID", slot.name, "slot overlay owner is invalid") end
            local prev_approval = current.approval_id
            -- G5: record removal intent first, clear overlay while fenced, retain tombstone/previous/databases.
            local intent, cas_err = store.cas_install(slot, exp_gen, {
                wanted_digest = nil, set_wanted = true,
                approval_id = nil, set_approval = true,
                review = nil, set_review = true,
                problem = nil, set_problem = true,
            }, fence_opts)
            if not intent then return nil, cas_err end
            if prev_approval then
                approval.cancel(prev_approval, "removed", cfg.executor)
            end
            if cfg.before_effect then cfg.before_effect("clear", lease) end
            local ok_clear, clear_err = store.run_slot_effect(lease, {
                generation = intent.generation, check_wanted = true, wanted_digest = nil,
            }, fence_opts, function(): (boolean, Refusal?)
                return clear_fn(owner)
            end)
            if not ok_clear then
                local refusal = clear_err or admission.refusal("APPLY_FAILED", owner, "failed to clear overlay on remove")
                store.cas_install(slot, intent.generation, {
                    problem = refusal, set_problem = true, bump_generation = false,
                }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, check_wanted = true, expected_wanted = nil})
                return nil, refusal
            end
            local updated, final_err = store.cas_install(slot, intent.generation, {
                applied_digest = nil, set_applied = true,
                applied_review = nil, set_applied_review = true,
                problem = nil, set_problem = true,
                bump_generation = false,
            }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, check_wanted = true, expected_wanted = nil})
            if not updated then return nil, final_err end
            return {install = updated, phase = "removed"}, nil
        end)
        return out :: Outcome?, err
    end

    if choice.operation == "back" then
        return reconcile.back(slot, exp_gen, {
            workspace_folder = cfg.workspace_folder, lease = cfg.lease,
            now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms, executor = cfg.executor,
            before_effect = cfg.before_effect, clear_overlay = cfg.clear_overlay,
            apply_overlay = cfg.apply_overlay, run_migrations = cfg.run_migrations,
        })
    end

    return nil, admission.refusal("INVALID", slot.name, "unknown choice operation " .. tostring(choice.operation))
end

function M.set_follow(slot: admission.Slot, enabled: boolean, expected_generation: integer, opts: store.SlotOptions?): (Install?, Refusal?)
    local exp_gen = bounds.integer(expected_generation)
    if not exp_gen or exp_gen < 0 then
        return nil, admission.refusal("INVALID", slot and slot.name or nil, "expected_generation must be a nonnegative integer")
    end
    local cfg = opts or {}
    local updated, err = store.with_slot_lock(slot, "follow", cfg, function(lease: store.SlotLease): (Install?, Refusal?)
        return store.cas_install(slot, exp_gen, {
            follow = enabled == true, set_follow = true,
        }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms})
    end)
    if not updated then return nil, err end
    if enabled then wake_worker() end
    return updated :: Install, nil
end

-- Public facade replies.
type FacadeReply = {
    ok: boolean, value: unknown, replayed: boolean,
    code: string?, message: string?, error: Object?, commit: boolean?,
}

type HubAdmitted = {
    slot: admission.Slot, artifact: artifact.Artifact, profile: admission.Profile,
    review: admission.Review?, refusal: Refusal?, workspace_folder: Object?,
}

local function facade_fail(code: string, message: string, details: Object?): FacadeReply
    local err: Object = {code = code, message = message}
    if details then
        local remedy = bounds.text(details.remedy, 4096)
        if remedy then err.remedy = remedy end
    end
    return {ok = false, error = err, value = details, replayed = false}
end

local function fail_reply(ref: Refusal): FacadeReply
    return facade_fail(ref.code, ref.message, {target = ref.target, remedy = ref.remedy})
end

local function install_summary(row: Install): Object
    local rev = row.review or row.applied_review
    local prev = row.previous_review
    local origin = rev and bounds.object((rev :: Object).origin) or nil
    local apps = rev and bounds.array((rev :: Object).applications, 32) or nil
    return {
        workspace = row.slot.workspace, slot = row.slot.name, generation = row.generation,
        phase = phase_of(row), wanted_digest = row.wanted_digest, approval_id = row.approval_id,
        applied_digest = row.applied_digest, previous_digest = row.previous_digest,
        title = rev and (rev :: Object).title or row.slot.name,
        version = origin and origin.version or "",
        source_node = origin and origin.node or "",
        component = origin and origin.component or "",
        maker = origin and origin.maker or "",
        previous_version = prev and bounds.object((prev :: Object).origin) and (bounds.object((prev :: Object).origin) :: Object).version or nil,
        application = apps and apps[1] or nil,
        problem = row.problem, follow = row.follow,
        review = row.review, applied_review = row.applied_review,
    }
end

local function authorize_workspace(req_ws: unknown, action: string, required: boolean): (string?, FacadeReply?)
    local actor = security.actor()
    if not actor then return nil, facade_fail("DENIED", "delivery operation is not authorized") end
    local meta = bounds.object(actor:meta())
    local actor_ws: string? = nil
    if meta and meta.workspace_id ~= nil then
        actor_ws = bounds.id(meta.workspace_id)
        if not actor_ws then return nil, facade_fail("DENIED", "delivery operation is not authorized") end
    end
    local workspace: string? = nil
    if req_ws ~= nil then
        workspace = bounds.id(req_ws)
        if not workspace then return nil, facade_fail("INVALID", "workspace_id is invalid") end
        if actor_ws and workspace ~= actor_ws then
            return nil, facade_fail("DENIED", "delivery operation is not authorized")
        end
    else
        if required then return nil, facade_fail("INVALID", "operation and workspace_id are required") end
        workspace = actor_ws
    end
    if not workspace or not security.can(action, workspace) then
        return nil, facade_fail("DENIED", "delivery operation is not authorized")
    end
    return workspace, nil
end

local function admit_hub(workspace: string, node_id: string, req: Object): (HubAdmitted?, FacadeReply?)
    local comp = bounds.text(req.component, 160)
    local ver = bounds.id(req.version)
    if not comp or comp == "" or not ver then
        return nil, facade_fail("INVALID", "component and version are required")
    end
    local expected_digest: string? = nil
    if req.artifact_digest ~= nil then
        expected_digest = bounds.digest_hex(req.artifact_digest)
        if not expected_digest then
            return nil, facade_fail("INVALID", "artifact_digest must be a 64-character hex digest")
        end
    end
    local slot_name = "hub:" .. comp
    local expanded, herr = admission.read_hub({component = comp, version = ver, parameters = (req.parameters :: {any}) or {}}, node_id)
    if not expanded then return nil, facade_fail("BLOCKED", herr or "cannot resolve Hub package") end
    local art = expanded.artifact
    if expected_digest and art.digest ~= expected_digest then
        return nil, facade_fail("CONFLICT",
            "Hub package artifact changed since review (expected " .. expected_digest .. ", found " .. art.digest .. ")",
            {target = slot_name, remedy = "review the package again before confirming"})
    end
    local slot: admission.Slot = {workspace = workspace, name = slot_name}
    local ws_folder = reconcile.workspace_folder(workspace)
    local profile, perr = admission.profile_for(workspace, slot_name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
    if not profile then return nil, fail_reply(assert(perr)) end
    local review, adm_err = admission.admission(art, profile, {check_source = true, workspace_folder = ws_folder})
    return {
        slot = slot, artifact = art, profile = profile,
        review = review, refusal = adm_err, workspace_folder = ws_folder,
    }, nil
end

-- Destination facade (Library app & Gateway Hub installation).
function M.destination_call(raw: unknown): FacadeReply
    local req = bounds.object(raw)
    local op = req and bounds.id(req.operation) or nil
    if not req or not op then return facade_fail("INVALID", "operation and workspace_id are required") end
    local read_ops: {[string]: boolean} = {list = true, get = true, available = true, status = true, preflight = true, preview_hub = true}
    local action = read_ops[op] and "bee.gov.delivery.read" or (op == "follow" and "bee.gov.delivery.follow" or "bee.gov.delivery.activate")
    local workspace, auth_err = authorize_workspace(req.workspace_id, action, true)
    if not workspace then return assert(auth_err) end
    local node_id = bounds.id(system.node.id())
    if not node_id then return facade_fail("UNAVAILABLE", "local node identity is unavailable") end

    if op == "available" then
        return transaction.success({owner_node = node_id, workspace_id = workspace, versions = share.available(workspace)}, false)
    elseif op == "list" then
        local rows, err = M.list(workspace)
        if not rows then return fail_reply(assert(err)) end
        local items: {Object} = {}
        for _, r in ipairs(rows) do items[#items + 1] = install_summary(r) end
        return transaction.success({owner_node = node_id, workspace_id = workspace, installs = items}, false)
    elseif op == "get" or op == "status" then
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name then return facade_fail("INVALID", "slot is required") end
        local row, err = M.get({workspace = workspace, name = slot_name})
        if not row then return fail_reply(assert(err)) end
        return transaction.success(install_summary(row), false)
    elseif op == "preview_hub" then
        local extra = bounds.fields(req, {"operation", "workspace_id", "component", "version", "parameters", "artifact_digest"})
        if extra then return facade_fail("INVALID", extra) end
        local admitted, aerr = admit_hub(workspace, node_id, req)
        if not admitted then return assert(aerr) end
        local rev, ref = admitted.review, admitted.refusal
        local diagnostics: {Object} = {}
        if ref then
            diagnostics[1] = {code = ref.code, target = ref.target or admitted.slot.name, message = ref.message, remedy = ref.remedy}
        end
        local migrations: {Object} = {}
        if rev then
            for _, m in ipairs(rev.migrations) do
                migrations[#migrations + 1] = {id = m.id, database = m.database, ordinal = m.ordinal}
            end
        end
        local capabilities: {string} = {}
        if rev then
            for _, c in ipairs(rev.capabilities) do
                capabilities[#capabilities + 1] = c.text ~= "" and c.text or c.capability
            end
        end
        return transaction.success({
            workspace = workspace, slot = admitted.slot.name,
            component = admitted.artifact.origin.component, version = admitted.artifact.origin.version,
            title = rev and rev.title or admitted.artifact.title,
            artifact_digest = admitted.artifact.digest,
            ready = rev ~= nil, diagnostics = diagnostics,
            migrations = migrations, pending_migrations = #migrations,
            capabilities = capabilities, applications = rev and rev.applications or {},
            review = rev,
        }, false)
    elseif op == "install" or op == "install_hub" then
        if req.follow == true and not security.can("bee.gov.delivery.follow", workspace) then
            return facade_fail("DENIED", "delivery operation is not authorized")
        end
        local slot: admission.Slot
        local art: artifact.Artifact
        local review: admission.Review
        local ws_folder: Object? = nil
        if op == "install_hub" then
            local admitted, aerr = admit_hub(workspace, node_id, req)
            if not admitted then return assert(aerr) end
            if not admitted.review then return fail_reply(assert(admitted.refusal)) end
            local _, save_err = artifact.save(admitted.artifact)
            if save_err then return fail_reply(save_err) end
            slot, art, review, ws_folder = admitted.slot, admitted.artifact, admitted.review, admitted.workspace_folder
        else
            local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
            local loaded: artifact.Artifact? = nil
            local aerr: Refusal? = nil
            if type(req.artifact_digest) == "string" then
                loaded, aerr = artifact.load(req.artifact_digest :: string)
            elseif type(req.source_owner) == "string" and type(req.version_key) == "string" and type(req.descriptor_digest) == "string" then
                loaded, aerr = share.read(req.source_owner :: string, req.version_key :: string, req.descriptor_digest :: string)
                if loaded then
                    local _, save_err = artifact.save(loaded)
                    if save_err then return fail_reply(save_err) end
                end
            end
            if not slot_name or not loaded then return fail_reply(aerr or admission.refusal("INVALID", slot_name, "artifact and slot are required")) end
            slot, art = {workspace = workspace, name = slot_name}, loaded
            ws_folder = reconcile.workspace_folder(workspace)
            local profile, perr = admission.profile_for(workspace, slot_name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
            if not profile then return fail_reply(assert(perr)) end
            local rev, adm_err = admission.admission(art, profile, {check_source = true, workspace_folder = ws_folder})
            if not rev then return fail_reply(assert(adm_err)) end
            review = rev
        end
        local existing, gerr = store.get_install(slot)
        if gerr then return fail_reply(gerr) end
        local expected = req.expected_generation ~= nil and bounds.integer(req.expected_generation) or (existing and existing.generation or 0)
        if not expected then return facade_fail("INVALID", "expected_generation must be an integer") end
        local out, err = M.propose({slot = slot, expected_generation = expected, artifact = art.digest, review = review}, {workspace_folder = ws_folder})
        if not out then return fail_reply(assert(err)) end
        if req.follow == true then
            local followed, ferr = M.set_follow(slot, true, out.install.generation)
            if not followed then return fail_reply(assert(ferr)) end
            out = {install = followed, phase = out.phase}
        end
        return transaction.success(install_summary(out.install), false)
    elseif op == "remove" or op == "back" then
        local extra = bounds.fields(req, {"operation", "workspace_id", "slot", "source_workspace", "expected_generation"})
        if extra then return facade_fail("INVALID", extra) end
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name then return facade_fail("INVALID", "slot is required") end
        local slot: admission.Slot = {workspace = workspace, name = slot_name}
        local existing, gerr = store.get_install(slot)
        if gerr then return fail_reply(gerr) end
        local expected = req.expected_generation ~= nil and bounds.integer(req.expected_generation) or (existing and existing.generation or 0)
        if not expected then return facade_fail("INVALID", "expected_generation must be an integer") end
        local chosen_op: "remove" | "back" = op == "back" and "back" or "remove"
        local out, err = M.choose({slot = slot, expected_generation = expected, operation = chosen_op})
        if not out then return fail_reply(assert(err)) end
        return transaction.success(install_summary(out.install), false)
    elseif op == "recover" then
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name then return facade_fail("INVALID", "slot is required") end
        local out, err = reconcile.reconcile({workspace = workspace, name = slot_name})
        if not out then return fail_reply(assert(err)) end
        return transaction.success(install_summary(out.install), false)
    elseif op == "follow" then
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name or type(req.enabled) ~= "boolean" then return facade_fail("INVALID", "slot and boolean enabled are required") end
        local slot: admission.Slot = {workspace = workspace, name = slot_name}
        local existing, gerr = store.get_install(slot)
        if gerr then return fail_reply(gerr) end
        local expected = req.expected_generation ~= nil and bounds.integer(req.expected_generation) or (existing and existing.generation or 0)
        if not expected then return facade_fail("INVALID", "expected_generation must be an integer") end
        local updated, err = M.set_follow(slot, req.enabled :: boolean, expected)
        if not updated then return fail_reply(assert(err)) end
        return transaction.success(install_summary(updated), false)
    end
    return facade_fail("INVALID", "unknown destination operation " .. op)
end

-- Delivery & Publish MCP tool facade (keeps MCP tool names delivery & publish).
local DELIVERY_ACTIONS: {[string]: string} = {
    preflight = "bee.gov.delivery.manage",
    request = "bee.gov.delivery.activate",
    status = "bee.gov.delivery.read",
    publish = "bee.gov.delivery.publish",
}

local function as_transaction(reply: FacadeReply): FacadeReply
    if reply.ok or not reply.error then return reply end
    local err = reply.error
    return transaction.failure(
        type(err.code) == "string" and (err.code :: string) or "FAILED",
        type(err.message) == "string" and (err.message :: string) or "operation failed",
        reply.value)
end

local function delivery_impl(raw: unknown): FacadeReply
    local req = bounds.object(raw)
    if not req then return facade_fail("INVALID", "delivery request must be an object") end
    local op = bounds.id(req.operation)
    local action = op and DELIVERY_ACTIONS[op] or nil
    if not op or not action then return facade_fail("INVALID", "operation must be preflight, request, status or publish") end
    local workspace, auth_err = authorize_workspace(req.workspace_id, action, false)
    if not workspace then return assert(auth_err) end
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta()) or nil
    local slot_name = bounds.id(req.source_overlay_id) or bounds.id(req.slot)
    local version = bounds.id(req.version)
    if not slot_name or not version then return facade_fail("INVALID", "source_overlay_id and version are required") end
    local node_id = bounds.id(system.node.id())
    if not node_id then return facade_fail("UNAVAILABLE", "local node identity is unavailable") end
    local slot: admission.Slot = {workspace = workspace, name = slot_name}

    if op == "status" then
        local row, err = M.get(slot)
        if not row then return fail_reply(assert(err)) end
        return transaction.success(install_summary(row), false)
    end

    if op == "publish" then
        local row, err = M.get(slot)
        if not row or not row.applied_digest then
            return facade_fail("BLOCKED", "only a locally installed version can be shared with the hive")
        end
        local art, aerr = artifact.load(row.applied_digest)
        if not art then return fail_reply(assert(aerr)) end
        if art.origin.version ~= version then
            return facade_fail("BLOCKED", "installed version is " .. art.origin.version .. ", not " .. version)
        end
        local dig, serr = share.send(node_id, art)
        if not dig then return fail_reply(assert(serr)) end
        return transaction.success({published = true, version = version, digest = dig, source_overlay_id = slot_name}, false)
    end

    -- preflight or request: load frozen snapshot from caller's overlay staging.
    local snap_digest = bounds.digest_hex(req.snapshot_digest)
    if not snap_digest then return facade_fail("INVALID", "snapshot_digest is required") end
    local art, aerr = author.load_snapshot(workspace, actor:id(), slot_name, snap_digest, node_id, version)
    if not art then return fail_reply(assert(aerr)) end
    local ws_folder = reconcile.workspace_folder(workspace)
    local profile, perr = admission.profile_for(workspace, slot_name, node_id, {local_node = node_id, workspace_folder = ws_folder})
    if not profile then return fail_reply(assert(perr)) end
    local review, adm_err = admission.admission(art, profile, {check_source = true, workspace_folder = ws_folder})
    local steps, opening = guide.delivery_steps(slot_name)
    if op == "preflight" then
        local diags = adm_err and {{code = adm_err.code, target = adm_err.target or slot_name, message = adm_err.message, remedy = adm_err.remedy}} or {}
        return transaction.success({
            staged = false, ready = review ~= nil, diagnostics = diags,
            pending_migrations = review and #review.migrations or 0,
            version = version, source_overlay_id = slot_name, component = profile.component,
            artifact_digest = art.digest, snapshot_digest = snap_digest,
            human_steps = steps, human_steps_where = {approve = "Needs you", open = opening},
        }, false)
    end

    -- op == "request"
    if not review then
        return transaction.success({
            ready = false, artifact_digest = art.digest, version = version, source_overlay_id = slot_name,
            component = profile.component,
            diagnostics = {{code = assert(adm_err).code, target = assert(adm_err).target or slot_name, message = assert(adm_err).message, remedy = assert(adm_err).remedy}},
            pending_migrations = 0, human_steps = steps, human_steps_where = {approve = "Needs you", open = opening},
        }, false)
    end
    local _, save_err = artifact.save(art)
    if save_err then return fail_reply(save_err) end
    local existing, gerr = store.get_install(slot)
    if gerr then return fail_reply(gerr) end
    local expected = existing and existing.generation or 0
    local session_id = meta and bounds.id(meta.session_id) or nil
    local out, perr2 = M.propose({slot = slot, expected_generation = expected, artifact = art.digest, review = review},
        {requesting_session = session_id, workspace_folder = ws_folder})
    if not out then return fail_reply(assert(perr2)) end
    return transaction.success({
        ready = true, artifact_digest = art.digest, version = version, source_overlay_id = slot_name,
        component = profile.component, diagnostics = {}, pending_migrations = #review.migrations,
        generation = out.install.generation, approval_id = out.install.approval_id, phase = out.phase,
        human_steps = steps, human_steps_where = {approve = "Needs you", open = opening},
    }, false)
end

function M.delivery_call(raw: unknown): FacadeReply
    return as_transaction(delivery_impl(raw))
end

function M.publish_call(raw: unknown): FacadeReply
    local req = bounds.object(raw) or {}
    local copy: Object = {operation = "publish"}
    for k, v in pairs(req) do copy[k] = v end
    return M.delivery_call(copy)
end

function M.tests_call(raw: unknown): unknown
    local res, err = funcs.call("bee.node.binding:tests_call", raw)
    if err then return {ok = false, error = {code = "UNAVAILABLE", message = tostring(err)}} end
    return res
end

function M.kernel_area(raw: unknown): FacadeReply
    local req = bounds.object(raw)
    local ns = req and bounds.id(req.namespace) or nil
    if not ns then return facade_fail("INVALID", "namespace is required") end
    local snap = registry.snapshot()
    local state = snap and snap:state() or nil
    if not state then return facade_fail("UNAVAILABLE", "registry unavailable") end
    local manifest, _, err = admission.protected_kernel_build(state.entries)
    if not manifest then return facade_fail("UNAVAILABLE", tostring(err or "protected kernel manifest unavailable")) end
    return transaction.success({area = admission.protected_kernel_area(manifest, ns) or "open",
        opened = admission.protected_kernel_opened_areas(manifest)}, false)
end

function M.source_load(raw: unknown): Object
    local req = bounds.object(raw)
    if not req or type(req.source) ~= "string" then return {ok = false, error = "source text required"} end
    local ok_eval, eval_runner = pcall(require, "eval_runner")
    if not ok_eval or not eval_runner then return {ok = true} end
    local _, err = eval_runner.compile(req.source :: string)
    if err then return {ok = false, error = tostring(err)} end
    return {ok = true}
end

return M

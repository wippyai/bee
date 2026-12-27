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
    local prop_rev, _, exp_gen, verr = approval.validate_proposal(proposal)
    if not prop_rev or not exp_gen then return nil, verr end
    local slot: admission.Slot = {workspace = proposal.slot.workspace, name = proposal.slot.name}
    local art_dig = proposal.artifact
    local node_id = bounds.id(system.node.id())
    if not node_id then return nil, admission.refusal("UNAVAILABLE", slot.name, "local node identity is unavailable") end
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
        return approval.propose({slot = slot, expected_generation = exp_gen, artifact = art_dig, review = prop_rev}, {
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
        local out, err = store.with_slot_lock(slot, "remove", lock_opts, function(lease: store.SlotLease): (Outcome?, Refusal?)
            local current, gerr = store.get_install(slot)
            if gerr then return nil, gerr end
            if not current then return nil, admission.refusal("NOT_FOUND", slot.name, "slot is not installed") end
            if current.generation ~= exp_gen then
                return nil, admission.refusal("CONFLICT", slot.name,
                    "install generation changed (expected " .. tostring(exp_gen) .. ", found " .. tostring(current.generation) .. ")")
            end
            local owner = admission.resolve_owner(slot, current.applied_review, current.review)
            if not owner then return nil, admission.refusal("INVALID", slot.name, "slot overlay owner is invalid") end
            local prev_approval = current.approval_id
            -- G5: record the removal, then reconcile clears the overlay; the
            -- previous version and the databases stay.
            local intent, cas_err = store.cas_install(slot, exp_gen, {
                wanted_digest = nil, set_wanted = true,
                approval_id = nil, set_approval = true,
                review = nil, set_review = true,
                problem = nil, set_problem = true,
            }, {lease = lease, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms})
            if not intent then return nil, cas_err end
            if prev_approval and not current.approved then
                approval.supersede(prev_approval, "removed", cfg.executor)
            end
            return reconcile.reconcile(slot, {lease = lease, expected_generation = intent.generation, now_ms = cfg.now_ms, ttl_ms = cfg.ttl_ms,
                before_effect = cfg.before_effect, clear_overlay = cfg.clear_overlay})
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

local function fail_reply(ref: Refusal): FacadeReply
    return transaction.failure(ref.code, ref.message, {target = ref.target, remedy = ref.remedy})
end

-- Only destination_call returns the owner error envelope expected by gateway subject_call.call.
local function owner_reply(reply: FacadeReply): FacadeReply
    if reply.ok or reply.error or not reply.code or not reply.message then return reply end
    local err: Object = {code = reply.code, message = reply.message}
    local details = bounds.object(reply.value)
    local remedy = details and bounds.text(details.remedy, 4096) or nil
    if remedy then err.remedy = remedy end
    return {ok = false, error = err, value = reply.value, replayed = reply.replayed}
end

local function install_summary(row: Install): Object
    local rev = row.review or row.applied_review
    local prev = row.previous_review
    local origin = rev and bounds.object((rev :: Object).origin) or nil
    local prev_origin = prev and bounds.object((prev :: Object).origin) or nil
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
        previous_version = prev_origin and prev_origin.version or nil,
        application = apps and apps[1] or nil,
        problem = row.problem, follow = row.follow,
        review = row.review, applied_review = row.applied_review,
    }
end

local function authorize_workspace(req_ws: unknown, action: string, required: boolean): (string?, FacadeReply?)
    local actor = security.actor()
    if not actor then return nil, transaction.failure("DENIED", "delivery operation is not authorized") end
    local meta = bounds.object(actor:meta())
    local actor_ws: string? = nil
    if meta and meta.workspace_id ~= nil then
        actor_ws = bounds.id(meta.workspace_id)
        if not actor_ws then return nil, transaction.failure("DENIED", "delivery operation is not authorized") end
    end
    local workspace: string? = nil
    if req_ws ~= nil then
        workspace = bounds.id(req_ws)
        if not workspace then return nil, transaction.failure("INVALID", "workspace_id is invalid") end
        if actor_ws and workspace ~= actor_ws then
            return nil, transaction.failure("DENIED", "delivery operation is not authorized")
        end
    else
        if required then return nil, transaction.failure("INVALID", "operation and workspace_id are required") end
        workspace = actor_ws
    end
    if not workspace or not security.can(action, workspace) then
        return nil, transaction.failure("DENIED", "delivery operation is not authorized")
    end
    return workspace, nil
end

local function admit_slot_artifact(workspace: string, node_id: string, slot_name: string, art: artifact.Artifact, ws_folder: Object?): (admission.Profile?, admission.Review?, Refusal?)
    local profile, perr = admission.profile_for(workspace, slot_name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
    if not profile then return nil, nil, perr end
    local review, adm_err = admission.admission(art, profile, {check_source = true, workspace_folder = ws_folder})
    return profile, review, adm_err
end

local function admit_hub(workspace: string, node_id: string, req: Object): (HubAdmitted?, FacadeReply?)
    local comp = bounds.text(req.component, 160)
    local ver = bounds.id(req.version)
    if not comp or comp == "" or not ver then
        return nil, transaction.failure("INVALID", "component and version are required")
    end
    local expected_digest: string? = nil
    if req.artifact_digest ~= nil then
        expected_digest = bounds.digest_hex(req.artifact_digest)
        if not expected_digest then return nil, transaction.failure("INVALID", "artifact_digest must be a 64-character hex digest") end
    end
    local slot_name = "hub:" .. comp
    local expanded, herr = admission.read_hub({component = comp, version = ver, parameters = (req.parameters :: {any}) or {}}, node_id)
    if not expanded then return nil, transaction.failure("BLOCKED", herr or "cannot resolve Hub package") end
    local art = expanded.artifact
    if not art then return nil, transaction.failure("BLOCKED", "package carries no application; the Library installs it as a library") end
    if expected_digest and art.digest ~= expected_digest then
        return nil, transaction.failure("CONFLICT",
            "Hub package artifact changed since review (expected " .. expected_digest .. ", found " .. art.digest .. ")",
            {target = slot_name, remedy = "review the package again before confirming"})
    end
    local ws_folder = reconcile.workspace_folder(workspace)
    local profile, review, adm_err = admit_slot_artifact(workspace, node_id, slot_name, art, ws_folder)
    if not profile then return nil, fail_reply(assert(adm_err)) end
    return {slot = {workspace = workspace, name = slot_name}, artifact = art, profile = profile,
        review = review, refusal = adm_err, workspace_folder = ws_folder}, nil
end

local function parse_expected_generation(raw: unknown): (integer?, FacadeReply?)
    if raw == nil then return nil, nil end
    local value = bounds.count(raw)
    if value == nil then return nil, transaction.failure("INVALID", "expected_generation must be a nonnegative integer") end
    return value, nil
end

local function resolve_expected_generation(slot: admission.Slot, supplied: integer?): (integer?, FacadeReply?)
    if supplied ~= nil then return supplied, nil end
    local existing, gerr = store.get_install(slot)
    if gerr then return nil, fail_reply(gerr) end
    return existing and existing.generation or 0, nil
end

-- Every operation of the destination runs in the install owner's own scope: it
-- reads folders and changes the registry, which the boundary an app runs in
-- refuses. The facade authorizes the caller before it enters.
local OWNER_SCOPE = "bee.gov:destination_scope"
local EXECUTE = "bee.gov.destination.execute"

function M.destination_execute(raw: unknown): FacadeReply
    local req = bounds.object(raw)
    local op = req and bounds.id(req.operation) or nil
    local workspace = req and bounds.id(req.workspace_id) or nil
    if not req or not op or not workspace then return transaction.failure("INVALID", "operation and workspace_id are required") end
    if not security.can(EXECUTE, workspace) then return transaction.failure("DENIED", "the destination runs in the install owner's scope") end
    local node_id = bounds.id(system.node.id())
    if not node_id then return transaction.failure("UNAVAILABLE", "local node identity is unavailable") end
    local gen_ops: {[string]: boolean} = {install = true, install_hub = true, remove = true, back = true, follow = true}
    local supplied_gen: integer? = nil
    if gen_ops[op] then
        local gen_err: FacadeReply? = nil
        supplied_gen, gen_err = parse_expected_generation(req.expected_generation)
        if gen_err then return gen_err end
    end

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
        if not slot_name then return transaction.failure("INVALID", "slot is required") end
        local row, err = M.get({workspace = workspace, name = slot_name})
        if not row then return fail_reply(assert(err)) end
        return transaction.success(install_summary(row), false)
    elseif op == "preview_hub" then
        local extra = bounds.fields(req, {"operation", "workspace_id", "component", "version", "parameters", "artifact_digest"})
        if extra then return transaction.failure("INVALID", extra) end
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
            local profile, rev, adm_err = admit_slot_artifact(workspace, node_id, slot_name, art, ws_folder)
            if not profile or not rev then return fail_reply(assert(adm_err)) end
            review = rev
        end
        local expected, gerr = resolve_expected_generation(slot, supplied_gen)
        if expected == nil then return assert(gerr) end
        local out, err = M.propose({slot = slot, expected_generation = expected, artifact = art.digest, review = review}, {workspace_folder = ws_folder})
        if not out then return fail_reply(assert(err)) end
        local row = out.install
        if req.follow == true then
            local followed, ferr = M.set_follow(slot, true, row.generation)
            if not followed then return fail_reply(assert(ferr)) end
            row = followed
        end
        return transaction.success(install_summary(row), false)
    elseif op == "remove" or op == "back" then
        local extra = bounds.fields(req, {"operation", "workspace_id", "slot", "source_workspace", "expected_generation"})
        if extra then return transaction.failure("INVALID", extra) end
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name then return transaction.failure("INVALID", "slot is required") end
        local slot: admission.Slot = {workspace = workspace, name = slot_name}
        local expected, gerr = resolve_expected_generation(slot, supplied_gen)
        if expected == nil then return assert(gerr) end
        local chosen_op: "remove" | "back" = op == "back" and "back" or "remove"
        local out, err = M.choose({slot = slot, expected_generation = expected, operation = chosen_op})
        if not out then return fail_reply(assert(err)) end
        return transaction.success(install_summary(out.install), false)
    elseif op == "recover" then
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name then return transaction.failure("INVALID", "slot is required") end
        local out, err = reconcile.reconcile({workspace = workspace, name = slot_name})
        if not out then return fail_reply(assert(err)) end
        return transaction.success(install_summary(out.install), false)
    elseif op == "follow" then
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name or type(req.enabled) ~= "boolean" then return transaction.failure("INVALID", "slot and boolean enabled are required") end
        local slot: admission.Slot = {workspace = workspace, name = slot_name}
        local expected, gerr = resolve_expected_generation(slot, supplied_gen)
        if expected == nil then return assert(gerr) end
        local updated, err = M.set_follow(slot, req.enabled :: boolean, expected)
        if not updated then return fail_reply(assert(err)) end
        return transaction.success(install_summary(updated), false)
    end
    return transaction.failure("INVALID", "unknown destination operation " .. op)
end

-- Destination facade (Library app & Gateway Hub installation).
local READ_OPS: {[string]: boolean} = {list = true, get = true, available = true, status = true, preflight = true, preview_hub = true}

local function destination(raw: unknown): FacadeReply
    local req = bounds.object(raw)
    local op = req and bounds.id(req.operation) or nil
    if not req or not op then return transaction.failure("INVALID", "operation and workspace_id are required") end
    local action = READ_OPS[op] and "bee.gov.delivery.read" or (op == "follow" and "bee.gov.delivery.follow" or "bee.gov.delivery.activate")
    local workspace, auth_err = authorize_workspace(req.workspace_id, action, true)
    if not workspace then return assert(auth_err) end
    if (op == "install" or op == "install_hub") and req.follow == true and not security.can("bee.gov.delivery.follow", workspace) then
        return transaction.failure("DENIED", "delivery operation is not authorized")
    end
    local scope, scope_error = security.named_scope(OWNER_SCOPE)
    if not scope then return transaction.failure("UNAVAILABLE", tostring(scope_error or "install owner scope is unavailable")) end
    local answered, call_error = funcs.new():with_scope(scope):call("bee.gov:destination_execute", req)
    local reply = bounds.object(answered)
    if not reply then return transaction.failure("UNAVAILABLE", tostring(call_error or "the install owner returned no reply")) end
    return reply :: FacadeReply
end

function M.destination_call(raw: unknown): FacadeReply
    return owner_reply(destination(raw))
end

-- Delivery & Publish MCP tool facade (keeps MCP tool names delivery & publish).
local DELIVERY_ACTIONS: {[string]: string} = {
    preflight = "bee.gov.delivery.manage",
    request = "bee.gov.delivery.activate",
    status = "bee.gov.delivery.read",
    publish = "bee.gov.delivery.publish",
}

function M.delivery_call(raw: unknown): FacadeReply
    local req = bounds.object(raw)
    if not req then return transaction.failure("INVALID", "delivery request must be an object") end
    local op = bounds.id(req.operation)
    local action = op and DELIVERY_ACTIONS[op] or nil
    if not op or not action then return transaction.failure("INVALID", "operation must be preflight, request, status or publish") end
    local workspace, auth_err = authorize_workspace(req.workspace_id, action, false)
    if not workspace then return assert(auth_err) end
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta()) or nil
    local slot_name = bounds.id(req.source_overlay_id) or bounds.id(req.slot)
    local version = bounds.id(req.version)
    if not slot_name or not version then return transaction.failure("INVALID", "source_overlay_id and version are required") end
    local node_id = bounds.id(system.node.id())
    if not node_id then return transaction.failure("UNAVAILABLE", "local node identity is unavailable") end
    local slot: admission.Slot = {workspace = workspace, name = slot_name}

    if op == "status" then
        local row, err = M.get(slot)
        if not row then return fail_reply(assert(err)) end
        return transaction.success(install_summary(row), false)
    end

    if op == "publish" then
        local row, err = M.get(slot)
        if not row or not row.applied_digest then
            return transaction.failure("BLOCKED", "only a locally installed version can be shared with the hive")
        end
        local art, aerr = artifact.load(row.applied_digest)
        if not art then return fail_reply(assert(aerr)) end
        if art.origin.version ~= version then
            return transaction.failure("BLOCKED", "installed version is " .. art.origin.version .. ", not " .. version)
        end
        local dig, serr = share.send(node_id, art)
        if not dig then return fail_reply(assert(serr)) end
        return transaction.success({published = true, version = version, digest = dig, source_overlay_id = slot_name}, false)
    end

    -- preflight or request: load frozen snapshot from caller's overlay staging.
    local snap_digest = bounds.digest_hex(req.snapshot_digest)
    if not snap_digest then return transaction.failure("INVALID", "snapshot_digest is required") end
    local art, aerr = author.load_snapshot(workspace, actor:id(), slot_name, snap_digest, node_id, version, meta and bounds.line(meta.name, 160) or "")
    if not art then return fail_reply(assert(aerr)) end
    local ws_folder = reconcile.workspace_folder(workspace)
    local profile, review, adm_err = admit_slot_artifact(workspace, node_id, slot_name, art, ws_folder)
    if not profile then return fail_reply(assert(adm_err)) end
    local steps, opening = guide.delivery_steps(slot_name)
    local base: Object = {
        artifact_digest = art.digest, version = version, source_overlay_id = slot_name,
        component = profile.component, human_steps = steps,
        human_steps_where = {approve = "Needs you", open = opening},
    }
    if op == "preflight" then
        base.staged, base.ready, base.snapshot_digest = false, review ~= nil, snap_digest
        base.pending_migrations = review and #review.migrations or 0
        base.diagnostics = adm_err and {{code = adm_err.code, target = adm_err.target or slot_name, message = adm_err.message, remedy = adm_err.remedy}} or {}
        return transaction.success(base, false)
    end
    -- op == "request"
    if not review then
        base.ready, base.pending_migrations = false, 0
        base.diagnostics = {{code = assert(adm_err).code, target = assert(adm_err).target or slot_name, message = assert(adm_err).message, remedy = assert(adm_err).remedy}}
        return transaction.success(base, false)
    end
    local _, save_err = artifact.save(art)
    if save_err then return fail_reply(save_err) end
    local existing, gerr = store.get_install(slot)
    if gerr then return fail_reply(gerr) end
    local out, perr2 = M.propose({slot = slot, expected_generation = existing and existing.generation or 0, artifact = art.digest, review = review},
        {requesting_session = meta and bounds.id(meta.session_id) or nil, workspace_folder = ws_folder})
    if not out then return fail_reply(assert(perr2)) end
    base.ready, base.diagnostics, base.pending_migrations = true, {}, #review.migrations
    base.generation, base.approval_id, base.phase = out.install.generation, out.install.approval_id, out.phase
    return transaction.success(base, false)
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
    if not ns then return transaction.failure("INVALID", "namespace is required") end
    local snap = registry.snapshot()
    local state = snap and snap:state() or nil
    if not state then return transaction.failure("UNAVAILABLE", "registry unavailable") end
    local manifest, _, err = admission.protected_kernel_build(state.entries)
    if not manifest then return transaction.failure("UNAVAILABLE", tostring(err or "protected kernel manifest unavailable")) end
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

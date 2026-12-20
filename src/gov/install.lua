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

local function wake_worker()
    pcall(demand.wake, "bee.gov.activation_worker")
end

local function phase_of(row: Install): "waiting for you" | "installed" | "left out" | "removed"
    if row.approval_id ~= nil then return "waiting for you" end
    if row.wanted_digest == nil then return "removed" end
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
function M.propose(proposal: Proposal, opts: {requesting_session: string?, workspace_folder: Object?}?): (Outcome?, Refusal?)
    local cfg = opts or {}
    local art, aerr = artifact.load(proposal.artifact)
    if not art then return nil, aerr end
    local node_id = system.node.id() or art.origin.node
    local ws_folder = cfg.workspace_folder or reconcile.workspace_folder(proposal.slot.workspace)
    local profile, perr = admission.profile_for(proposal.slot.workspace, proposal.slot.name, art.origin.node,
        {local_node = node_id, workspace_folder = ws_folder})
    if not profile then return nil, perr end

    -- G2: verify proposed Review matches current host admission.
    local live_review, adm_err = admission.admission(art, profile, {workspace_folder = ws_folder})
    if not live_review then return nil, adm_err end
    if not admission.review_equal(live_review, proposal.review) then
        return nil, admission.refusal("POLICY_CHANGED", proposal.slot.name,
            "proposal review does not match current host admission", "re-run admission and propose again")
    end

    local existing = store.get_install(proposal.slot)
    local prev_review = existing and existing.applied_review and admission.decode_review(existing.applied_review) or nil
    local out, ex_err = approval.exchange(proposal, nil, {
        policy = profile.approval_policy, prev_review = prev_review, requesting_session = cfg.requesting_session,
    })
    if not out then return nil, ex_err end
    wake_worker()
    return out, nil
end

-- Choose install, remove, or back for one slot (generation-fenced, G1/G4/G5).
function M.choose(choice: Choice, opts: {requesting_session: string?, workspace_folder: Object?}?): (Outcome?, Refusal?)
    if choice.operation == "install" then
        if not choice.proposal then return nil, admission.refusal("INVALID", choice.slot.name, "install choice requires a proposal") end
        return M.propose(choice.proposal, opts)
    end

    if choice.operation == "remove" then
        local current, gerr = store.get_install(choice.slot)
        if gerr then return nil, gerr end
        if not current then return nil, admission.refusal("NOT_FOUND", choice.slot.name, "slot is not installed") end
        local owner = admission.overlay_owner(choice.slot.workspace, choice.slot.name)
        -- G5: clear overlay, retain generation tombstone, previous evidence, and gov_database rows.
        local updated, cas_err = store.cas_install(choice.slot, choice.expected_generation, {
            wanted_digest = nil, set_wanted = true,
            approval_id = nil, set_approval = true,
            applied_digest = nil, set_applied = true,
            applied_review = nil, set_applied_review = true,
            problem = nil, set_problem = true,
        })
        if not updated then return nil, cas_err end
        if owner then materialize.clear(owner) end
        return {install = updated, phase = "removed"}, nil
    end

    if choice.operation == "back" then
        local current, gerr = store.get_install(choice.slot)
        if gerr then return nil, gerr end
        if not current or not current.previous_digest or not current.previous_review then
            return nil, admission.refusal("BLOCKED", choice.slot.name,
                "no previous successfully installed version is available to go back to", "install a version or remove the application")
        end
        local prev_rev, rerr = admission.decode_review(current.previous_review)
        if not prev_rev then return nil, rerr end
        -- G4: refuse plainly when newer version ran migrations absent from the older artifact.
        local dbs = store.get_databases(choice.slot)
        if #dbs > 0 then
            local owner = admission.overlay_owner(choice.slot.workspace, choice.slot.name)
            if owner then materialize.provide_databases(owner, dbs) end
            local missing, merr = migrate.missing_for_back(prev_rev, dbs)
            if not missing then return nil, merr end
            if #missing > 0 then
                return nil, admission.refusal("BLOCKED", choice.slot.name,
                    "cannot go back because the newer version ran database migrations absent from the older version: " .. table.concat(missing, ", "),
                    "remove the application or install a newer version that includes those migrations")
            end
        end
        local updated, cas_err = store.cas_install(choice.slot, choice.expected_generation, {
            wanted_digest = current.previous_digest, set_wanted = true,
            review = prev_rev, set_review = true,
            approval_id = nil, set_approval = true,
            problem = nil, set_problem = true,
        })
        if not updated then return nil, cas_err end
        return reconcile.reconcile(choice.slot)
    end

    return nil, admission.refusal("INVALID", choice.slot.name, "unknown choice operation " .. tostring(choice.operation))
end

function M.set_follow(slot: admission.Slot, enabled: boolean, expected_generation: integer): (Install?, Refusal?)
    local updated, err = store.cas_install(slot, expected_generation, {
        follow = enabled == true, set_follow = true,
    })
    if not updated then return nil, err end
    if enabled then wake_worker() end
    return updated, nil
end

-- Public facade replies.
local function fail_reply(ref: Refusal): transaction.Result
    return transaction.failure(ref.code, ref.message, {target = ref.target, remedy = ref.remedy})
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

-- Destination facade (Library app & Gateway Hub installation).
function M.destination_call(raw: unknown): transaction.Result
    local req = bounds.object(raw)
    local op = req and bounds.id(req.operation) or nil
    local workspace = req and bounds.id(req.workspace_id) or nil
    if not req or not op or not workspace then return transaction.failure("INVALID", "operation and workspace_id are required") end
    local actor = security.actor()
    local read_ops: {[string]: boolean} = {list = true, get = true, available = true, status = true, preflight = true}
    local action = read_ops[op] and "bee.gov.delivery.read" or (op == "follow" and "bee.gov.delivery.follow" or "bee.gov.delivery.activate")
    if not actor or not security.can(action, workspace) then
        return transaction.failure("DENIED", "delivery operation is not authorized")
    end
    local node_id = system.node.id() or "local"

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
    elseif op == "install" or op == "install_hub" then
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        local art: artifact.Artifact? = nil
        local aerr: Refusal? = nil
        if op == "install_hub" then
            local comp = bounds.text(req.component, 160)
            local ver = bounds.id(req.version)
            if not comp or not ver then return transaction.failure("INVALID", "component and version are required") end
            slot_name = "hub:" .. comp
            local expanded, herr = admission.read_hub({component = comp, version = ver, parameters = (req.parameters :: {any}) or {}}, node_id)
            if not expanded then return transaction.failure("BLOCKED", herr or "cannot resolve Hub package") end
            art = expanded.artifact
            artifact.save(art)
        elseif type(req.artifact_digest) == "string" then
            art, aerr = artifact.load(req.artifact_digest :: string)
        elseif type(req.source_owner) == "string" and type(req.version_key) == "string" and type(req.descriptor_digest) == "string" then
            art, aerr = share.read(req.source_owner :: string, req.version_key :: string, req.descriptor_digest :: string)
            if art then artifact.save(art) end
        end
        if not slot_name or not art then return fail_reply(aerr or admission.refusal("INVALID", slot_name, "artifact and slot are required")) end
        local slot: admission.Slot = {workspace = workspace, name = slot_name}
        local ws_folder = reconcile.workspace_folder(workspace)
        local profile, perr = admission.profile_for(workspace, slot_name, art.origin.node, {local_node = node_id, workspace_folder = ws_folder})
        if not profile then return fail_reply(assert(perr)) end
        local review, adm_err = admission.admission(art, profile, {check_source = true, workspace_folder = ws_folder})
        if not review then return fail_reply(assert(adm_err)) end
        local existing = store.get_install(slot)
        local expected = req.expected_generation ~= nil and bounds.integer(req.expected_generation) or (existing and existing.generation or 0)
        if not expected then return transaction.failure("INVALID", "expected_generation must be an integer") end
        local out, err = M.propose({slot = slot, expected_generation = expected, artifact = art.digest, review = review}, {workspace_folder = ws_folder})
        if not out then return fail_reply(assert(err)) end
        if req.follow == true then M.set_follow(slot, true, out.install.generation) end
        return transaction.success(install_summary(out.install), false)
    elseif op == "remove" or op == "back" then
        local extra = bounds.fields(req, {"operation", "workspace_id", "slot", "source_workspace", "expected_generation"})
        if extra then return transaction.failure("INVALID", extra) end
        local slot_name = bounds.id(req.slot) or bounds.id(req.source_workspace)
        if not slot_name then return transaction.failure("INVALID", "slot is required") end
        local slot: admission.Slot = {workspace = workspace, name = slot_name}
        local existing = store.get_install(slot)
        local expected = req.expected_generation ~= nil and bounds.integer(req.expected_generation) or (existing and existing.generation or 0)
        if not expected then return transaction.failure("INVALID", "expected_generation must be an integer") end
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
        local existing = store.get_install(slot)
        local expected = req.expected_generation ~= nil and bounds.integer(req.expected_generation) or (existing and existing.generation or 0)
        if not expected then return transaction.failure("INVALID", "expected_generation must be an integer") end
        local updated, err = M.set_follow(slot, req.enabled :: boolean, expected)
        if not updated then return fail_reply(assert(err)) end
        return transaction.success(install_summary(updated), false)
    end
    return transaction.failure("INVALID", "unknown destination operation " .. op)
end

-- Delivery & Publish MCP tool facade (keeps MCP tool names delivery & publish).
local DELIVERY_ACTIONS: {[string]: string} = {
    preflight = "bee.gov.delivery.manage",
    request = "bee.gov.delivery.activate",
    status = "bee.gov.delivery.read",
    publish = "bee.gov.delivery.publish",
}

function M.delivery_call(raw: unknown): transaction.Result
    local req = bounds.object(raw)
    if not req then return transaction.failure("INVALID", "delivery request must be an object") end
    local op = bounds.id(req.operation)
    local action = op and DELIVERY_ACTIONS[op] or nil
    if not op or not action then return transaction.failure("INVALID", "operation must be preflight, request, status or publish") end
    local actor = security.actor()
    local meta = actor and bounds.object(actor:meta()) or nil
    local workspace = bounds.id(req.workspace_id) or (meta and bounds.id(meta.workspace_id)) or nil
    if not actor or not workspace or not security.can(action, workspace) then
        return transaction.failure("DENIED", "delivery operation is not authorized")
    end
    local slot_name = bounds.id(req.source_overlay_id) or bounds.id(req.slot)
    local version = bounds.id(req.version)
    if not slot_name or not version then return transaction.failure("INVALID", "source_overlay_id and version are required") end
    local node_id = system.node.id() or "local"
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
    local existing = store.get_install(slot)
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

function M.publish_call(raw: unknown): transaction.Result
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

function M.kernel_area(raw: unknown): transaction.Result
    local req = bounds.object(raw)
    local ns = req and bounds.id(req.namespace) or nil
    if not ns then return transaction.failure("INVALID", "namespace is required") end
    local snap = registry.snapshot()
    local state = snap and snap:state() or nil
    local manifest, _, err = state and admission.protected_kernel_build(state.entries) or nil, nil, "registry unavailable"
    if not manifest then return transaction.failure("UNAVAILABLE", tostring(err)) end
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

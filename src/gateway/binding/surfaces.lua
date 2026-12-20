-- MIT. Surfaces for the gateway authority.
local sql = require("sql")
local hash = require("hash")
local json = require("json")
local security = require("security")
local bounds = require("bounds")
local mcp = require("mcp")
local surface = require("surface")
local catalog = require("catalog")
local app_traits = require("app_traits")
local trait_access = require("trait_access")
local agent_trait = require("agent_trait")
local session_traits = require("session_traits")
local surface_store = require("surface_store")
local binding_store = require("binding_store")
local external_store = require("external_store")
local access = require("access")
local part_model = require("part_model")
local part_listener = require("part_listener")
local part_values = require("part_values")
local M = {}
type Reply = part_model.Reply
type Binding = part_model.Binding
type BoundSurface = part_model.BoundSurface
type RuntimeGrant = part_model.RuntimeGrant
type SurfaceConfig = surface.Surface
type ResourceGrant = surface.Grant
type LoadedSurface = {surface: BoundSurface, tools: {catalog.Tool}, context: part_model.Object,
    is_external: boolean, hook_extensions: {agent_trait.Declaration}, loader: trait_access.Loader}
local fail = part_values.fail
local succeed = part_values.succeed
local now_ms = part_values.now_ms
local stamp = part_values.stamp
local integer = part_values.integer
local open = part_values.open
function M.check_hook_extensions(binding: Binding, hook_extensions: {agent_trait.Declaration}): Reply?
    if #hook_extensions == 0 then return nil end
    local session, workspace = trait_access.session(binding), binding.workspace_id or ""
    for _, trait in ipairs(hook_extensions) do
        local unsupported = trait_access.supported(trait, session, workspace, binding.hooks)
        if unsupported then return fail("UNSUPPORTED_CAPABILITY", unsupported) end
    end
    return nil
end
function M.load_on(db: sql.DB, binding: Binding, check_external: boolean): (LoadedSurface?, Reply?)
    local app_catalog = binding.workspace_id and bounds.member("app_tools", binding.tools) and app_traits.catalog(binding.workspace_id) or nil
    local loader = trait_access.resolver(binding.workspace_id, app_catalog)
    local tx, tx_error = db:begin()
    if not tx or tx_error then return nil, fail("STORAGE", "open surface read") end
    local now = now_ms()
    local stored, read_error = surface_store.read(tx, binding.binding_id)
    local granted, grant_error = surface_store.grants(tx, binding.binding_id, now, loader)
    local raw: unknown, raw_error: unknown = nil, nil
    if stored then raw, raw_error = json.decode(stored.surface_json) end
    local declaration = bounds.object(raw)
    local saved: {string} = {}
    if declaration then
        local consent, err = surface_store.saved_consent(tx, binding.binding_id, binding.workspace_id, declaration, now, loader)
        if not consent then tx:rollback(); return nil, fail("DENIED", err and err.message or "saved profile consent is no longer active") end
        saved = consent
    end
    local is_external = false
    if check_external then
        local rows, ext_err = external_store.by_binding(tx, binding.binding_id)
        if not rows or ext_err then tx:rollback(); return nil, fail("STORAGE", "read external client") end
        is_external = #rows > 0
    end
    tx:rollback()
    if not stored then return nil, fail("STORAGE", read_error and read_error.message or "read surface") end
    if not granted then return nil, fail("STORAGE", grant_error and grant_error.message or "read grants") end
    local digest, digest_error = hash.sha256(stored.surface_json)
    if not digest then return nil, fail("STORAGE", tostring(digest_error)) end
    local active, active_error = json.decode(stored.active_json)
    local dynamic, dynamic_error = json.decode(stored.context_json)
    if raw_error or active_error or dynamic_error then return nil, fail("STORAGE", "binding surface JSON is corrupt") end
    local configured, _, config_error = surface.prepare(raw, mcp.TOOLS, binding.tools, binding.workspace_id, app_catalog)
    if not configured then return nil, fail("STORAGE", config_error or "binding surface is invalid") end
    local extensions: {[string]: boolean} = {}
    local known: {[string]: boolean} = {}
    for index, trait in ipairs(configured.catalog.traits) do
        known[trait.id] = true
        if agent_trait.extension(trait) then
            extensions[trait.id] = true
            local live = loader(trait.id)
            if live and (#(trait.listens or {}) > 0 or #(trait.hooks or {}) > 0) then configured.catalog.traits[index] = live end
        end
    end
    local binding_traits: {string} = {}
    for _, id in ipairs(saved) do if known[id] then binding_traits[#binding_traits + 1] = id end end
    for _, id in ipairs(granted) do if known[id] and not extensions[id] and not bounds.member(id, binding_traits) then binding_traits[#binding_traits + 1] = id end end
    if #binding_traits > 0 then
        local extended, extend_error = surface.admit(configured, binding_traits)
        if not extended then return nil, fail("STORAGE", extend_error or "invalid grant") end
        configured = extended
    end
    local session_active: {string} = {}
    if next(extensions) ~= nil then
        local session_tx, session_error = db:begin()
        if not session_tx then return nil, fail("STORAGE", tostring(session_error)) end
        local allowed_ext, active_ext, trait_error = session_traits.selection(session_tx, trait_access.session(binding), binding.thread_id, binding.workspace_id or "", configured.catalog.traits)
        if not allowed_ext or not active_ext then session_tx:rollback(); return nil, fail("STORAGE", trait_error or "read session selection") end
        local _, commit_error = session_tx:commit()
        if commit_error then return nil, fail("STORAGE", "commit trait consent check") end
        if #allowed_ext > 0 then
            local extended, err = surface.admit(configured, allowed_ext)
            if not extended then return nil, fail("DENIED", err or "invalid trait grant") end
            configured = extended
        end
        session_active = active_ext
    end
    local active_traits = bounds.ids(active, true)
    if not active_traits then return nil, fail("STORAGE", "binding selection is invalid") end
    local allowed: {[string]: boolean} = {}
    for _, id in ipairs(configured.allowed_traits) do allowed[id] = true end
    local live: {string} = {}
    for _, id in ipairs(active_traits) do if allowed[id] and not extensions[id] then live[#live + 1] = id end end
    for _, id in ipairs(session_active) do if allowed[id] then live[#live + 1] = id end end
    local selected, selection_error, available, values = surface.select(configured, live, dynamic)
    if not selected or not available or not values then return nil, fail("STORAGE", selection_error or "binding selection is invalid") end
    local hook_extensions: {agent_trait.Declaration} = {}
    if next(extensions) ~= nil then
        for _, trait in ipairs(configured.catalog.traits) do
            if extensions[trait.id] and #(trait.hooks or {}) > 0 and bounds.member(trait.id, selected.active) then
                hook_extensions[#hook_extensions + 1] = trait
            end
        end
    end
    local bound: BoundSurface = {configuration = configured, selection = selected, revision = stored.revision, digest = digest,
        tools = available, context = values, declaration = declaration}
    return {surface = bound, tools = available, context = values, is_external = is_external,
        hook_extensions = hook_extensions, loader = loader}, nil
end
function M.surface(binding: Binding): (BoundSurface?, Reply?)
    local db, open_failure = open()
    if not db then return nil, open_failure end
    local loaded, failure = M.load_on(db, binding, false)
    db:release()
    if not loaded then return nil, failure end
    local unsupported = M.check_hook_extensions(binding, loaded.hook_extensions)
    if unsupported then return nil, unsupported end
    return loaded.surface, nil
end
-- An application-open call is admitted through any active requestable trait
-- carrying application_open whose access the person approved. Access receipts
-- are immutable effects; more than one may legitimately contain the same trait
-- after separate approved requests. We choose the lexicographically first
-- approval ID under an explicit SQL order, so a retried call carries stable
-- provenance without inventing a second grant. Any malformed receipt remains a
-- storage failure, including one unrelated to the selected trait, because it
-- makes the binding's durable grant history untrustworthy.
function M.runtime_on(tx: sql.Transaction, binding: Binding, current: BoundSurface, now: integer, loader: trait_access.Loader?): (RuntimeGrant?, Reply?)
    local access = current.configuration.access
    local configured: {string} = {}
    for _, declared in ipairs(current.configuration.catalog.traits) do
        if access and bounds.member(declared.id, access.traits) and bounds.member("application_open", declared.tools) then configured[#configured + 1] = declared.id end
    end
    if #configured == 0 then return nil, fail("DENIED", "application runtime access is not configured") end
    table.sort(configured)
    local active: {string} = {}
    for _, id in ipairs(configured) do
        if bounds.member(id, current.selection.active) then active[#active + 1] = id end
    end
    if #active == 0 then return nil, fail("DENIED", "application runtime access is not active") end
    for _, trait in ipairs(active) do
        local receipt, receipt_error = surface_store.runtime_grant(tx, binding.binding_id, trait, now, nil, loader)
        if receipt_error then return nil, fail(receipt_error.code, receipt_error.message) end
        if receipt then
            return {access_approval_id = receipt.approval_id, access_proposal_digest = receipt.proposal_digest,
                surface_revision = current.revision, surface_digest = current.digest}, nil
        end
    end
    return nil, fail("DENIED", "application runtime access has no approved receipt")
end
function M.application_runtime(binding: Binding, current: BoundSurface): (RuntimeGrant?, Reply?)
    local db, open_failure = open()
    if not db then return nil, open_failure end
    local tx, begin_error = db:begin()
    if not tx or begin_error then db:release(); return nil, fail("STORAGE", "open application runtime access receipt") end
    local grant, grant_error = M.runtime_on(tx, binding, current, now_ms(), nil)
    tx:rollback()
    db:release()
    return grant, grant_error
end
-- Only the authenticated HTTP handler invokes this library operation. The
-- binding row is rechecked inside the transaction before changing selection.
function M.select_surface(binding: Binding, expected_revision: integer, active: unknown, dynamic: unknown): Reply
    local current, current_error = M.surface(binding)
    if not current then return current_error or fail("STORAGE", "read surface") end
    local selected, selected_error = surface.select(current.configuration, active, dynamic)
    if not selected then return fail("INVALID", selected_error or "invalid selection") end
    local active_json, active_error = json.encode(selected.active)
    local context_json, context_error = json.encode(selected.context)
    if not active_json or active_error or not context_json or context_error then return fail("INVALID", "selection is not JSON") end
    local db, open_failure = open()
    if not db then return open_failure or fail("STORAGE", "open surface") end
    local tx, tx_error = db:begin({isolation = sql.isolation.SERIALIZABLE})
    if not tx or tx_error then db:release(); return fail("STORAGE", "open surface mutation") end
    local function abort(code: string, message: string): Reply tx:rollback(); db:release(); return fail(code, message) end
    local rows, read_error = binding_store.surface_authority(tx, binding.binding_id)
    local authority_failure = part_listener.check_authority(tx, rows, read_error, binding, now_ms(), "binding was revoked or credential replaced")
    if authority_failure then
        local fault = authority_failure.error or {code = "DENIED", message = "binding was revoked or credential replaced"}
        return abort(fault.code, fault.message)
    end
    local trait_error = session_traits.select(tx, trait_access.session(binding), binding.thread_id, binding.workspace_id or "", current.configuration.catalog.traits, selected.active)
    if trait_error then return abort("DENIED", trait_error) end
    local updated, update_error = surface_store.replace(tx, binding.binding_id, expected_revision, active_json, context_json)
    if not updated then return abort(update_error and update_error.code or "STORAGE", update_error and update_error.message or "update surface") end
    local _, commit_error = tx:commit()
    db:release()
    if commit_error then return fail("STORAGE", "commit surface selection") end
    return succeed({revision = updated.revision, active_traits = selected.active, context = selected.context})
end
-- These methods are called only after bearer authentication by the MCP endpoint.
function M.request_access(binding: Binding, request: unknown): Reply
    local current, failure = M.surface(binding)
    if not current then return failure or fail("STORAGE", "read surface") end
    local db, open_failure = open()
    if not db then return open_failure or fail("STORAGE", "open binding authority") end
    local tx, tx_error = db:begin()
    if not tx or tx_error then db:release(); return fail("STORAGE", "begin binding authority check") end
    local rows, read_error = binding_store.surface_authority(tx, binding.binding_id)
    local authority_failure = part_listener.check_authority(tx, rows, read_error, binding, now_ms(), "binding no longer admits calls")
    tx:rollback()
    db:release()
    if authority_failure then return authority_failure end
    return access.request(binding, current.configuration, current.digest, request)
end
function M.access_status(binding: Binding, approval_id: string): Reply
    local current, failure = M.surface(binding)
    if not current then return failure or fail("STORAGE", "read surface") end
    local grant, pending = access.approved(binding, current.configuration, current.digest, approval_id)
    if not grant then return pending or fail("UNAVAILABLE", "approval status missing") end
    local db, open_failure = open()
    if not db then return open_failure or fail("STORAGE", "read access receipt") end
    local receipts, err = surface_store.receipt(db, binding.binding_id, approval_id)
    db:release()
    if not receipts or err then return fail("STORAGE", "read access receipt") end
    return succeed({approval_id = approval_id, status = #receipts > 0 and "granted" or "approved", revision = current.revision, traits = grant.traits})
end
function M.apply_access(binding: Binding, approval_id: string): Reply
    if not security.can("bee.approvals.own", "gateway.access") then return fail("DENIED", "only the access effect consumer applies decisions") end
    local current, failure = M.surface(binding)
    if not current then return failure or fail("STORAGE", "read surface") end
    local receipt_db, receipt_failure = open()
    if not receipt_db then return receipt_failure or fail("STORAGE", "read access receipt") end
    local receipts, receipt_error = surface_store.receipt(receipt_db, binding.binding_id, approval_id)
    receipt_db:release()
    if not receipts or receipt_error then return fail("STORAGE", "read access receipt") end
    if #receipts > 0 then
        local receipt = bounds.object(receipts[1])
        local encoded = receipt and bounds.text(receipt.traits_json, 8192)
        local raw: unknown, decode_error: unknown = nil, nil
        if encoded then raw, decode_error = json.decode(encoded) end
        local traits = encoded and not decode_error and bounds.ids(raw, true) or nil
        if not traits then return fail("STORAGE", "invalid access receipt") end
        return succeed({approval_id = approval_id, status = "granted", revision = current.revision, traits = traits})
    end
    local grant, pending = access.approved(binding, current.configuration, current.digest, approval_id)
    if not grant then return pending or fail("UNAVAILABLE", "approval status missing") end
    local encoded, encode_error = json.encode(grant.traits)
    if not encoded or encode_error then return fail("STORAGE", "encode grant") end
    local db, open_failure = open()
    if not db then return open_failure or fail("STORAGE", "open grant store") end
    local tx, tx_error = db:begin()
    if not tx or tx_error then db:release(); return fail("STORAGE", "begin grant") end
    local function abort(code: string, message: string): Reply tx:rollback(); db:release(); return fail(code, message) end
    local rows, read_error = binding_store.surface_authority(tx, binding.binding_id)
    local row = rows and bounds.object(rows[1])
    local expires = row and bounds.text(row.expires_at)
    if read_error or not row or not expires or row.revoked_at ~= nil or row.sealed_at ~= nil or expires <= stamp(now_ms())
        or integer(row.credential_generation) ~= binding.credential_generation then
        return abort("DENIED", "agent binding is no longer current")
    end
    local stored, stored_error = surface_store.read(tx, binding.binding_id)
    if not stored then return abort("STORAGE", stored_error and stored_error.message or "read surface") end
    if hash.sha256(stored.surface_json) ~= current.digest then return abort("CONFLICT", "MCP declaration changed") end
    local trait_error = session_traits.approve(tx, grant.approval_id .. ":grant")
    if trait_error then return abort("DENIED", trait_error) end
    local updated, update_error = surface_store.grant(tx, binding.binding_id, grant.approval_id, grant.proposal_digest, encoded, now_ms())
    if not updated then return abort(update_error and update_error.code or "STORAGE", update_error and update_error.message or "apply grant") end
    local _, commit_error = tx:commit()
    db:release()
    if commit_error then return fail("STORAGE", "grant commit outcome unknown; retry the same approval") end
    return succeed({approval_id = approval_id, status = "granted", revision = updated.revision, traits = grant.traits})
end
return M
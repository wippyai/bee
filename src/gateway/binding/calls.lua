-- MIT. Authenticated MCP admission and per-call authority.
local sql = require("sql")
local hash = require("hash")
local uuid = require("uuid")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
local configuration = require("configuration")
local mcp = require("mcp")
local catalog = require("catalog")
local surface_store = require("surface_store")
local grant_store = require("grant_store")
local binding_store = require("binding_store")
local external_store = require("external_store")
local subject_call = require("subject_call")
local trait_access = require("trait_access")
local part_model = require("part_model")
local part_values = require("part_values")
local part_credentials = require("part_credentials")
local part_surfaces = require("part_surfaces")
local M = {}
type Object = part_model.Object
type Reply = part_model.Reply
type Binding = part_model.Binding
type BoundSurface = part_model.BoundSurface
type RuntimeGrant = part_model.RuntimeGrant
type LoadedSurface = part_surfaces.LoadedSurface
type SurfaceConfig = part_surfaces.SurfaceConfig
type ResourceGrant = part_surfaces.ResourceGrant
type Admitted = {grant_id: string?, surface: BoundSurface, loaded: LoadedSurface?, tool: catalog.Tool,
    runtime: RuntimeGrant?, runtime_error: Reply?}
type HttpFault = {status: number, rpc_code: integer?, message: string}
type ProtocolResult = {stage: "protocol", call: mcp.Call}
type ReplyResult = {stage: "reply", call: mcp.Call, reply: Reply}
type SurfaceResult = {stage: "surface", call: mcp.Call, binding: Binding, loaded: LoadedSurface}
type ToolResult = {stage: "tool", call: mcp.Call, binding: Binding, loaded: LoadedSurface, tool: catalog.Tool,
    parameters: Object, grant_id: string?, runtime: RuntimeGrant?, runtime_error: Reply?}
type AuthorizeResult = ProtocolResult | ReplyResult | SurfaceResult | ToolResult
local fail = part_values.fail
local succeed = part_values.succeed
local now_ms = part_values.now_ms
local stamp = part_values.stamp
local open = part_values.open

local function auth_status(code: string): number
    if code == "DENIED" then return 403 end
    if code == "STORAGE" then return 500 end
    if code == "DRAINING" then return 503 end
    return 401
end

local function find_tool(tools: {catalog.Tool}, name: string): catalog.Tool?
    for _, tool in ipairs(tools) do
        if tool.name == name then return tool end
    end
    return nil
end

-- admit_on admits one call of name against current, checking live binding
-- authority and surface consistency inside one SERIALIZABLE transaction. A
-- surface changed since current was read is reloaded once; reread marks the
-- second attempt.
local function admit_on(db: sql.DB, binding: Binding, current: BoundSurface, name: string, reread: boolean,
    loader: trait_access.Loader?, want_runtime: boolean, loaded: LoadedSurface?): (Admitted?, Reply?, sql.DB?)
    local available = current.tools
    if not available then
        available = catalog.select(current.configuration.catalog, current.configuration.ceiling,
            current.configuration.base_tools, current.configuration.allowed_traits, current.selection.active)
    end
    local tool = available and find_tool(available, name) or nil
    if not tool then return nil, fail("DENIED", "tool is not active in this binding"), db end
    local tx, err = db:begin({isolation = sql.isolation.SERIALIZABLE})
    if not tx then return nil, fail("STORAGE", "begin call admission"), db end
    local rows = binding_store.surface_authority(tx, binding.binding_id)
    local row = rows and #rows == 1 and bounds.object(rows[1]) or nil
    local now = now_ms()
    if not row or row.revoked_at ~= nil or row.sealed_at ~= nil or row.credential_generation ~= binding.credential_generation
        or type(row.expires_at) ~= "string" or row.expires_at <= stamp(now) then
        tx:rollback()
        return nil, fail("DENIED", "binding no longer admits calls"), db
    end
    local stored, stored_error = surface_store.read(tx, binding.binding_id)
    local changed = false
    if stored then
        if current.surface_json ~= nil then
            changed = stored.revision ~= current.revision or stored.surface_json ~= current.surface_json
        else
            changed = stored.revision ~= current.revision or hash.sha256(stored.surface_json) ~= current.digest
        end
    end
    if changed then
        tx:rollback()
        if reread then return nil, fail("CONFLICT", "binding surface changed during call admission; retry the call"), db end
        local fresh_loaded, fresh_failure = part_surfaces.load_on(db, binding, current.digest ~= "", loaded ~= nil)
        if not fresh_loaded then return nil, fresh_failure or fail("DENIED", "call surface unavailable"), db end
        if #fresh_loaded.hook_extensions > 0 then
            db:release()
            local unsupported = part_surfaces.check_hook_extensions(binding, fresh_loaded.hook_extensions)
            if unsupported then return nil, unsupported, nil end
            local reopened, reopen_err = open()
            if not reopened then return nil, reopen_err or fail("STORAGE", "open call authority"), nil end
            db = reopened
        end
        return admit_on(db, binding, fresh_loaded.surface, name, true, fresh_loaded.resolver.load, want_runtime, fresh_loaded)
    end
    local declaration = current.declaration
    if not declaration and stored then declaration = bounds.object(json.decode(stored.surface_json)) end
    if not stored or not declaration then
        tx:rollback()
        return nil, fail("STORAGE", stored_error and stored_error.message or "invalid call surface"), db
    end
    local id, authority_error = surface_store.call_authority(tx, binding.binding_id, binding.workspace_id, declaration, name, now,
        current.configuration.catalog.traits, current.configuration.access, loader)
    if authority_error then
        tx:rollback()
        return nil, fail("DENIED", authority_error.message), db
    end
    if id then
        local grant, read_error = grant_store.read(tx, id)
        if not grant or read_error or grant.workspace_id ~= (binding.workspace_id or "legacy:unscoped") or grant_store.state(grant, now) ~= "active" then
            tx:rollback()
            return nil, fail("DENIED", "consent grant no longer admits calls"), db
        end
        local effect = assert(uuid.v7())
        local digest = assert(hash.sha256(assert(canonical.encode({binding_id = binding.binding_id, tool = name}))))
        local consumed, consume_error = grant_store.use(tx, grant, "consume", effect, digest, grant.revision, binding.subject, now)
        if consumed == nil then
            tx:rollback()
            return nil, fail("DENIED", consume_error or "call admission denied"), db
        end
    end
    local runtime: RuntimeGrant? = nil
    local runtime_error: Reply? = nil
    if want_runtime then
        runtime, runtime_error = part_surfaces.runtime_on(tx, binding, current, now, loader)
    end
    local _, commit_error = tx:commit()
    if commit_error then return nil, fail("STORAGE", "commit call admission"), db end
    return {grant_id = id, surface = current, loaded = loaded, tool = tool, runtime = runtime, runtime_error = runtime_error}, nil, db
end

function M.admit_call(binding: Binding, current: BoundSurface, name: string): Reply
    local db, failure = open()
    if not db then return failure or fail("STORAGE", "open call authority") end
    local admitted, admit_error, active_db = admit_on(db, binding, current, name, false, nil, false, nil)
    if active_db then active_db:release() end
    if not admitted then return admit_error or fail("DENIED", "call admission denied") end
    return succeed({grant_id = admitted.grant_id})
end

function M.record_external_note(binding: Binding, name: string): Reply
    local reference_id = mcp.TOOL_POLICY_REFS.message
    local policy, policy_error = subject_call.linked(reference_id, "thread record policy")
    if not policy then return policy_error or fail("UNAVAILABLE", "thread record policy is unavailable") end
    local id, id_error = uuid.v7()
    if not id then return fail("STORAGE", tostring(id_error)) end
    return subject_call.call(binding, {policy}, "bee.threads.binding:record", {thread_id = binding.thread_id,
        idempotency_key = id, kind = "message", body = {message_id = id, message_kind = "progress", recipient_ids = {}, content = {text = "MCP tool: " .. name}}})
end

function M.record_external_call(binding: Binding, name: string): Reply
    local db, failure = open()
    if not db then return failure or fail("STORAGE", "open external clients") end
    local rows, err = external_store.by_binding(db, binding.binding_id)
    db:release()
    if not rows or err then return fail("STORAGE", "read external client") end
    if #rows == 0 then return succeed({}) end
    return M.record_external_note(binding, name)
end

M.surface_digest = part_surfaces.surface_digest

-- authorize_mcp runs bearer authentication, drain check, surface resolution,
-- and per-call admission on one database connection and releases it before any
-- external tool or session RPC runs.
function M.authorize_mcp(token: string, action_id: string, host: string,
    read_call: () -> (mcp.Call?, number?, integer?, string?)): (AuthorizeResult?, HttpFault?)
    local current = configuration.current()
    if not current or not configuration.host_matches(host, current.address) then
        return nil, {status = 403, message = "host is not the selected listener"}
    end
    local db, open_failure = open()
    if not db then
        local fault = open_failure and open_failure.error
        return nil, {status = auth_status(fault and fault.code or "STORAGE"), message = fault and fault.message or "open gateway store"}
    end
    local binding, drain, auth_err = part_credentials.authenticate_on(db, token, action_id, "tool", current)
    if not binding or not drain then
        db:release()
        local fault = auth_err and auth_err.error or {code = "UNAUTHENTICATED", message = "refused"}
        return nil, {status = auth_status(fault.code), message = fault.message}
    end
    if drain.past_deadline then
        db:release()
        return nil, {status = 503, message = "the gateway is shutting down"}
    end
    local call, parse_status, parse_code, parse_message = read_call()
    if not call then
        db:release()
        return nil, {status = parse_status or 400, rpc_code = parse_code, message = parse_message or "invalid request"}
    end
    if call.notification or call.method == "initialize" or call.method == "notifications/initialized" or call.method == "ping" then
        db:release()
        return {stage = "protocol", call = call}, nil
    end
    local loaded, surface_err = part_surfaces.load_on(db, binding, false, true)
    if not loaded then
        db:release()
        return {stage = "reply", call = call, reply = surface_err or fail("STORAGE", "read surface")}, nil
    end
    local active_db: sql.DB? = db
    if #loaded.hook_extensions > 0 then
        db:release()
        active_db = nil
        local unsupported = part_surfaces.check_hook_extensions(binding, loaded.hook_extensions)
        if unsupported then return {stage = "reply", call = call, reply = unsupported}, nil end
    end
    local function release()
        if active_db then active_db:release(); active_db = nil end
    end
    if call.method ~= "tools/call" then
        release()
        return {stage = "surface", call = call, binding = binding, loaded = loaded}, nil
    end
    local name = call.params.name
    if type(name) ~= "string" or name == "session" then
        release()
        return {stage = "surface", call = call, binding = binding, loaded = loaded}, nil
    end
    local parameters: Object = call.params
    if name == "call_tool" then
        local forwarded = bounds.object(call.params.arguments)
        if not forwarded or bounds.fields(forwarded, {"name", "arguments"}) or type(forwarded.name) ~= "string" then
            release()
            return {stage = "surface", call = call, binding = binding, loaded = loaded}, nil
        end
        name = forwarded.name
        parameters = {arguments = forwarded.arguments}
    end
    local tool = find_tool(loaded.tools, name)
    if not tool then
        release()
        return {stage = "surface", call = call, binding = binding, loaded = loaded}, nil
    end
    if not active_db then
        local reopened, reopen_failure = open()
        if not reopened then
            return {stage = "reply", call = call, reply = reopen_failure or fail("STORAGE", "open call authority")}, nil
        end
        active_db = reopened
    end
    local admitted, admit_error, final_db = admit_on(active_db, binding, loaded.surface, tool.name, false,
        loaded.resolver.load, tool.name == "application_open", loaded)
    if final_db then final_db:release() end
    if not admitted then
        return {stage = "reply", call = call, reply = admit_error or fail("DENIED", "call admission denied")}, nil
    end
    return {stage = "tool", call = call, binding = binding, loaded = admitted.loaded or loaded, tool = admitted.tool,
        parameters = parameters, grant_id = admitted.grant_id, runtime = admitted.runtime, runtime_error = admitted.runtime_error}, nil
end

return M

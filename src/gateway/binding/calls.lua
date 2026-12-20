-- MIT. Authenticated MCP admission and per-call authority.
local sql = require("sql")
local hash = require("hash")
local uuid = require("uuid")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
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
local part_listener = require("part_listener")
local part_surfaces = require("part_surfaces")
local M = {}
type Object = part_model.Object
type Reply = part_model.Reply
type Binding = part_model.Binding
type BoundSurface = part_model.BoundSurface
type RuntimeGrant = part_model.RuntimeGrant
type LoadedSurface = part_surfaces.LoadedSurface
type Admitted = {grant_id: string?, surface: BoundSurface, loaded: LoadedSurface?, tool: catalog.Tool,
    runtime: RuntimeGrant?, runtime_error: Reply?}
type HttpFault = {status: number, rpc_code: integer?, message: string}
type AuthorizeResult = {stage: "protocol", call: mcp.Call}
    | {stage: "reply", call: mcp.Call, reply: Reply}
    | {stage: "surface", call: mcp.Call, binding: Binding, loaded: LoadedSurface}
    | {stage: "tool", call: mcp.Call, binding: Binding, loaded: LoadedSurface, tool: catalog.Tool,
        parameters: Object, grant_id: string?, runtime: RuntimeGrant?, runtime_error: Reply?}
local fail = part_values.fail
local succeed = part_values.succeed
local now_ms = part_values.now_ms
local open = part_values.open
function M.auth_status(code: string): number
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
local function verify_hooks(db: sql.DB, binding: Binding, loaded: LoadedSurface): (sql.DB?, Reply?)
    if #loaded.hook_extensions == 0 then return db, nil end
    db:release()
    local unsupported = part_surfaces.check_hook_extensions(binding, loaded.hook_extensions)
    if unsupported then return nil, unsupported end
    return open()
end
-- admit_on admits one call of name against current, checking live binding
-- authority and surface consistency inside one SERIALIZABLE transaction. A
-- surface changed since current was read is reloaded once; reread marks the
-- second attempt. Always releases db before returning.
local function admit_on(db: sql.DB, binding: Binding, current: BoundSurface, name: string, reread: boolean,
    loader: trait_access.Loader?, want_runtime: boolean, loaded: LoadedSurface?): (Admitted?, Reply?)
    local available = current.tools or catalog.select(current.configuration.catalog, current.configuration.ceiling,
        current.configuration.base_tools, current.configuration.allowed_traits, current.selection.active)
    local tool = available and find_tool(available, name) or nil
    if not tool then db:release(); return nil, fail("DENIED", "tool is not active in this binding") end
    local tx, err = db:begin({isolation = sql.isolation.SERIALIZABLE})
    if not tx then db:release(); return nil, fail("STORAGE", "begin call admission") end
    local function abort(code: string, message: string): (Admitted?, Reply?) tx:rollback(); db:release(); return nil, fail(code, message) end
    local rows, read_error = binding_store.surface_authority(tx, binding.binding_id)
    local now = now_ms()
    local authority_failure = part_listener.check_authority(tx, rows, read_error, binding, now, "binding no longer admits calls")
    if authority_failure then
        local fault = authority_failure.error or {code = "DENIED", message = "binding no longer admits calls"}
        return abort(fault.code, fault.message)
    end
    local stored, stored_error = surface_store.read(tx, binding.binding_id)
    if stored and (stored.revision ~= current.revision or hash.sha256(stored.surface_json) ~= current.digest) then
        tx:rollback()
        if reread then db:release(); return nil, fail("CONFLICT", "binding surface changed during call admission; retry the call") end
        local fresh_loaded, fresh_failure = part_surfaces.load_on(db, binding, loaded ~= nil)
        if not fresh_loaded then db:release(); return nil, fresh_failure or fail("DENIED", "call surface unavailable") end
        local checked_db, hook_err = verify_hooks(db, binding, fresh_loaded)
        if not checked_db then return nil, hook_err or fail("STORAGE", "open call authority") end
        return admit_on(checked_db, binding, fresh_loaded.surface, name, true, fresh_loaded.loader, want_runtime, fresh_loaded)
    end
    local declaration = current.declaration or (stored and bounds.object(json.decode(stored.surface_json)))
    if not stored or not declaration then return abort("STORAGE", stored_error and stored_error.message or "invalid call surface") end
    local id, authority_error = surface_store.call_authority(tx, binding.binding_id, binding.workspace_id, declaration, name, now,
        current.configuration.catalog.traits, current.configuration.access, loader)
    if authority_error then return abort("DENIED", authority_error.message) end
    if id then
        local grant, read_error = grant_store.read(tx, id)
        if not grant or read_error or grant.workspace_id ~= (binding.workspace_id or "legacy:unscoped") or grant_store.state(grant, now) ~= "active" then
            return abort("DENIED", "consent grant no longer admits calls")
        end
        local effect = assert(uuid.v7())
        local digest = assert(hash.sha256(assert(canonical.encode({binding_id = binding.binding_id, tool = name}))))
        local consumed, consume_error = grant_store.use(tx, grant, "consume", effect, digest, grant.revision, binding.subject, now)
        if consumed == nil then return abort("DENIED", consume_error or "call admission denied") end
    end
    local runtime: RuntimeGrant?, runtime_error: Reply? = nil, nil
    if want_runtime then runtime, runtime_error = part_surfaces.runtime_on(tx, binding, current, now, loader) end
    local _, commit_error = tx:commit()
    db:release()
    if commit_error then return nil, fail("STORAGE", "commit call admission") end
    return {grant_id = id, surface = current, loaded = loaded, tool = tool, runtime = runtime, runtime_error = runtime_error}, nil
end
function M.admit_call(binding: Binding, current: BoundSurface, name: string): Reply
    local db, failure = open()
    if not db then return failure or fail("STORAGE", "open call authority") end
    local admitted, admit_error = admit_on(db, binding, current, name, false, nil, false, nil)
    if not admitted then return admit_error or fail("DENIED", "call admission denied") end
    return succeed({grant_id = admitted.grant_id})
end
function M.record_external_note(binding: Binding, name: string): Reply
    local policy, policy_error = subject_call.linked(mcp.TOOL_POLICY_REFS.message, "thread record policy")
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
function M.external_name(binding_id: string): string?
    local db = open()
    if not db then return nil end
    local rows = external_store.by_binding(db, binding_id)
    db:release()
    local row = rows and #rows == 1 and bounds.object(rows[1])
    return row and bounds.line(row.name, 80) or nil
end
-- authorize_mcp runs bearer authentication, drain check, surface resolution,
-- and per-call admission on one database connection and releases it before any
-- external tool or session RPC runs.
function M.authorize_mcp(token: string, action_id: string, host: string,
    read_call: () -> (mcp.Call?, number?, integer?, string?)): (AuthorizeResult?, HttpFault?)
    local db, binding, _, auth_err = part_credentials.admit_transport_on(token, action_id, "tool", host)
    if not db or not binding then
        local fault = auth_err and auth_err.error or {code = "UNAUTHENTICATED", message = "refused"}
        return nil, {status = M.auth_status(fault.code), message = fault.message}
    end
    local call, parse_status, parse_code, parse_message = read_call()
    if not call then db:release(); return nil, {status = parse_status or 400, rpc_code = parse_code, message = parse_message or "invalid request"} end
    if call.notification or call.method == "initialize" or call.method == "notifications/initialized" or call.method == "ping" then
        db:release()
        return {stage = "protocol", call = call}, nil
    end
    local loaded, surface_err = part_surfaces.load_on(db, binding, true)
    if not loaded then db:release(); return {stage = "reply", call = call, reply = surface_err or fail("STORAGE", "read surface")}, nil end
    local tool: catalog.Tool? = nil
    local parameters: Object = call.params
    if call.method == "tools/call" then
        local name = call.params.name
        if type(name) == "string" and name ~= "session" then
            if name == "call_tool" then
                local forwarded = bounds.object(call.params.arguments)
                if forwarded and not bounds.fields(forwarded, {"name", "arguments"}) and type(forwarded.name) == "string" then
                    name, parameters = forwarded.name, {arguments = forwarded.arguments}
                else
                    name = nil
                end
            end
            if type(name) == "string" then tool = find_tool(loaded.tools, name) end
        end
    end
    if not tool then
        db:release()
        local unsupported = part_surfaces.check_hook_extensions(binding, loaded.hook_extensions)
        if unsupported then return {stage = "reply", call = call, reply = unsupported}, nil end
        return {stage = "surface", call = call, binding = binding, loaded = loaded}, nil
    end
    local active_db, hook_err = verify_hooks(db, binding, loaded)
    if not active_db then return {stage = "reply", call = call, reply = hook_err or fail("STORAGE", "open call authority")}, nil end
    local admitted, admit_error = admit_on(active_db, binding, loaded.surface, tool.name, false,
        loaded.loader, tool.name == "application_open", loaded)
    if not admitted then return {stage = "reply", call = call, reply = admit_error or fail("DENIED", "call admission denied")}, nil end
    return {stage = "tool", call = call, binding = binding, loaded = admitted.loaded or loaded, tool = admitted.tool,
        parameters = parameters, grant_id = admitted.grant_id, runtime = admitted.runtime, runtime_error = admitted.runtime_error}, nil
end
return M

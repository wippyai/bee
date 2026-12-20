local sql = require("sql")
local funcs = require("funcs")
local json = require("json")
local hash = require("hash")
local registry = require("registry")
local security = require("security")
local time = require("time")
local bounds = require("bounds")
local canonical = require("canonical")
local clock = require("clock")
local fencing = require("fencing")
local M = {}
type Object = {[string]: unknown}
type GrantState = "active" | "revoked" | "expired" | "exhausted"
type Grant = {grant_id: string, domain: string, owner_node: string, workspace_id: string, requester_id: string,
    granted_by: string, granted_definition: string?, subject: Object, scope: Object, terms: Object, provenance: Object,
    metadata: Object, state: string, revision: integer, used: integer, reserved: integer, until_ms: integer?, max_uses: integer?,
    created_at: string, approval_id: string?, decision_id: string?, revoked_at: string?, revoked_by: string?}
local function execute(tx: sql.Transaction | sql.DB, statement: string, args: {unknown}): string?
    local _, err = tx:execute(statement,args)
    return err and tostring(err) or nil
end
local function execute_one(tx: sql.Transaction | sql.DB, statement: string, args: {unknown}): (boolean, string?)
    local result, err = tx:execute(statement, args)
    if err then return false, tostring(err) end
    local info = bounds.object(result)
    return info ~= nil and info.rows_affected == 1, nil
end
local function decode_state(value: unknown): GrantState?
    if value == "active" then return "active" end
    if value == "revoked" then return "revoked" end
    if value == "expired" then return "expired" end
    if value == "exhausted" then return "exhausted" end
    return nil
end
function M.principal(fallback: string): (string,string?)
    local actor = security.actor()
    if not actor then return fallback,nil end
    local metadata = bounds.object(actor:meta())
    return actor:id(),metadata and bounds.id(metadata.definition_id)
end
function M.permanent_allowed(domain: string): boolean
    local entries, err = registry.find({["meta.type"] = "bee.approvals.grant-policy",["meta.domain"] = domain})
    if not entries or err or #entries ~= 1 then return false end
    local meta = bounds.object(entries[1].meta)
    return meta ~= nil and meta.allow_permanent == true
end
function M.identity(domain: string, owner: string, workspace: string, key: string): string
    return domain .. "-" .. assert(hash.sha256(assert(canonical.encode({owner = owner,workspace = workspace,key = key}))))
end
function M.state(grant: Grant, now: integer): string
    if grant.state == "revoked" then return "revoked" end
    if grant.until_ms and grant.until_ms <= now then return "expired" end
    if grant.max_uses and grant.used + grant.reserved >= grant.max_uses then return "exhausted" end
    return grant.state
end
function M.decode(raw: unknown): (Grant?, string?)
    local row = bounds.object(raw)
    if not row then return nil,"grant record is corrupt" end
    local id, domain, owner, workspace = bounds.id(row.grant_id),bounds.id(row.domain),bounds.id(row.owner_node),bounds.id(row.workspace_id)
    local requester, issuer = bounds.id(row.requester_id),bounds.id(row.granted_by)
    local state = decode_state(row.state)
    local revision, used, reserved = bounds.integer(row.revision),bounds.integer(row.used),bounds.integer(row.reserved)
    local subject = type(row.subject_json) == "string" and bounds.object(json.decode(row.subject_json)) or bounds.object(row.subject)
    local scope = type(row.scope_json) == "string" and bounds.object(json.decode(row.scope_json)) or bounds.object(row.scope)
    local terms = type(row.terms_json) == "string" and bounds.object(json.decode(row.terms_json)) or bounds.object(row.terms)
    local provenance = type(row.provenance_json) == "string" and bounds.object(json.decode(row.provenance_json)) or bounds.object(row.provenance)
    local metadata = type(row.metadata_json) == "string" and bounds.object(json.decode(row.metadata_json)) or bounds.object(row.metadata)
    local created = bounds.timestamp(row.created_at)
    if not created and provenance and provenance.kind == "legacy" and type(row.created_at) == "string" then
        local instant = time.parse("2006-01-02T15:04:05Z07:00",row.created_at)
        if instant then created = clock.utc(instant) end
    end
    if not id or not domain or not owner or not workspace or not requester or not issuer or not state or not revision
        or revision < 1 or not used or used < 0 or not reserved or reserved < 0 or not subject or not scope or not terms
        or not provenance or not metadata or not created then return nil,"grant record is corrupt" end
    return {grant_id = id,domain = domain,owner_node = owner,workspace_id = workspace,requester_id = requester,
        granted_by = issuer,granted_definition = bounds.id(row.granted_definition),subject = subject,scope = scope,terms = terms,
        provenance = provenance,metadata = metadata,state = state,revision = revision,used = used,reserved = reserved,
        until_ms = bounds.integer(row.until_ms),max_uses = bounds.integer(row.max_uses),created_at = created,
        approval_id = bounds.id(row.approval_id),decision_id = bounds.id(row.decision_id),revoked_at = bounds.timestamp(row.revoked_at),revoked_by = bounds.id(row.revoked_by)},nil
end
function M.read(tx: sql.Transaction | sql.DB, id: string): (Grant?, string?)
    local rows, err = tx:query("SELECT * FROM bee_approval_grants WHERE grant_id = ?",{id})
    if not rows or err then return nil,"read grant: " .. tostring(err) end
    if #rows == 0 then return nil,nil end
    local grant, invalid = M.decode(rows[1])
    if not grant then return nil,invalid end
    local context_error = M.observe(tx,grant)
    if context_error then return nil,context_error end
    return grant,nil
end
function M.observe(tx: sql.Transaction | sql.DB, grant: Grant): string?
    if grant.terms.kind ~= "binding" then return nil end
    local entries, err = registry.find({["meta.type"] = "bee.approvals.grant-context",["meta.domain"] = grant.domain})
    if not entries or err then return "grant context discovery: " .. tostring(err) end
    if #entries ~= 1 then
        local ids: {string} = {}
        for _, entry in ipairs(entries) do ids[#ids + 1] = entry.id end
        return "grant context is not uniquely registered for " .. grant.domain .. " (" .. tostring(#entries) .. ": " .. table.concat(ids,",") .. ")"
    end
    local meta = assert(bounds.object(entries[1].meta))
    local fields: {[string]: string} = {}
    for _, name in ipairs({"table_name","identity_field","expires_field","revoked_field","sealed_field"}) do
        local field = bounds.text(meta[name],128)
        if not field or not field:match("^[a-z][a-z0-9_]*$") then return "invalid grant context projection" end
        fields[name] = field
    end
    local key = bounds.id(meta.metadata_key)
    local identity = key and bounds.id(grant.metadata[key])
    if not identity then return "grant context identity is missing" end
    local rows, query_error = tx:query("SELECT " .. fields.expires_field .. " AS expires_at," .. fields.revoked_field .. " AS revoked_at," .. fields.sealed_field .. " AS sealed_at FROM " .. fields.table_name .. " WHERE " .. fields.identity_field .. " = ?",{identity})
    if not rows or query_error then return "read grant context: " .. tostring(query_error) end
    if #rows ~= 1 then grant.state = "revoked"; return nil end
    local row = assert(bounds.object(rows[1]))
    if row.revoked_at ~= nil or row.sealed_at ~= nil then grant.state = "revoked" end
    local expires = bounds.text(row.expires_at,64)
    local instant = expires and (clock.parse(expires) or time.parse("2006-01-02T15:04:05Z07:00",expires))
    if not instant then return "grant context expiry is invalid" end
    local deadline = math.floor(instant:unix_nano() / 1000000)
    if not grant.until_ms or deadline < grant.until_ms then grant.until_ms = deadline end
    return nil
end
-- history records each grant event with its actor and, in the body, the
-- application definition that actor acts through: the granter's for its
-- creation, the authenticated caller's for a later change.
function M.history(tx: sql.Transaction | sql.DB, grant: Grant, kind: string, actor: string, body: Object, at: string): string?
    local current, definition = M.principal(actor)
    if kind == "grant.created" or kind == "grant.migrated" then definition = grant.granted_definition
    elseif current ~= actor then definition = nil end
    local recorded: Object = {}
    for key, value in pairs(body) do recorded[key] = value end
    recorded.actor_definition = definition
    return execute(tx,"INSERT INTO bee_approval_grant_history(grant_id,revision,kind,actor_id,body_json,at) VALUES (?,?,?,?,?,?)",
        {grant.grant_id,grant.revision,kind,actor,canonical.encode(recorded),at})
end
function M.create(tx: sql.Transaction | sql.DB, grant: Grant, allow_permanent: boolean?): string?
    if grant.terms.kind == "until_revoked" and grant.provenance.kind ~= "legacy" and allow_permanent ~= true and not M.permanent_allowed(grant.domain) then return "FORBIDDEN: policy does not permit persistent grants" end
    local err = execute(tx,[[INSERT INTO bee_approval_grants(grant_id,approval_id,decision_id,subject_json,scope_json,terms_json,state,revision,used,reserved,until_ms,max_uses,created_at,domain,owner_node,workspace_id,requester_id,granted_by,granted_definition,provenance_json,metadata_json,revoked_at,revoked_by) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)]],
        {grant.grant_id,grant.approval_id or sql.NULL,grant.decision_id or sql.NULL,canonical.encode(grant.subject),canonical.encode(grant.scope),canonical.encode(grant.terms),grant.state,grant.revision,grant.used,grant.reserved,grant.until_ms or sql.NULL,grant.max_uses or sql.NULL,grant.created_at,grant.domain,grant.owner_node,grant.workspace_id,grant.requester_id,grant.granted_by,grant.granted_definition or sql.NULL,canonical.encode(grant.provenance),canonical.encode(grant.metadata),grant.revoked_at or sql.NULL,grant.revoked_by or sql.NULL})
    if err then return err end
    return M.history(tx,grant,"grant.created",grant.granted_by,grant.provenance,grant.created_at)
end
local function fence_traits(tx: sql.Transaction | sql.DB, grant: Grant, at: string): string?
    local proposal = bounds.object(grant.scope.parameters)
    local payload = proposal and bounds.object(proposal.payload)
    if grant.domain ~= "gateway_access" or #(payload and bounds.array(payload.declarations, 16) or {}) == 0 then return nil end
    return fencing.revoke(tx, grant.grant_id, at)
end
local function revoke_effects(tx: sql.Transaction | sql.DB, grant: Grant): string?
    local bindings, binding_error = tx:query("SELECT destination,effect_id,context_json FROM bee_approval_grant_effects WHERE grant_id = ?", {grant.grant_id})
    if not bindings or binding_error then return "Read grant revocation effects: " .. tostring(binding_error) end
    for _, binding in ipairs(bindings) do
        local effects, discovery_error = registry.find({["meta.type"] = "bee.approvals.grant-revocation-effect",
            ["meta.domain"] = grant.domain, ["meta.destination"] = binding.destination})
        if not effects or discovery_error or #effects ~= 1 then return "Grant revocation effect destination is unavailable: " .. tostring(binding.destination) end
        local problem, call_error = funcs.call(effects[1].id, {grant_id = grant.grant_id, effect_id = binding.effect_id, context = json.decode(binding.context_json)})
        if problem ~= nil or call_error then return "Revoke grant effect: " .. tostring(call_error or problem) end
    end
    return nil
end

function M.revoke(tx: sql.Transaction | sql.DB, grant: Grant, expected: integer, actor: string, now: integer, history_kind: string?, history_body: Object?): string?
    local rows, query_error = tx:query("SELECT * FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id})
    if not rows or query_error then return "read grant revocation: " .. tostring(query_error) end
    if #rows ~= 1 then return "NOT_FOUND: grant is missing" end
    local live, read_error = M.decode(rows[1])
    if not live then return read_error end
    if live.state == "revoked" then
        grant.state,grant.revision,grant.revoked_at,grant.revoked_by = live.state,live.revision,live.revoked_at,live.revoked_by
        return revoke_effects(tx, grant)
    end
    if live.revision ~= grant.revision or grant.revision ~= expected then return "CONFLICT: grant revision differs" end
    local at = clock.stamp(now)
    local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET state = 'revoked',revision = revision + 1,revoked_at = ?,revoked_by = ? WHERE grant_id = ? AND revision = ? AND state <> 'revoked'",{at,actor,grant.grant_id,expected})
    if update_error then return update_error end
    if not updated then return "CONFLICT: grant revision differs" end
    local err = execute(tx,"UPDATE bee_approval_grant_uses SET state = 'fenced' WHERE grant_id = ? AND state = 'reserved'",{grant.grant_id})
    if err then return err end
    err = revoke_effects(tx, grant)
    if err then return err end
    err = fence_traits(tx, grant, at)
    if err then return err end
    grant.state,grant.revision,grant.revoked_at,grant.revoked_by = "revoked",grant.revision + 1,at,actor
    return M.history(tx,grant,history_kind or "grant.revoked",actor,history_body or {},at)
end
function M.expire(tx: sql.Transaction | sql.DB, grant: Grant, now: integer): string?
    if grant.state ~= "active" or not grant.until_ms or grant.until_ms > now then return nil end
    local at = clock.stamp(now)
    local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET state = 'expired',revision = revision + 1 WHERE grant_id = ? AND revision = ? AND state = 'active' AND until_ms IS NOT NULL AND until_ms <= ?",{grant.grant_id,grant.revision,now})
    if update_error then return update_error end
    if not updated then return "CONFLICT: grant revision differs" end
    local err = execute(tx,"UPDATE bee_approval_grant_uses SET state = 'fenced' WHERE grant_id = ? AND state = 'reserved'",{grant.grant_id})
    if err then return err end
    err = fence_traits(tx, grant, at)
    if err then return err end
    grant.state,grant.revision = "expired",grant.revision + 1
    return M.history(tx,grant,"grant.expired",grant.owner_node,{},at)
end
function M.use(tx: sql.Transaction | sql.DB, grant: Grant, operation: string, effect_key: string, digest: string, expected: integer, actor: string, now: integer): (boolean?, string?)
    local rows, query_error = tx:query("SELECT request_digest,state FROM bee_approval_grant_uses WHERE grant_id = ? AND effect_key = ?",{grant.grant_id,effect_key})
    if not rows or query_error then return nil,"read grant use" end
    local prior = #rows == 1 and rows[1] or nil
    if prior and prior.request_digest ~= digest then return nil,"CONFLICT: effect scope differs" end
    if prior and prior.state == "admitted" and (operation == "admit" or operation == "consume") then return true,nil end
    if operation == "release" and prior and prior.state == "released" then return true,nil end
    local live, read_error = M.read(tx,grant.grant_id)
    if not live then return nil,read_error or "NOT_FOUND: grant is missing" end
    local state = M.state(live,now)
    if state == "revoked" or state == "expired" then return nil,"DENIED: grant is " .. state end
    if prior and prior.state == "reserved" and operation == "reserve" then return true,nil end
    if expected ~= grant.revision or live.revision ~= grant.revision then return nil,"CONFLICT: grant revision differs" end
    local at = clock.stamp(now)
    if operation == "reserve" then
        if state ~= "active" then return nil,"DENIED: grant is " .. state end
        if prior then return nil,"CONFLICT: effect use already ended" end
        local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET reserved = reserved + 1,revision = revision + 1 WHERE grant_id = ? AND revision = ? AND state = 'active' AND (until_ms IS NULL OR until_ms > ?) AND (max_uses IS NULL OR used + reserved < max_uses)",{grant.grant_id,expected,now})
        if update_error then return nil,update_error end
        if not updated then return nil,"CONFLICT: grant cannot reserve another effect" end
        local err = execute(tx,"INSERT INTO bee_approval_grant_uses(grant_id,effect_key,request_digest,state,created_at) VALUES (?,?,?,'reserved',?)",{grant.grant_id,effect_key,digest,at})
        if err then return nil,err end
        grant.reserved = grant.reserved + 1
    elseif operation == "consume" then
        if prior or state ~= "active" then return nil,"DENIED: grant cannot admit another effect" end
        local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET used = used + 1,revision = revision + 1 WHERE grant_id = ? AND revision = ? AND state = 'active' AND (until_ms IS NULL OR until_ms > ?) AND (max_uses IS NULL OR used + reserved < max_uses)",{grant.grant_id,expected,now})
        if update_error then return nil,update_error end
        if not updated then return nil,"DENIED: grant cannot admit another effect" end
        local err = execute(tx,"INSERT INTO bee_approval_grant_uses(grant_id,effect_key,request_digest,state,created_at,admitted_at) VALUES (?,?,?,'admitted',?,?)",{grant.grant_id,effect_key,digest,at,at})
        if err then return nil,err end
        grant.used = grant.used + 1
    elseif operation == "admit" or operation == "release" then
        if not prior or prior.state ~= "reserved" then return nil,"CONFLICT: effect is not reserved" end
        local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET reserved = reserved - 1,used = used + ?,revision = revision + 1 WHERE grant_id = ? AND revision = ? AND state = 'active' AND reserved > 0 AND (until_ms IS NULL OR until_ms > ?)",{operation == "admit" and 1 or 0,grant.grant_id,expected,now})
        if update_error then return nil,update_error end
        if not updated then return nil,"CONFLICT: grant cannot settle reservation" end
        local settled, settle_error = execute_one(tx,"UPDATE bee_approval_grant_uses SET state = ?,admitted_at = ? WHERE grant_id = ? AND effect_key = ? AND state = 'reserved'",{operation == "admit" and "admitted" or "released",operation == "admit" and at or sql.NULL,grant.grant_id,effect_key})
        if settle_error then return nil,settle_error end
        if not settled then return nil,"CONFLICT: effect is not reserved" end
        grant.reserved = grant.reserved - 1
        if operation == "admit" then grant.used = grant.used + 1 end
    else return nil,"INVALID_ARGUMENT: unknown grant use operation" end
    grant.revision = grant.revision + 1
    local history_error = M.history(tx,grant,"grant." .. operation,actor,{effect_key = effect_key,request_digest = digest},at)
    if history_error then return nil,history_error end
    return false,nil
end
type Filter = {domain: string, owner_node: string, workspace_id: string, metadata_key: string?, metadata_value: string?, approval_id: string?, active: boolean?}
function M.find(tx: sql.Transaction | sql.DB, filter: Filter): ({Grant}?, string?)
    local statement = "SELECT * FROM bee_approval_grants WHERE domain = ? AND owner_node = ? AND workspace_id = ?"
    local args: {unknown} = {filter.domain,filter.owner_node,filter.workspace_id}
    if filter.metadata_key then
        statement = statement .. " AND json_extract(metadata_json,?) = ?"
        args[#args + 1] = "$." .. filter.metadata_key
        args[#args + 1] = filter.metadata_value
    end
    if filter.approval_id then
        statement = statement .. " AND approval_id = ?"
        args[#args + 1] = filter.approval_id
    end
    if filter.active then statement = statement .. " AND state = 'active'" end
    local rows, err = tx:query(statement .. " ORDER BY created_at DESC,grant_id",args)
    if not rows or err then return nil,"read grants: " .. tostring(err) end
    local found: {Grant} = {}
    for _, raw in ipairs(rows) do
        local grant, invalid = M.decode(raw)
        if not grant then return nil,invalid end
        found[#found + 1] = grant
    end
    return found,nil
end
function M.count_active(tx: sql.Transaction | sql.DB, domain: string, owner: string, workspace: string, now: integer): (integer?, string?)
    local rows, err = tx:query("SELECT COUNT(*) AS count FROM bee_approval_grants WHERE domain = ? AND owner_node = ? AND workspace_id = ? AND state = 'active' AND (until_ms IS NULL OR until_ms > ?) AND (max_uses IS NULL OR used + reserved < max_uses)",{domain,owner,workspace,now})
    if not rows or err then return nil,"count grants: " .. tostring(err) end
    local count = #rows == 1 and bounds.integer(rows[1].count)
    if not count or count < 0 then return nil,"invalid grant count" end
    return count,nil
end
function M.register_effect(tx: sql.Transaction | sql.DB, grant: string, destination: string, effect: string, context: Object): string?
    return execute(tx,"INSERT INTO bee_approval_grant_effects(grant_id,destination,effect_id,context_json) VALUES (?,?,?,?)",{grant,destination,effect,canonical.encode(context)})
end
function M.retire_effect(tx: sql.Transaction | sql.DB, destination: string, effect: string): string?
    return execute(tx,"DELETE FROM bee_approval_grant_effects WHERE destination = ? AND effect_id = ?",{destination,effect})
end
-- forget_requester deletes the grants of one domain a requester holds, with
-- their revocation effects; their history and uses go with them.
function M.forget_requester(tx: sql.Transaction | sql.DB, domain: string, requester: string): string?
    local err = execute(tx,"DELETE FROM bee_approval_grant_effects WHERE grant_id IN (SELECT grant_id FROM bee_approval_grants WHERE domain = ? AND requester_id = ?)",{domain,requester})
    if err then return err end
    return execute(tx,"DELETE FROM bee_approval_grants WHERE domain = ? AND requester_id = ?",{domain,requester})
end
function M.convert_decision(tx: sql.Transaction | sql.DB, record: Grant): string?
    local existing, err = M.read(tx,record.grant_id)
    if not existing then return err or "legacy decision grant is missing" end
    if existing.domain ~= "decision" then return "legacy grant is not a decision" end
    record.revision = existing.revision + 1
    record.decision_id = existing.decision_id
    if existing.state == "revoked" then record.state,record.revoked_at,record.revoked_by = "revoked",existing.revoked_at,existing.revoked_by end
    err = execute(tx,"UPDATE bee_approval_grants SET domain = ?,subject_json = ?,scope_json = ?,terms_json = ?,state = ?,revision = ?,used = 0,reserved = 0,until_ms = NULL,max_uses = NULL,provenance_json = ?,metadata_json = ?,granted_by = ? WHERE grant_id = ?",{record.domain,canonical.encode(record.subject),canonical.encode(record.scope),canonical.encode(record.terms),record.state,record.revision,canonical.encode(record.provenance),canonical.encode(record.metadata),record.granted_by,record.grant_id})
    if err then return err end
    return M.history(tx,record,"grant.migrated",record.granted_by,record.provenance,record.created_at)
end
return M

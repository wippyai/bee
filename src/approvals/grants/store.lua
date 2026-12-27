local sql = require("sql")
local json = require("json")
local hash = require("hash")
local security = require("security")
local bounds = require("bounds")
local canonical = require("canonical")
local clock = require("clock")
local fencing = require("fencing")
local revocation = require("revocation")
local ended = require("ended")
local M = {}
type Object = {[string]: unknown}
-- What an attempt holds; such a grant ends with the attempt.
M.ATTEMPT = "attempt"
type GrantState = "active" | "revoked" | "expired" | "exhausted"
type Grant = {grant_id: string, domain: string, owner_node: string, workspace_id: string, requester_id: string,
    granted_by: string, granted_definition: string?, subject: Object, scope: Object, terms: Object, provenance: Object,
    metadata: Object, state: string, revision: integer, used: integer, until_ms: integer?, max_uses: integer?,
    created_at: string, approval_id: string?, decision_id: string?, revoked_at: string?, revoked_by: string?, revoked_definition: string?}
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
-- The domains whose grants may stand until the person revokes them; a window
-- stands so only under an approver policy that says so.
local STANDING: {[string]: boolean} = {profile_choices = true,session_access = true,docker_environment = true,approval_window = true}
function M.identity(domain: string, owner: string, workspace: string, key: string): string
    return domain .. "-" .. assert(hash.sha256(assert(canonical.encode({owner = owner,workspace = workspace,key = key}))))
end
function M.state(grant: Grant, now: integer): string
    if grant.state == "revoked" then return "revoked" end
    if grant.until_ms and grant.until_ms <= now then return "expired" end
    if grant.max_uses and grant.used >= grant.max_uses then return "exhausted" end
    return grant.state
end
function M.decode(raw: unknown): (Grant?, string?)
    local row = bounds.object(raw)
    if not row then return nil,"grant record is corrupt" end
    local id, domain, owner, workspace = bounds.id(row.grant_id),bounds.id(row.domain),bounds.id(row.owner_node),bounds.id(row.workspace_id)
    local requester, issuer = bounds.id(row.requester_id),bounds.id(row.granted_by)
    local state = decode_state(row.state)
    local revision, used = bounds.integer(row.revision),bounds.integer(row.used)
    local subject = type(row.subject_json) == "string" and bounds.object(json.decode(row.subject_json)) or bounds.object(row.subject)
    local scope = type(row.scope_json) == "string" and bounds.object(json.decode(row.scope_json)) or bounds.object(row.scope)
    local terms = type(row.terms_json) == "string" and bounds.object(json.decode(row.terms_json)) or bounds.object(row.terms)
    local provenance = type(row.provenance_json) == "string" and bounds.object(json.decode(row.provenance_json)) or bounds.object(row.provenance)
    local metadata = type(row.metadata_json) == "string" and bounds.object(json.decode(row.metadata_json)) or bounds.object(row.metadata)
    local created = bounds.timestamp(row.created_at)
    if not id or not domain or not owner or not workspace or not requester or not issuer or not state or not revision
        or revision < 1 or not used or used < 0 or not subject or not scope or not terms
        or not provenance or not metadata or not created then return nil,"grant record is corrupt" end
    return {grant_id = id,domain = domain,owner_node = owner,workspace_id = workspace,requester_id = requester,
        granted_by = issuer,granted_definition = bounds.id(row.granted_definition),subject = subject,scope = scope,terms = terms,
        provenance = provenance,metadata = metadata,state = state,revision = revision,used = used,
        until_ms = bounds.integer(row.until_ms),max_uses = bounds.integer(row.max_uses),created_at = created,
        approval_id = bounds.id(row.approval_id),decision_id = bounds.id(row.decision_id),revoked_at = bounds.timestamp(row.revoked_at),revoked_by = bounds.id(row.revoked_by),revoked_definition = bounds.id(row.revoked_definition)},nil
end
local function decoded(rows: {unknown}?, err: unknown): ({Grant}?, string?)
    if not rows or err then return nil,"read grants: " .. tostring(err) end
    local found: {Grant} = {}
    for _, raw in ipairs(rows) do
        local grant, invalid = M.decode(raw)
        if not grant then return nil,invalid end
        found[#found + 1] = grant
    end
    return found,nil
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
-- observe reads a grant given to one agent connection or to one attempt as
-- its holder stands: it ends with the holder.
function M.observe(tx: sql.Transaction | sql.DB, grant: Grant): string?
    if grant.domain == M.ATTEMPT then
        -- What an ended agent left running still uses its folders.
        local rows, err = tx:query("SELECT 1 FROM bee_attempts WHERE attempt_id = ? AND execution_state NOT IN ('exited','start_failed') AND (execution_state <> 'stopping' OR exit_source IS NOT NULL)",{grant.requester_id})
        if not rows or err then return "read grant attempt: " .. tostring(err) end
        if #rows == 0 then grant.state = "revoked" end
        return nil
    end
    if grant.terms.kind ~= "binding" then return nil end
    local rows, err = tx:query("SELECT b.expires_at,b.revoked_at,b.sealed_at,a.execution_state FROM bee_gateway_bindings b LEFT JOIN bee_attempts a ON a.attempt_id = b.attempt_id WHERE b.binding_id = ?",{grant.metadata.binding_id or sql.NULL})
    if not rows or err then return "read grant connection: " .. tostring(err) end
    local held = rows[1]
    if not held or held.revoked_at ~= nil or held.sealed_at ~= nil then grant.state = "revoked"; return nil end
    -- A connection of an attempt names no expiry: it lives as long as it.
    if held.expires_at == nil then
        if held.execution_state == nil or held.execution_state == "stopping" or held.execution_state == "exited" or held.execution_state == "start_failed" then grant.state = "revoked" end
        return nil
    end
    local instant = clock.parse(held.expires_at)
    if not instant then return "grant connection expiry is invalid" end
    local deadline = math.floor(instant:unix_nano() / 1000000)
    if not grant.until_ms or deadline < grant.until_ms then grant.until_ms = deadline end
    return nil
end
-- Terms is what an approved request grants: its requester holds the exact
-- proposal the person read, for as long and as often as the terms say.
type Terms = {domain: string, audience: string?, terms: Object, metadata: Object, until_ms: integer?, max_uses: integer?,
    subject: string?, scope: Object?}
type Issue = (Terms) -> string?
-- issue gives the owner of an ending request the one grant write it may make:
-- the grant of that request, named after it.
function M.issue(tx: sql.Transaction | sql.DB, request: ended.Ended): Issue
    return function(terms: Terms): string?
        if request.outcome ~= "approved" or not request.decider_id then return "FORBIDDEN: only an approved request grants" end
        return M.create(tx,{grant_id = request.approval_id .. ":grant",approval_id = request.approval_id,decision_id = request.decision_id,
            domain = terms.domain,owner_node = request.owner_node,workspace_id = request.workspace_id,requester_id = request.requester_id,
            granted_by = request.decider_id,granted_definition = request.decider_definition,
            subject = {principal_id = terms.subject or request.requester_id,audience = terms.audience},scope = terms.scope or {type = "exact",parameters = request.proposal},
            terms = terms.terms,provenance = {kind = "decision",approval_id = request.approval_id,reviewed_digest = request.reviewed_digest},
            metadata = terms.metadata,state = "active",revision = 1,used = 0,until_ms = terms.until_ms,max_uses = terms.max_uses,
            created_at = request.at})
    end
end
-- Consent is a grant no pending request ends in: what the person or the host
-- does, a request the person already approved, or a holder's delegation
-- under the grant it holds. consent writes who granted it from that basis.
type Decided = {approval_id: string, decision_id: string, decider_id: string, decider_definition: string?}
type Consent = {grant_id: string, domain: string, owner_node: string, workspace_id: string, holder: string?, actor: string, subject: Object, scope: Object,
    terms: Object, metadata: Object, until_ms: integer?, kind: "consent" | "host_policy", source: string, parent: Grant?, decided: Decided?, now: integer}
function M.consent(tx: sql.Transaction | sql.DB, item: Consent): (Grant?, string?)
    local issuer, definition = M.principal(item.actor)
    local parent, decided = item.parent,item.decided
    local provenance: Object = {kind = item.kind,source = item.source,consenting_actor = issuer}
    local by, by_definition = issuer,definition
    if decided then
        provenance = {kind = item.kind,source = item.source,consenting_actor = decided.decider_id,approval_id = decided.approval_id,proposed_by = issuer}
        by,by_definition = decided.decider_id,decided.decider_definition
    elseif parent then
        local refused = M.allowed(tx,parent,parent.requester_id,item.workspace_id,item.now)
        if refused then return nil,refused end
        provenance = {kind = "delegated",source = item.source,approving_grant_id = parent.grant_id,delegated_actor = issuer}
        by,by_definition = parent.granted_by,parent.granted_definition
    end
    local grant: Grant = {grant_id = item.grant_id,approval_id = decided and decided.approval_id or nil,decision_id = decided and decided.decision_id or nil,
        domain = item.domain,owner_node = item.owner_node,workspace_id = item.workspace_id,requester_id = item.holder or issuer,granted_by = by,granted_definition = by_definition,
        subject = item.subject,scope = item.scope,terms = item.terms,provenance = provenance,metadata = item.metadata,state = "active",revision = 1,used = 0,
        until_ms = item.until_ms,created_at = clock.stamp(item.now)}
    local err = M.create(tx,grant)
    if err then return nil,err end
    return grant,nil
end
-- create writes one grant row. Only this module and the approval owner call
-- it; every other owner issues, uses and revokes.
function M.create(tx: sql.Transaction | sql.DB, grant: Grant): string?
    if grant.terms.kind == "until_revoked" and not STANDING[grant.domain] then return "FORBIDDEN: policy does not permit persistent grants" end
    local err = execute(tx,[[INSERT INTO bee_approval_grants(grant_id,approval_id,decision_id,subject_json,scope_json,terms_json,state,revision,used,until_ms,max_uses,created_at,domain,owner_node,workspace_id,requester_id,granted_by,granted_definition,provenance_json,metadata_json,revoked_at,revoked_by) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)]],
        {grant.grant_id,grant.approval_id or sql.NULL,grant.decision_id or sql.NULL,canonical.encode(grant.subject),canonical.encode(grant.scope),canonical.encode(grant.terms),grant.state,grant.revision,grant.used,grant.until_ms or sql.NULL,grant.max_uses or sql.NULL,grant.created_at,grant.domain,grant.owner_node,grant.workspace_id,grant.requester_id,grant.granted_by,grant.granted_definition or sql.NULL,canonical.encode(grant.provenance),canonical.encode(grant.metadata),grant.revoked_at or sql.NULL,grant.revoked_by or sql.NULL})
    return err
end
local function fence_traits(tx: sql.Transaction | sql.DB, grant: Grant, at: string): string?
    local proposal = bounds.object(grant.scope.parameters)
    local payload = proposal and bounds.object(proposal.payload)
    if grant.domain ~= "gateway_access" or #(payload and bounds.array(payload.declarations, 16) or {}) == 0 then return nil end
    return fencing.revoke(tx, grant.grant_id, at)
end
-- title says in a few words what a grant gave.
function M.title(grant: Grant): string
    local parameters = bounds.object(grant.scope.parameters)
    if grant.domain == M.ATTEMPT and parameters then return "access to folder " .. tostring(parameters.name) end
    return "an approval this agent rests on"
end
-- revoke ends a grant once and marks what rests on it, all in the caller's
-- transaction; its owners act on the committed rows.
function M.revoke(tx: sql.Transaction | sql.DB, grant: Grant, expected: integer, actor: string, now: integer): string?
    local rows, query_error = tx:query("SELECT * FROM bee_approval_grants WHERE grant_id = ?",{grant.grant_id})
    if not rows or query_error then return "read grant revocation: " .. tostring(query_error) end
    if #rows ~= 1 then return "NOT_FOUND: grant is missing" end
    local live, read_error = M.decode(rows[1])
    if not live then return read_error end
    if live.state == "revoked" then
        if expected ~= live.revision and expected ~= live.revision - 1 then return "CONFLICT: grant revision differs" end
        grant.state,grant.revision,grant.revoked_at,grant.revoked_by = live.state,live.revision,live.revoked_at,live.revoked_by
        return nil
    end
    if live.revision ~= grant.revision or grant.revision ~= expected then return "CONFLICT: grant revision differs" end
    local at = clock.stamp(now)
    local current, authenticated = M.principal(actor)
    local definition = current == actor and authenticated or nil
    local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET state = 'revoked',revision = revision + 1,revoked_at = ?,revoked_by = ?,revoked_definition = ? WHERE grant_id = ? AND revision = ? AND state <> 'revoked'",{at,actor,definition or sql.NULL,grant.grant_id,expected})
    if update_error then return update_error end
    if not updated then return "CONFLICT: grant revision differs" end
    local err = fence_traits(tx, grant, at) or revocation.ended(tx, grant.grant_id, "revoked", M.title(grant))
    if err then return err end
    grant.state,grant.revision,grant.revoked_at,grant.revoked_by,grant.revoked_definition = "revoked",grant.revision + 1,at,actor,definition
    return nil
end
function M.expire(tx: sql.Transaction | sql.DB, grant: Grant, now: integer): string?
    if grant.state ~= "active" or not grant.until_ms or grant.until_ms > now then return nil end
    local at = clock.stamp(now)
    local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET state = 'expired',revision = revision + 1 WHERE grant_id = ? AND revision = ? AND state = 'active' AND until_ms IS NOT NULL AND until_ms <= ?",{grant.grant_id,grant.revision,now})
    if update_error then return update_error end
    if not updated then return "CONFLICT: grant revision differs" end
    local err = fence_traits(tx, grant, at) or revocation.ended(tx, grant.grant_id, "expired", M.title(grant))
    if err then return err end
    grant.state,grant.revision = "expired",grant.revision + 1
    return nil
end
-- holds is whether the grant is the holder's own. A saved profile's consent is
-- held by whoever has a live connection that was opened under it.
local function holds(tx: sql.Transaction | sql.DB, grant: Grant, holder: string): boolean
    if grant.requester_id == holder then return true end
    if grant.domain ~= "profile_choices" then return false end
    local rows = tx:query([[SELECT 1 FROM bee_gateway_bindings b JOIN bee_gateway_surfaces s ON s.binding_id = b.binding_id
        WHERE b.subject = ? AND b.revoked_at IS NULL AND b.sealed_at IS NULL AND json_extract(s.surface_json,'$.authority_grant_id') = ? LIMIT 1]],{holder,grant.grant_id})
    return rows ~= nil and #rows == 1
end
-- allowed is the one rule for acting under a grant: its holder, in its
-- workspace, while it is active. It names the refusal, or nothing.
function M.allowed(tx: sql.Transaction | sql.DB, grant: Grant, holder: string, workspace: string, now: integer): string?
    if not holds(tx, grant, holder) or grant.workspace_id ~= workspace then return "DENIED: grant belongs to another holder or workspace" end
    local state = M.state(grant,now)
    if state ~= "active" then return (state == "exhausted" and "CONFLICT" or "DENIED") .. ": grant is " .. state end
    return nil
end
-- use spends one use of a grant on one operation, with the operation's own
-- rows: the same operation under the same scope spends it once. It returns
-- whether the operation had already spent it.
function M.use(tx: sql.Transaction | sql.DB, grant: Grant, effect_key: string, digest: string, expected: integer, actor: string, now: integer): (boolean?, string?)
    local rows, query_error = tx:query("SELECT request_digest,actor_id FROM bee_approval_grant_uses WHERE grant_id = ? AND effect_key = ?",{grant.grant_id,effect_key})
    if not rows or query_error then return nil,"read grant use" end
    if #rows == 1 then
        if rows[1].request_digest ~= digest or rows[1].actor_id ~= actor then return nil,"CONFLICT: effect scope differs" end
        return true,nil
    end
    local live, read_error = M.read(tx,grant.grant_id)
    if not live then return nil,read_error or "NOT_FOUND: grant is missing" end
    local refused = M.allowed(tx,live,actor,grant.workspace_id,now)
    if refused then return nil,refused end
    if expected ~= live.revision then return nil,"CONFLICT: grant revision differs" end
    local updated, update_error = execute_one(tx,"UPDATE bee_approval_grants SET used = used + 1,revision = revision + 1 WHERE grant_id = ? AND revision = ? AND state = 'active' AND (until_ms IS NULL OR until_ms > ?) AND (max_uses IS NULL OR used < max_uses)",{grant.grant_id,expected,now})
    if update_error then return nil,update_error end
    if not updated then return nil,"DENIED: grant cannot admit another effect" end
    local err = execute(tx,"INSERT INTO bee_approval_grant_uses(grant_id,effect_key,request_digest,actor_id,at) VALUES (?,?,?,?,?)",{grant.grant_id,effect_key,digest,actor,clock.stamp(now)})
    if err then return nil,err end
    grant.used,grant.revision = live.used + 1,live.revision + 1
    return false,nil
end
-- due lists the active grants whose time has passed, for expire.
function M.due(tx: sql.Transaction, now: integer, limit: integer): ({Grant}?, string?)
    return decoded(tx:query("SELECT * FROM bee_approval_grants WHERE state = 'active' AND until_ms <= ? ORDER BY until_ms LIMIT ?",{now,limit}))
end
-- FIND_LIMIT bounds what one owner holds of one kind; more is a fault, never
-- a shortened answer.
local FIND_LIMIT = 1024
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
    local found, err = decoded(tx:query(statement .. " ORDER BY created_at DESC,grant_id LIMIT " .. tostring(FIND_LIMIT + 1),args))
    if found and #found > FIND_LIMIT then return nil,"LIMIT_EXCEEDED: too many " .. filter.domain .. " grants" end
    return found,err
end
-- forget deletes the grants the approval owner itself gave with a forgotten
-- request, unless another request still rests on them.
function M.forget(tx: sql.Transaction, approval_id: string): string?
    return execute(tx,[[DELETE FROM bee_approval_grants WHERE domain = 'decision' AND approval_id = ?
        AND NOT EXISTS (SELECT 1 FROM bee_approval_requests r WHERE r.window_grant_id = bee_approval_grants.grant_id AND r.approval_id <> bee_approval_grants.approval_id)]],{approval_id})
end
-- forget_ended deletes the grants given for a time that ended before a horizon
-- and no request names.
function M.forget_ended(tx: sql.Transaction, horizon: integer): string?
    return execute(tx,[[DELETE FROM bee_approval_grants WHERE domain IN ('decision','approval_window','session_access','capability','runtime_lease') AND until_ms < ?
        AND NOT EXISTS (SELECT 1 FROM bee_approval_requests r WHERE r.approval_id = bee_approval_grants.approval_id OR r.window_grant_id = bee_approval_grants.grant_id)]],{horizon})
end
-- forget_attempts deletes up to limit folder grants of attempts that ended,
-- and counts them. An agent whose end nobody can prove may still use its
-- folders: its grants stay in the person's list of what is given, where they
-- can be revoked, until the person says it is gone.
function M.forget_attempts(tx: sql.Transaction, limit: integer): (integer?, string?)
    local result, err = tx:execute([[DELETE FROM bee_approval_grants WHERE grant_id IN (SELECT grant_id FROM bee_approval_grants WHERE domain = ?
        AND requester_id NOT IN (SELECT attempt_id FROM bee_attempts WHERE execution_state NOT IN ('exited','start_failed')) LIMIT ?)]],{M.ATTEMPT,limit})
    local info = not err and bounds.object(result) or nil
    return info and bounds.count(info.rows_affected), err and tostring(err) or nil
end
-- forget_requester deletes the grants of one domain a requester holds, with
-- their uses.
function M.forget_requester(tx: sql.Transaction | sql.DB, domain: string, requester: string): string?
    return execute(tx,"DELETE FROM bee_approval_grants WHERE domain = ? AND requester_id = ?",{domain,requester})
end
return M

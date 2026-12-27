-- MIT. Grants an approval gave: their use, reading and revocation.
local sql = require("sql")
local hash = require("hash")
local security = require("security")
local bounds = require("bounds")
local canonical = require("canonical")
local grants = require("grants")
local part_authority = require("part_authority")
local part_model = require("part_model")
local part_records = require("part_records")
local part_values = require("part_values")
local M = {}
type Result = part_model.Result
type Object = part_model.Object
local failure = part_values.failure
local grant_failure = part_values.grant_failure
local storage = part_values.storage
local success = part_values.success
local text = part_values.text
local load = part_records.load
local authenticated_definition = part_authority.authenticated_definition
local eligible = part_authority.eligible
-- consume spends one use of an approved request's grant on one operation of
-- its holder. The same operation spends it once however often it asks. The
-- caller names what it is about to do: the exact proposal the person read, or
-- the scope of a grant that covers more than one use.
local function op_consume(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local unknown_field = bounds.fields(object, {"approval_id", "workspace_id", "proposal_digest", "scope", "effect_key", "reviewed_digest"})
    if unknown_field then return failure("INVALID_ARGUMENT", unknown_field) end
    local approval_id, effect_key, proposal_digest = bounds.id(object.approval_id), bounds.id(object.effect_key), text(object.proposal_digest)
    if not approval_id then return failure("INVALID_ARGUMENT", "approval_id is not an identifier") end
    if not effect_key then return failure("INVALID_ARGUMENT", "effect_key is not an identifier") end
    if (proposal_digest == nil) == (object.scope == nil) then return failure("INVALID_ARGUMENT", "name the proposal_digest or the scope of the use") end
    local row, load_error = load(tx, approval_id)
    if load_error then return storage(load_error) end
    if not row then return failure("NOT_FOUND", "approval request does not exist") end
    if row.requester_id ~= actor or (object.workspace_id ~= nil and object.workspace_id ~= row.workspace_id) or not security.can(part_model.CONSUME, row.workspace_id) then return failure("DENIED", "caller cannot use this approval") end
    if (proposal_digest and row.proposal_digest ~= proposal_digest) or (object.reviewed_digest ~= nil and object.reviewed_digest ~= row.reviewed_digest) then return failure("CONFLICT", "effect digest does not match the recorded review", part_records.view(row)) end
    if row.state ~= "decided" or row.decision ~= "approved" then return failure("INVALID_STATE", "request is not approved", part_records.view(row)) end
    local window = row.window_grant
    local grant, read_error = grants.read(tx, window and window.grant_id or row.approval_id .. ":grant")
    if read_error then return storage(read_error) end
    if not grant then return failure("INVALID_STATE", "the approval grants no use") end
    if object.scope ~= nil and canonical.encode(object.scope) ~= canonical.encode(grant.scope) then return failure("DENIED", "the grant does not cover this use") end
    local digest = assert(hash.sha256(assert(canonical.encode(row.contract.scope))))
    local replayed, use_error = grants.use(tx, grant, window and row.approval_id .. ":" .. effect_key or effect_key, digest, grant.revision, actor, now)
    if replayed == nil then return grant_failure(use_error, "approval use denied") end
    return success({approval_id = row.approval_id, effect_key = effect_key, grant_id = grant.grant_id}, replayed)
end
-- grant lists, reads, checks and revokes grants. A holder acts under its own;
-- the person who gave one and a manager of its workspace also read and end it.
local function op_grant(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local extra = bounds.fields(object, {"operation", "grant_id", "expected_revision", "workspace_id", "domain", "after_id"})
    if extra then return failure("INVALID_ARGUMENT", extra) end
    if object.operation == "list" then
        local workspace = bounds.id(object.workspace_id)
        local resource = workspace or "node"
        local after = object.after_id == nil and "" or bounds.id(object.after_id)
        local domain = bounds.id(object.domain)
        if (object.workspace_id ~= nil and not workspace) or (object.domain ~= nil and not domain) or not after then return failure("INVALID_ARGUMENT","workspace_id, domain or after_id is invalid") end
        local all = security.can("bee.approvals.grants",resource) or (workspace ~= nil and security.can(part_model.MANAGE,workspace))
        if not all and (not workspace or not security.can(part_model.DECIDE,workspace)) then return failure("DENIED","caller cannot list grants") end
        local rows, err = tx:query("SELECT * FROM bee_approval_grants WHERE (? IS NULL OR workspace_id = ?) AND (? IS NULL OR domain = ?) AND (? = 1 OR granted_by = ? OR granted_definition = ? OR requester_id = ?) AND grant_id > ? ORDER BY grant_id LIMIT 65",{workspace or sql.NULL,workspace or sql.NULL,domain or sql.NULL,domain or sql.NULL,all and 1 or 0,actor,authenticated_definition(actor) or sql.NULL,actor,after})
        if not rows or err then return storage("list grants") end
        local more = #rows > 64
        if more then rows[65] = nil end
        local records: {Object} = {}
        for _, raw in ipairs(rows) do
            local record, invalid = grants.decode(raw)
            if not record then return storage(invalid or "invalid grant") end
            local context_error = grants.observe(tx,record)
            if context_error then return storage(context_error) end
            record.state = grants.state(record,now)
            -- A folder of an agent that ended by itself is over, not refused.
            if record.domain ~= grants.ATTEMPT or record.state == "active" or record.revoked_at then records[#records + 1] = record end
        end
        return success({grants = records,more = more,next_id = more and rows[#rows].grant_id or nil},false)
    end
    local id = bounds.id(object.grant_id)
    if not id then return failure("INVALID_ARGUMENT", "grant_id is required") end
    local rows, read_error = tx:query("SELECT * FROM bee_approval_grants WHERE grant_id = ?", {id})
    if not rows or read_error then return storage("read grant") end
    if #rows ~= 1 then return failure("NOT_FOUND", "grant does not exist") end
    local record, invalid = grants.decode(rows[1])
    if not record then return storage(invalid or "grant is corrupt") end
    if object.workspace_id ~= nil and object.workspace_id ~= record.workspace_id then return failure("DENIED", "grant workspace differs") end
    local persisted_state = record.state
    local context_error = grants.observe(tx, record)
    if context_error then return storage(context_error) end
    local definition = authenticated_definition(actor)
    local owns = record.requester_id == actor or record.granted_by == actor or (definition ~= nil and definition == record.granted_definition)
        or security.can(part_model.MANAGE, record.workspace_id) or security.can("bee.approvals.grants", record.workspace_id)
    if object.operation == "read" then
        if not owns then return failure("DENIED", "caller cannot read this grant") end
        record.state = grants.state(record, now)
        return success({grant = record}, false)
    end
    if object.operation == "revoke" then
        -- A window answers for the person who opened it, so another approver
        -- of the same policy cannot close it.
        if not owns and record.approval_id and record.domain ~= "approval_window" then
            local source = load(tx, record.approval_id)
            if source then owns = eligible(actor, source) == true end
        end
        if not owns then return failure("DENIED", "caller cannot revoke this grant") end
        local expected = bounds.integer(object.expected_revision)
        if not expected then return failure("INVALID_ARGUMENT", "expected_revision is required") end
        local revoke_error = grants.revoke(tx, record, expected, actor, now)
        if revoke_error then return grant_failure(revoke_error, "revoke grant") end
        return success(record, persisted_state == "revoked")
    end
    if object.operation ~= "check" then return failure("INVALID_ARGUMENT", "grant operation must be list, read, check or revoke") end
    if not security.can(part_model.CONSUME, record.workspace_id) then return failure("DENIED", "caller cannot use grants of this workspace") end
    local refused = grants.allowed(tx, record, actor, record.workspace_id, now)
    if refused then return grant_failure(refused, "grant use denied") end
    return success(record, false)
end
M.op_consume = op_consume
M.op_grant = op_grant
return M

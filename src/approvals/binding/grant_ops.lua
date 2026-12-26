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
-- its requester. The same operation spends it once however often it asks; the
-- caller names the exact proposal the person read.
local function op_consume(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local unknown_field = bounds.fields(object, {"approval_id", "proposal_digest", "effect_key", "reviewed_digest"})
    if unknown_field then return failure("INVALID_ARGUMENT", unknown_field) end
    local approval_id, effect_key, proposal_digest = bounds.id(object.approval_id), bounds.id(object.effect_key), text(object.proposal_digest)
    if not approval_id then return failure("INVALID_ARGUMENT", "approval_id is not an identifier") end
    if not effect_key then return failure("INVALID_ARGUMENT", "effect_key is not an identifier") end
    if not proposal_digest then return failure("INVALID_ARGUMENT", "proposal_digest is required") end
    local row, load_error = load(tx, approval_id)
    if load_error then return storage(load_error) end
    if not row then return failure("NOT_FOUND", "approval request does not exist") end
    if row.requester_id ~= actor or not security.can(part_model.CONSUME, row.workspace_id) then return failure("DENIED", "caller cannot use this approval") end
    if row.proposal_digest ~= proposal_digest or (object.reviewed_digest ~= nil and object.reviewed_digest ~= row.reviewed_digest) then return failure("CONFLICT", "effect digest does not match the recorded review", part_records.view(row)) end
    if row.state ~= "decided" or row.decision ~= "approved" then return failure("INVALID_STATE", "request is not approved", part_records.view(row)) end
    local window = row.window_grant
    local grant, read_error = grants.read(tx, window and window.grant_id or row.approval_id .. ":grant")
    if read_error then return storage(read_error) end
    if not grant then return failure("INVALID_STATE", "the approval grants no use") end
    local digest = assert(hash.sha256(assert(canonical.encode(row.contract.scope))))
    local replayed, use_error = grants.use(tx, grant, window and row.approval_id .. ":" .. effect_key or effect_key, digest, grant.revision, actor, now)
    if replayed == nil then return grant_failure(use_error, "approval use denied") end
    return success({approval_id = row.approval_id, effect_key = effect_key, grant_id = grant.grant_id}, replayed)
end
local function op_grant(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local extra = bounds.fields(object, {"operation", "grant_id", "expected_revision", "subject", "scope", "effect_key", "workspace_id", "after_id"})
    if extra then return failure("INVALID_ARGUMENT", extra) end
    if object.operation == "list" then
        local workspace = bounds.id(object.workspace_id)
        local resource = workspace or "node"
        local after = object.after_id == nil and "" or bounds.id(object.after_id)
        if (object.workspace_id ~= nil and not workspace) or not after then return failure("INVALID_ARGUMENT","workspace_id or after_id is invalid") end
        local all = security.can("bee.approvals.grants",resource) or (workspace ~= nil and security.can(part_model.MANAGE,workspace))
        if not all and (not workspace or not security.can(part_model.DECIDE,workspace)) then return failure("DENIED","caller cannot list grants") end
        local rows, err = tx:query("SELECT * FROM bee_approval_grants WHERE (? IS NULL OR workspace_id = ?) AND (? = 1 OR granted_by = ? OR granted_definition = ? OR requester_id = ?) AND grant_id > ? ORDER BY grant_id LIMIT 65",{workspace or sql.NULL,workspace or sql.NULL,all and 1 or 0,actor,authenticated_definition(actor) or sql.NULL,actor,after})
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
            records[#records + 1] = record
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
    local persisted_state = record.state
    local context_error = grants.observe(tx, record)
    if context_error then return storage(context_error) end
    local definition = authenticated_definition(actor)
    local owns = record.requester_id == actor or record.granted_by == actor or (definition ~= nil and definition == record.granted_definition)
        or security.can(part_model.MANAGE, record.workspace_id) or security.can("bee.approvals.grants", record.workspace_id)
    if object.operation == "read" then
        if not owns and not security.can("bee.approvals.grant.use", record.domain) then return failure("DENIED", "caller cannot read this grant") end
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
        if object.workspace_id ~= nil and object.workspace_id ~= record.workspace_id then return failure("DENIED", "grant workspace differs") end
        if persisted_state == "revoked" then return success(record, true) end
        local expected = bounds.integer(object.expected_revision)
        if not expected then return failure("INVALID_ARGUMENT", "expected_revision is required") end
        local revoke_error = grants.revoke(tx, record, expected, actor, now)
        if revoke_error then return grant_failure(revoke_error, "revoke grant") end
        return success(record, false)
    end
    if not owns and not security.can("bee.approvals.grant.use", record.domain) then return failure("DENIED", "caller cannot administer this grant") end
    local subject, scope = canonical.encode(object.subject), canonical.encode(object.scope)
    if subject ~= canonical.encode(record.subject) or scope ~= canonical.encode(record.scope) then
        return failure("CONFLICT", "grant subject or scope differs")
    end
    if object.operation == "check" then
        local state = grants.state(record, now)
        if state ~= "active" then return failure("INVALID_STATE", "grant is " .. state, record) end
        return success(record, false)
    end
    if object.operation ~= "consume" then return failure("INVALID_ARGUMENT", "grant operation must be list, read, check, consume or revoke") end
    local effect_key, expected = bounds.id(object.effect_key), bounds.integer(object.expected_revision)
    if not effect_key or not expected then return failure("INVALID_ARGUMENT", "effect_key and expected_revision are required") end
    local replayed, use_error = grants.use(tx, record, effect_key, assert(hash.sha256(assert(scope))), expected, actor, now)
    if replayed == nil then return grant_failure(use_error, "grant use failed") end
    return success(record, replayed)
end
M.op_consume = op_consume
M.op_grant = op_grant
return M

-- MIT. The resource authority: associations bind a workspace name to an
-- admitted root under a host ceiling; grants bind an authenticated subject,
-- an audience, an exact association revision and root digest, a scope and
-- an expiry; resolve re-checks all of it for the placement that asks.
-- Replacing an association or changing a root never retargets a grant.
local sql = require("sql")
local clock = require("clock")
local seam = require("seam")
local function milliseconds(): integer
    return math.floor(seam.now("bee.resources.persist.clock"):unix_nano() / 1000000)
end
local uuid = require("uuid")
local security = require("security")
local bounds = require("bounds")
local canonical = require("canonical")
local node_database = require("node_database")
local transaction = require("transaction")
local resources = require("resources")
local capability_model = require("capability_model")
local identity = require("identity")
local M = {}
M.MANAGE = "bee.resources.manage"
M.GRANT = "bee.resources.grant"
M.GRANT_THREAD = "bee.resources.grant_thread"
-- Removing a session forgets the grants issued to it; the resource is the session ref.
M.FORGET_SESSION = "bee.resources.forget_session"
M.RESOLVE = "bee.resources.resolve"
M.MAX_TTL_MS = 86400000
M.DEFAULT_TTL_MS = 3600000
M.MAX_LIST = 64
M.ACCESS = {"read", "write"}
M.PURPOSES = {"project", "output", "cache", "session"}
type Fault = {code: string, message: string}
type Reply = {ok: boolean, error: Fault?, value: unknown}
type Row = {[string]: unknown}
type TransactionResult = {ok: boolean, code: string?, message: string?, value: unknown, replayed: boolean, commit: boolean?}
local function fail(code: string, message: string): Reply
    return {ok = false, error = {code = code, message = message}, value = nil}
end
local function succeed(value: unknown): Reply
    return {ok = true, error = nil, value = value}
end
local actor = identity.actor

local node = identity.node

local function open(): (sql.DB?, Reply?)
    local db, open_error = node_database.open()
    if not db then return nil, fail("STORAGE", open_error or "open resource store") end
    return db, nil
end
local digest_of = canonical.digest

local function text(value: unknown): string?
    if type(value) ~= "string" then return nil end
    return value
end
local function integer(value: unknown): integer?
    return bounds.integer(value)
end
local function association_view(row: Row): ({[string]: unknown}?, string?)
    local revision = integer(row.revision)
    if not revision or revision < 1 then return nil, "resource association revision is corrupt" end
    return {workspace_id = row.workspace_id, name = row.name, association_id = row.association_id, revision = revision, root_ref = row.root_ref,
        root_digest = row.root_digest, subpath = row.subpath, allowed_access = row.allowed_access, owner_node = row.owner_node, created_at = row.created_at, updated_at = row.updated_at}, nil
end
local function grant_view(row: Row): ({[string]: unknown}?, string?)
    local association_revision, authorization_epoch = integer(row.association_revision), integer(row.authorization_epoch)
    if not association_revision or association_revision < 1 or not authorization_epoch or authorization_epoch < 0 then
        return nil, "resource grant numeric fields are corrupt"
    end
    return {grant_id = row.grant_id, workspace_id = row.workspace_id, name = row.name, association_id = row.association_id, association_revision = association_revision,
        issuer_owner = row.issuer_owner, subject = row.subject, thread_id = row.thread_id, audience = row.audience, root_ref = row.root_ref, root_digest = row.root_digest, subpath = row.subpath,
        access = row.access, purpose = row.purpose, attempt_id = row.attempt_id, expires_at = row.expires_at, authorization_epoch = authorization_epoch,
        revoked_at = row.revoked_at, created_at = row.created_at}, nil
end
local function epoch_of(db: sql.DB, workspace_id: string): (integer?, string?)
    local rows, err = db:query("SELECT epoch FROM bee_resource_epochs WHERE workspace_id = ?", {workspace_id})
    if err or not rows then return nil, "read authorization epoch" end
    if #rows == 0 then return 0, nil end
    local epoch = integer(rows[1].epoch)
    if not epoch or epoch < 0 then return nil, "authorization epoch is corrupt" end
    return epoch, nil
end
local function association_of(db: sql.DB, workspace_id: string, name: string): (Row?, string?)
    local rows, err = db:query("SELECT * FROM bee_resource_associations WHERE workspace_id = ? AND name = ?", {workspace_id, name})
    if err or not rows then return nil, "read association" end
    if #rows == 0 then return nil, nil end
    return rows[1], nil
end
local function grantable_association(db: sql.DB, workspace_id: string, name: string,
    access: string): (Row?, Reply?)
    local association, association_error = association_of(db, workspace_id, name)
    if association_error then return nil, fail("STORAGE", association_error) end
    if not association then return nil, fail("NOT_FOUND", "no association " .. name .. " in workspace " .. workspace_id) end
    local root, root_error = resources.root(text(association.root_ref) or "")
    if not root then return nil, fail("CONFLICT", root_error or "root is gone") end
    if digest_of(root) ~= association.root_digest then
        return nil, fail("CONFLICT", "root definition changed; the association needs replacement")
    end
    local ceiling = capability_model.resource(workspace_id, name, text(association.subpath) or "",
        text(association.allowed_access) or "read")
    local requested = capability_model.resource(workspace_id, name, text(association.subpath) or "", access)
    if not ceiling or not requested or not capability_model.contains(ceiling, requested) then
        return nil, fail("FORBIDDEN", "association " .. name .. " allows " .. tostring(association.allowed_access) .. " only")
    end
    return association, nil
end
local function association_in(tx: sql.Transaction, workspace_id: string, name: string): (Row?, string?)
    local rows, err = tx:query("SELECT * FROM bee_resource_associations WHERE workspace_id = ? AND name = ?", {workspace_id, name})
    if err or not rows then return nil, "read association" end
    if #rows == 0 then return nil, nil end
    return rows[1], nil
end
local function grant_of(db: sql.DB, grant_id: string): (Row?, string?)
    local rows, err = db:query("SELECT * FROM bee_resource_grants WHERE grant_id = ?", {grant_id})
    if err or not rows then return nil, "read grant" end
    if #rows == 0 then return nil, nil end
    return rows[1], nil
end
-- associate: a workspace manager binds a name to an admitted root; a
-- second association under the same name replaces it at the next revision
-- and existing grants fail resolution.
function M.associate(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id", "name", "root_ref", "subpath", "allowed_access", "expected_revision"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local workspace_id, name, root_ref = bounds.id(object.workspace_id), bounds.id(object.name), bounds.id(object.root_ref)
    if not workspace_id then return fail("INVALID", "workspace_id is not an identifier") end
    if not name then return fail("INVALID", "name is not an identifier") end
    if not root_ref then return fail("INVALID", "root_ref is not an identifier") end
    local subpath, subpath_error = bounds.subpath(object.subpath == nil and "" or object.subpath)
    if not subpath then return fail("INVALID", subpath_error or "invalid subpath") end
    local allowed = bounds.member(object.allowed_access == nil and "read" or object.allowed_access, M.ACCESS)
    if not allowed then return fail("INVALID", "allowed_access must be read or write") end
    local expected_revision: integer? = nil
    if object.expected_revision ~= nil then
        expected_revision = bounds.count(object.expected_revision)
        if expected_revision == nil then return fail("INVALID", "expected_revision must be a nonnegative integer") end
    end
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.MANAGE, workspace_id) then return fail("DENIED", "caller does not manage workspace " .. workspace_id) end
    local owner_node, node_error = node()
    if not owner_node then return fail("UNAVAILABLE", node_error or "node identity is unavailable") end
    local roots, roots_error = resources.host_roots()
    if not roots then return fail("STORAGE", roots_error or "host roots") end
    local ceiling = roots[root_ref]
    if not ceiling then return fail("FORBIDDEN", "root " .. root_ref .. " is not admitted on this host") end
    if not capability_model.scope_contains({access = ceiling}, {access = allowed}) then
        return fail("FORBIDDEN", "root " .. root_ref .. " is admitted " .. ceiling .. " only")
    end
    local root, root_error = resources.root(root_ref)
    if not root then return fail("INVALID", root_error or "root") end
    local root_digest, digest_error = digest_of(root)
    if not root_digest then return fail("INVALID", digest_error or "root is not measurable") end
    local db, open_failure = open()
    if not db then return open_failure end
    local result: TransactionResult = transaction.write(db, "associate", function(tx: sql.Transaction): TransactionResult
        local existing, existing_error = association_in(tx, workspace_id, name)
        if existing_error then return transaction.failure("STORAGE", existing_error) end
        local current_revision = 0
        if existing then
            current_revision = integer(existing.revision)
            if not current_revision then return transaction.failure("STORAGE", "association revision is corrupt") end
        end
        if expected_revision ~= nil and expected_revision ~= current_revision then
            return transaction.failure("CONFLICT", "expected_revision does not match the association")
        end
        if existing and existing.root_ref == root_ref and existing.root_digest == root_digest
            and existing.subpath == subpath and existing.allowed_access == allowed then
            local view, view_error = association_view(existing)
            if not view then return transaction.failure("STORAGE", view_error or "association is corrupt") end
            return transaction.success(view, true)
        end
        local at = clock.stamp(milliseconds())
        local revision = current_revision + 1
        local association_id, id_error = uuid.v7()
        if id_error or not association_id then return transaction.failure("STORAGE", "association id") end
        if existing then
            local _, update_error = tx:execute("UPDATE bee_resource_associations SET association_id = ?, revision = ?, root_ref = ?, root_digest = ?, subpath = ?, allowed_access = ?, owner_node = ?, updated_at = ? WHERE workspace_id = ? AND name = ?",
                {association_id, revision, root_ref, root_digest, subpath, allowed, owner_node, at, workspace_id, name})
            if update_error then return transaction.failure("STORAGE", "replace association") end
        else
            local _, insert_error = tx:execute("INSERT INTO bee_resource_associations (workspace_id, name, association_id, revision, root_ref, root_digest, subpath, allowed_access, owner_node, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(workspace_id, name) DO NOTHING",
                {workspace_id, name, association_id, revision, root_ref, root_digest, subpath, allowed, owner_node, at, at})
            if insert_error then return transaction.failure("STORAGE", "record association") end
        end
        local stored, stored_error = association_in(tx, workspace_id, name)
        if stored_error or not stored then return transaction.failure("STORAGE", stored_error or "read association") end
        if not existing and stored.association_id ~= association_id then
            if expected_revision == 0 then return transaction.failure("CONFLICT", "association was created concurrently") end
            return transaction.failure("STORAGE", "association changed during creation")
        end
        local view, view_error = association_view(stored)
        if not view then return transaction.failure("STORAGE", view_error or "association is corrupt") end
        return transaction.success(view, false)
    end)
    db:release()
    if not result.ok then return fail(result.code or "STORAGE", result.message or "associate failed") end
    return succeed(result.value)
end
-- grant: the authenticated actor is the subject; the audience is the
-- placement owner the grant is for; the association and root are pinned
-- at their current revision and digest. An idempotency key replays the
-- same grant for the same request and conflicts on a different one. A
-- caller admitted to grant_thread may instead name a thread-bound subject
-- with its thread; the pair travels together and resolves by attempt.
function M.grant(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id", "name", "access", "purpose", "audience", "attempt_id", "ttl_ms", "idempotency_key", "subject", "thread_id", "subpath"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local selected_subpath: string? = nil
    if object.subpath ~= nil then
        local path, err = bounds.subpath(object.subpath)
        if not path then return fail("INVALID", err or "invalid grant subpath") end
        selected_subpath = path
    end
    local idempotency_key: string? = nil
    if object.idempotency_key ~= nil then
        idempotency_key = bounds.id(object.idempotency_key)
        if not idempotency_key then return fail("INVALID", "idempotency_key is not an identifier") end
    end
    local workspace_id, name = bounds.id(object.workspace_id), bounds.id(object.name)
    if not workspace_id then return fail("INVALID", "workspace_id is not an identifier") end
    if not name then return fail("INVALID", "name is not an identifier") end
    local access = bounds.member(object.access, M.ACCESS)
    if not access then return fail("INVALID", "access must be read or write") end
    local purpose = bounds.member(object.purpose, M.PURPOSES)
    if not purpose then return fail("INVALID", "purpose is not one the authority knows") end
    local audience = bounds.id(object.audience)
    if not audience then return fail("INVALID", "audience is not an identifier") end
    local attempt_id: string? = nil
    if object.attempt_id ~= nil then
        attempt_id = bounds.id(object.attempt_id)
        if not attempt_id then return fail("INVALID", "attempt_id is not an identifier") end
    end
    local ttl = M.DEFAULT_TTL_MS
    if object.ttl_ms ~= nil then
        local declared = bounds.integer(object.ttl_ms)
        if not declared or declared < 1 or declared > M.MAX_TTL_MS then return fail("INVALID", "ttl_ms must be between 1 and " .. tostring(M.MAX_TTL_MS)) end
        ttl = declared
    end
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    local named_subject: string? = nil
    local named_thread: string? = nil
    if object.subject ~= nil or object.thread_id ~= nil then
        named_subject = bounds.id(object.subject)
        named_thread = bounds.id(object.thread_id)
        if not named_subject or not named_thread then return fail("INVALID", "subject and thread_id name a thread-bound grant together") end
    end
    local subject = named_subject or caller
    if named_subject then
        if not security.can(M.GRANT_THREAD, workspace_id) then return fail("DENIED", "caller may not write thread-bound grants in workspace " .. workspace_id) end
    elseif not security.can(M.GRANT, workspace_id) then
        return fail("DENIED", "caller may not take grants in workspace " .. workspace_id)
    end
    local issuer_node, node_error = node()
    if not issuer_node then return fail("UNAVAILABLE", node_error or "node identity is unavailable") end
    local digest_input: {[string]: unknown} = {workspace_id = workspace_id, name = name, access = access, purpose = purpose, audience = audience, attempt_id = attempt_id}
    if selected_subpath ~= nil then digest_input.subpath = selected_subpath end
    if named_subject then
        digest_input.subject = named_subject
        digest_input.thread_id = named_thread
    end
    local request_digest, request_digest_error = digest_of(digest_input)
    if not request_digest then return fail("INVALID", request_digest_error or "request is not measurable") end
    local db, open_failure = open()
    if not db then return open_failure end
    if idempotency_key then
        local replay, replay_error = db:query("SELECT * FROM bee_resource_grants WHERE subject = ? AND idempotency_key = ?", {subject, idempotency_key})
        if replay_error or not replay then
            db:release()
            return fail("STORAGE", "read grants")
        end
        if #replay == 1 then
            local stored = replay[1]
            local view, view_error = grant_view(stored)
            db:release()
            if stored.request_digest ~= request_digest then return fail("CONFLICT", "idempotency key reused with a different request") end
            if not view then return fail("STORAGE", view_error or "resource grant is corrupt") end
            return succeed(view)
        end
    end
    local association, refused = grantable_association(db, workspace_id, name, access)
    if not association then
        db:release()
        return refused
    end
    local base_path = text(association.subpath) or ""
    local grant_subpath = selected_subpath or base_path
    if base_path ~= "" and grant_subpath ~= base_path and grant_subpath:sub(1, #base_path + 1) ~= base_path .. "/" then
        db:release(); return fail("DENIED", "grant subpath is outside the resource association")
    end
    local epoch, epoch_error = epoch_of(db, workspace_id)
    if not epoch then
        db:release()
        return fail("STORAGE", epoch_error or "epoch")
    end
    local grant_id, id_error = uuid.v7()
    if id_error or not grant_id then
        db:release()
        return fail("STORAGE", "grant id")
    end
    local created = milliseconds()
    local _, insert_error = db:execute([[INSERT INTO bee_resource_grants (grant_id, workspace_id, name, association_id, association_revision, issuer_owner, subject, thread_id, audience,
        root_ref, root_digest, subpath, access, purpose, attempt_id, expires_at, lease_ms, authorization_epoch, idempotency_key, request_digest, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)]],
        {grant_id, workspace_id, name, association.association_id, association.revision, issuer_node, subject, named_thread, audience, association.root_ref, association.root_digest,
            grant_subpath, access, purpose, attempt_id, clock.stamp(created + ttl), ttl, epoch, idempotency_key, request_digest, clock.stamp(created)})
    if insert_error then
        db:release()
        return fail("STORAGE", "record grant")
    end
    local stored = grant_of(db, grant_id)
    db:release()
    if not stored then return fail("STORAGE", "read grant") end
    local view, view_error = grant_view(stored)
    if not view then return fail("STORAGE", view_error or "resource grant is corrupt") end
    return succeed(view)
end
-- check_grant: validate the exact workspace association and access a thread
-- bound grant would use, without writing a grant row.
function M.check_grant(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id", "name", "access"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local workspace_id, name = bounds.id(object.workspace_id), bounds.id(object.name)
    local access = bounds.member(object.access, M.ACCESS)
    if not workspace_id then return fail("INVALID", "workspace_id is not an identifier") end
    if not name then return fail("INVALID", "name is not an identifier") end
    if not access then return fail("INVALID", "access must be read or write") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.GRANT_THREAD, workspace_id) then
        return fail("DENIED", "caller may not validate thread-bound grants in workspace " .. workspace_id)
    end
    local db, open_failure = open()
    if not db then return open_failure end
    local association, refused = grantable_association(db, workspace_id, name, access)
    db:release()
    if not association then return refused end
    return succeed({allowed = true})
end
-- revoke: the subject or a manager ends a grant; the returned view names
-- the fenced attempt, subject and thread for propagation. revoke_all
-- advances the workspace's authorization epoch so every earlier grant
-- stops resolving, and reports the fenced attempts for eager stops; the
-- epoch itself remains the fence when live grants exceed the bound.
function M.revoke(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"grant_id"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local grant_id = bounds.id(object.grant_id)
    if not grant_id then return fail("INVALID", "grant_id is not an identifier") end
    local caller = actor()
    if not caller then return fail("UNAUTHENTICATED", "no actor") end
    local db, open_failure = open()
    if not db then return open_failure end
    local grant, grant_error = grant_of(db, grant_id)
    if grant_error then
        db:release()
        return fail("STORAGE", grant_error)
    end
    if not grant then
        db:release()
        return fail("NOT_FOUND", "grant does not exist")
    end
    local workspace_id = text(grant.workspace_id) or ""
    if grant.subject ~= caller and not security.can(M.MANAGE, workspace_id) then
        db:release()
        return fail("DENIED", "only the subject or a workspace manager revokes a grant")
    end
    local meaning = capability_model.resource(workspace_id, text(grant.name) or "",
        text(grant.subpath) or "", text(grant.access) or "")
    if not meaning then db:release(); return fail("STORAGE", "revoked resource grant has no capability meaning") end
    local attempts: {string} = {}
    local attempt_id = text(grant.attempt_id)
    if attempt_id then attempts[1] = attempt_id end
    local revocation, report_error = capability_model.revocation_report({meaning}, attempts)
    if not revocation then db:release(); return fail("STORAGE", report_error or "report resource revocation") end
    if grant.revoked_at == nil then
        local _, update_error = db:execute("UPDATE bee_resource_grants SET revoked_at = ? WHERE grant_id = ?", {clock.stamp(milliseconds()), grant_id})
        if update_error then
            db:release()
            return fail("STORAGE", "revoke grant")
        end
    end
    local stored = grant_of(db, grant_id)
    db:release()
    if not stored then return fail("STORAGE", "read grant") end
    local result, view_error = grant_view(stored)
    if not result then return fail("STORAGE", view_error or "resource grant is corrupt") end
    result.revocation = revocation
    return succeed(result)
end
function M.revoke_all(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local workspace_id = bounds.id(object.workspace_id)
    if not workspace_id then return fail("INVALID", "workspace_id is not an identifier") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.MANAGE, workspace_id) then return fail("DENIED", "caller does not manage workspace " .. workspace_id) end
    local db, open_failure = open()
    if not db then return open_failure end
    local epoch, epoch_error = epoch_of(db, workspace_id)
    if not epoch then
        db:release()
        return fail("STORAGE", epoch_error or "epoch")
    end
    local live, live_error = db:query("SELECT DISTINCT attempt_id FROM bee_resource_grants WHERE workspace_id = ? AND revoked_at IS NULL AND expires_at > ? AND attempt_id IS NOT NULL LIMIT ?",
        {workspace_id, clock.stamp(milliseconds()), M.MAX_LIST})
    if live_error or not live then
        db:release()
        return fail("STORAGE", "read fenced attempts")
    end
    local fenced: {string} = {}
    for _, row in ipairs(live) do
        local attempt = text((row).attempt_id)
        if attempt then fenced[#fenced + 1] = attempt end
    end
    local revocation, report_error = capability_model.revocation_report({}, fenced)
    if not revocation then db:release(); return fail("STORAGE", report_error or "report workspace revocation") end
    local _, upsert_error = db:execute("INSERT INTO bee_resource_epochs (workspace_id, epoch) VALUES (?, ?) ON CONFLICT(workspace_id) DO UPDATE SET epoch = excluded.epoch", {workspace_id, epoch + 1})
    db:release()
    if upsert_error then return fail("STORAGE", "advance authorization epoch") end
    return succeed({workspace_id = workspace_id, authorization_epoch = epoch + 1,
        fenced_attempts = revocation.fenced_attempts, revocation = revocation})
end
-- forget_session: the Sessions owner removing a session deletes the grants
-- issued to that session. Its agent has exited, so no attempt holds them.
function M.forget_session(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"session", "thread_id", "owner_id", "history"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local session = bounds.id(object.session)
    if not session or session:sub(1, 3) ~= "bs:" then return fail("INVALID", "session is not a session ref") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.FORGET_SESSION, session) then return fail("DENIED", "caller does not remove this session") end
    local db, open_failure = open()
    if not db then return open_failure end
    local result, delete_error = db:execute("DELETE FROM bee_resource_grants WHERE subject = ?", {session})
    db:release()
    if delete_error or not result then return fail("STORAGE", "forget session grants") end
    return succeed({grants = bounds.count(result.rows_affected) or 0})
end
-- resolve: a placement asks with the subject and audience it admitted
-- itself; every binding of the grant is re-checked against the present.
function M.resolve(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"grant_id", "subject", "audience", "attempt_id"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local grant_id, subject, audience = bounds.id(object.grant_id), bounds.id(object.subject), bounds.id(object.audience)
    if not grant_id then return fail("INVALID", "grant_id is not an identifier") end
    if not subject then return fail("INVALID", "subject is not an identifier") end
    if not audience then return fail("INVALID", "audience is not an identifier") end
    local attempt_id: string? = nil
    if object.attempt_id ~= nil then
        attempt_id = bounds.id(object.attempt_id)
        if not attempt_id then return fail("INVALID", "attempt_id is not an identifier") end
    end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    local db, open_failure = open()
    if not db then return open_failure end
    local grant, grant_error = grant_of(db, grant_id)
    if grant_error then
        db:release()
        return fail("STORAGE", grant_error)
    end
    if not grant then
        db:release()
        return fail("NOT_FOUND", "grant does not exist")
    end
    local workspace_id = text(grant.workspace_id) or ""
    if not security.can(M.RESOLVE, workspace_id) then
        db:release()
        return fail("DENIED", "caller is not a placement admitted to resolve in workspace " .. workspace_id)
    end
    if grant.revoked_at ~= nil then
        db:release()
        return fail("REVOKED", "grant was revoked at " .. tostring(grant.revoked_at))
    end
    if tostring(grant.expires_at) <= clock.stamp(milliseconds()) then
        db:release()
        return fail("EXPIRED", "grant expired at " .. tostring(grant.expires_at))
    end
    if grant.subject ~= subject or grant.audience ~= audience then
        db:release()
        return fail("DENIED", "grant binds another subject or audience")
    end
    if grant.attempt_id ~= nil and grant.attempt_id ~= attempt_id then
        db:release()
        return fail("DENIED", "grant is scoped to another attempt")
    end
    local epoch, epoch_error = epoch_of(db, workspace_id)
    if not epoch then
        db:release()
        return fail("STORAGE", epoch_error or "epoch")
    end
    local grant_epoch = integer(grant.authorization_epoch)
    if not grant_epoch or grant_epoch < 0 then
        db:release()
        return fail("STORAGE", "grant authorization epoch is corrupt")
    end
    if grant_epoch < epoch then
        db:release()
        return fail("REVOKED", "workspace authorization epoch advanced past the grant")
    end
    local association, association_error = association_of(db, workspace_id, text(grant.name) or "")
    db:release()
    if association_error then return fail("STORAGE", association_error) end
    if not association then return fail("CONFLICT", "association was replaced; the grant needs re-admission") end
    local association_revision, grant_association_revision = integer(association.revision), integer(grant.association_revision)
    if not association_revision or association_revision < 1 or not grant_association_revision or grant_association_revision < 1 then
        return fail("STORAGE", "resource association revision is corrupt")
    end
    if association.association_id ~= grant.association_id or association_revision ~= grant_association_revision then
        return fail("CONFLICT", "association was replaced; the grant needs re-admission")
    end
    local root, root_error = resources.root(text(grant.root_ref) or "")
    if not root then return fail("CONFLICT", root_error or "root is gone") end
    local root_digest = digest_of(root)
    if root_digest ~= grant.root_digest then return fail("CONFLICT", "root definition changed; the grant needs re-admission") end
    local local_node, node_error = node()
    if not local_node then return fail("UNAVAILABLE", node_error or "node identity is unavailable") end
    if association.owner_node ~= local_node then return fail("RESOURCE_NOT_LOCAL", "resource belongs to node " .. tostring(association.owner_node)) end
    local root_data = bounds.object(root.data)
    local directory = root_data and bounds.text(root_data.directory)
    if not directory or directory == "" then return fail("CONFLICT", "root directory is corrupt") end
    return succeed({grant_id = grant_id, workspace_id = workspace_id, name = grant.name, root_ref = grant.root_ref, root_digest = grant.root_digest, directory = directory,
        subpath = grant.subpath, access = grant.access, purpose = grant.purpose, association_id = grant.association_id, association_revision = grant.association_revision,
        expires_at = grant.expires_at, authorization_epoch = grant.authorization_epoch})
end
-- renew_attempt: the placement supervising a live attempt extends the leases
-- it holds for that attempt by their recorded term once less than half of the
-- term remains. A revoked, expired or epoch-fenced grant stays ended.
function M.renew_attempt(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"attempt_id", "subject", "audience"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local attempt_id, subject, audience = bounds.id(object.attempt_id), bounds.id(object.subject), bounds.id(object.audience)
    if not attempt_id then return fail("INVALID", "attempt_id is not an identifier") end
    if not subject then return fail("INVALID", "subject is not an identifier") end
    if not audience then return fail("INVALID", "audience is not an identifier") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    local db, open_failure = open()
    if not db then return open_failure end
    local now = milliseconds()
    local rows, read_error = db:query("SELECT grant_id, workspace_id, expires_at, lease_ms, authorization_epoch FROM bee_resource_grants " ..
        "WHERE attempt_id = ? AND subject = ? AND audience = ? AND revoked_at IS NULL AND expires_at > ?", {attempt_id, subject, audience, clock.stamp(now)})
    if read_error or not rows then db:release(); return fail("STORAGE", "read attempt grants") end
    local renewed = 0
    local next_renewal: integer? = nil
    for _, row in ipairs(rows) do
        local workspace_id = text(row.workspace_id) or ""
        if not security.can(M.RESOLVE, workspace_id) then db:release(); return fail("DENIED", "caller is not a placement admitted to renew in workspace " .. workspace_id) end
        local epoch, epoch_error = epoch_of(db, workspace_id)
        if not epoch then db:release(); return fail("STORAGE", epoch_error or "epoch") end
        local lease, grant_epoch = integer(row.lease_ms), integer(row.authorization_epoch)
        if not lease or lease < 1 or not grant_epoch then db:release(); return fail("STORAGE", "grant lease is corrupt") end
        local renew_at: integer? = nil
        if grant_epoch >= epoch then
            if tostring(row.expires_at) <= clock.stamp(now + lease // 2) then
                local _, update_error = db:execute("UPDATE bee_resource_grants SET expires_at = ? WHERE grant_id = ? AND revoked_at IS NULL", {clock.stamp(now + lease), row.grant_id})
                if update_error then db:release(); return fail("STORAGE", "renew grant") end
                renewed = renewed + 1
                renew_at = now + lease - lease // 2
            else
                local expires = clock.parse(tostring(row.expires_at))
                if not expires then db:release(); return fail("STORAGE", "grant expiry is corrupt") end
                renew_at = math.floor(expires:unix_nano() / 1000000) - lease // 2
            end
        end
        if renew_at and (not next_renewal or renew_at < next_renewal) then next_renewal = renew_at end
    end
    db:release()
    return succeed({attempt_id = attempt_id, renewed = renewed, next_renewal_ms = next_renewal})
end
-- list: a manager's view of a workspace's associations and live grants.
function M.list(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local workspace_id = bounds.id(object.workspace_id)
    if not workspace_id then return fail("INVALID", "workspace_id is not an identifier") end
    if not actor() then return fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.MANAGE, workspace_id) then return fail("DENIED", "caller does not manage workspace " .. workspace_id) end
    local db, open_failure = open()
    if not db then return open_failure end
    local associations, associations_error = db:query("SELECT * FROM bee_resource_associations WHERE workspace_id = ? ORDER BY name LIMIT ?", {workspace_id, M.MAX_LIST})
    local grants, grants_error = db:query("SELECT * FROM bee_resource_grants WHERE workspace_id = ? AND revoked_at IS NULL AND expires_at > ? ORDER BY created_at LIMIT ?", {workspace_id, clock.stamp(milliseconds()), M.MAX_LIST})
    db:release()
    if associations_error or not associations or grants_error or not grants then return fail("STORAGE", "read workspace resources") end
    local association_views: {{[string]: unknown}} = {}
    for index, row in ipairs(associations) do
        local view, view_error = association_view(row)
        if not view then return fail("STORAGE", view_error or "resource association is corrupt") end
        association_views[index] = view
    end
    local grant_views: {{[string]: unknown}} = {}
    for index, row in ipairs(grants) do
        local view, view_error = grant_view(row)
        if not view then return fail("STORAGE", view_error or "resource grant is corrupt") end
        grant_views[index] = view
    end
    return succeed({workspace_id = workspace_id, associations = association_views, grants = grant_views})
end
-- The workspace extension methods: what one workspace holds here and which
-- of its resources match a name prefix, for a caller the workspace catalog
-- lets read that workspace.
M.READ_WORKSPACE = "bee.node.workspace.read"
M.MAX_DESCRIBED = 50
local function described(row: Row): {[string]: unknown}
    local subpath = text(row.subpath) or ""
    local place = tostring(row.root_ref) .. (subpath ~= "" and ("/" .. subpath) or "")
    return {label = tostring(row.name), detail = place .. " · " .. tostring(row.allowed_access)}
end
local function readable(object: {[string]: unknown}): (string?, Reply?)
    local workspace_id = bounds.id(object.workspace_id)
    if not workspace_id then return nil, fail("INVALID", "workspace_id is not an identifier") end
    if not actor() then return nil, fail("UNAUTHENTICATED", "no actor") end
    if not security.can(M.READ_WORKSPACE, workspace_id) then return nil, fail("DENIED", "caller may not read workspace " .. workspace_id) end
    return workspace_id, nil
end
function M.describe(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local workspace_id, refused = readable(object)
    if not workspace_id then return refused end
    local db, open_failure = open()
    if not db then return open_failure end
    local rows, rows_error = db:query("SELECT name, root_ref, subpath, allowed_access FROM bee_resource_associations WHERE workspace_id = ? ORDER BY name LIMIT ?",
        {workspace_id, M.MAX_DESCRIBED})
    local counted, count_error = db:query("SELECT COUNT(*) AS total FROM bee_resource_associations WHERE workspace_id = ?", {workspace_id})
    db:release()
    if rows_error or not rows or count_error or not counted then return fail("STORAGE", "read workspace resources") end
    local items: {{[string]: unknown}} = {}
    for index, row in ipairs(rows) do items[index] = described(row) end
    local total = integer((counted[1]).total)
    if not total or total < #items then return fail("STORAGE", "resource association count is corrupt") end
    return succeed({title = "Resources", items = items, total = total})
end
function M.search(value: unknown): Reply
    local object = bounds.object(value)
    if not object then return fail("INVALID", "request must be an object") end
    local unknown_field = bounds.fields(object, {"workspace_id", "text", "limit"})
    if unknown_field then return fail("INVALID", unknown_field) end
    local prefix = bounds.line(object.text, 240)
    if not prefix then return fail("INVALID", "text must be one nonempty line") end
    local limit = M.MAX_DESCRIBED
    if object.limit ~= nil then
        local number = bounds.integer(object.limit)
        if not number or number < 1 or number > M.MAX_DESCRIBED then return fail("INVALID", "limit must be between 1 and " .. tostring(M.MAX_DESCRIBED)) end
        limit = number
    end
    local workspace_id, refused = readable(object)
    if not workspace_id then return refused end
    local db, open_failure = open()
    if not db then return open_failure end
    -- Names are identifiers without control bytes, so the successor of the
    -- prefix's last byte bounds the range of names that start with it.
    local upper = prefix:sub(1, #prefix - 1) .. string.char(prefix:byte(#prefix) + 1)
    local rows, rows_error = db:query("SELECT name, root_ref, subpath, allowed_access FROM bee_resource_associations " ..
        "WHERE workspace_id = ? AND name >= ? AND name < ? ORDER BY name LIMIT ?", {workspace_id, prefix, upper, limit})
    db:release()
    if rows_error or not rows then return fail("STORAGE", "search workspace resources") end
    local hits: {{[string]: unknown}} = {}
    for index, row in ipairs(rows) do hits[index] = described(row) end
    return succeed({title = "Resources", hits = hits})
end
function M.capabilities(): Reply
    local local_node, node_error = node()
    if not local_node then return fail("UNAVAILABLE", node_error or "node identity is unavailable") end
    return succeed({resource_authority = "granted", max_ttl_ms = M.MAX_TTL_MS, default_ttl_ms = M.DEFAULT_TTL_MS, nonlocal = "refused", transfer = false, node = local_node})
end
return M

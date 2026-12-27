-- SPDX-License-Identifier: MIT
local sql = require("sql")
local hash = require("hash")
local canonical = require("canonical")
local bounds = require("bounds")
local sync = require("sync")
local transaction = require("transaction")
local protocol = require("protocol")
local proposal = require("proposal")

local authority = require("authority")
local clock = require("clock")
local outcome = require("outcome")
local M = {}
type Result = transaction.Result
type Request = protocol.Request
type Profile = protocol.Profile
type Stored = {profile_id: string, revision: integer, profile: Profile?, tombstone: boolean, diagnostic: {[string]: unknown}?}

local FEED_PREFIX = "harness.profiles:"
local EVENT_TYPE = "harness.profile.changed"

local function failure(code: string, message: string, value: unknown?): Result
    return transaction.failure(code, message, value)
end

local function clean(result: Result): Result
    -- The generic sync envelope contains owner/feed authority. Never pass it
    -- through this public, profile-shaped boundary on an error path.
    if result.ok then return result end
    return failure(result.code or "INTERNAL", result.message or "profile operation failed")
end

local function identity(node: string, actor: string, workspace: string, key: string): (string?, string?)
    local encoded, encode_error = canonical.encode({node = node, actor = actor, workspace_id = workspace, idempotency_key = key})
    if not encoded then return nil, tostring(encode_error or "profile identity is not measurable") end
    local value, hash_error = hash.sha256(encoded)
    if not value or hash_error then return nil, tostring(hash_error or "profile identity cannot be measured") end
    return value, nil
end

local function feed(workspace: string): (string?, string?)
    local digest, hash_error = hash.sha256(workspace)
    if not digest or hash_error then return nil, tostring(hash_error or "workspace feed cannot be measured") end
    return FEED_PREFIX .. digest, nil
end

local function open(node: string): (sync.Store?, string?)
    return sync.open({owner = node, event_capacity = 128, receipt_capacity = 1024})
end

-- diagnose words why a stored value cannot be used. One in the current schema
-- is a draft the person repairs; one of another revision is only removed and
-- created again.
local function diagnose(value: unknown, problem: string): {[string]: unknown}
    local stored = bounds.object(value)
    local reason = problem:sub(1, 512)
    if stored and stored.schema_revision == protocol.SCHEMA then
        return {source = value, draft = stored, title = bounds.line(stored.name, protocol.MAX_NAME_BYTES) or "Profile needs repair",
            reasons = {reason}}
    end
    return {source = value, title = "Unreadable profile", reasons = {reason .. ". Remove it and create it again."}}
end

local function projection(value: unknown): (Stored?, Result?)
    local object = bounds.object(value)
    if not object then return nil, failure("INTERNAL", "profile projection is malformed") end
    local profile_id = bounds.id(object.key)
    local revision = bounds.count(object.revision)
    if not profile_id or not revision then return nil, failure("INTERNAL", "profile projection identity is malformed") end
    if type(object.tombstone) ~= "boolean" then return nil, failure("INTERNAL", "profile projection tombstone is malformed") end
    if object.tombstone then
        if object.value ~= nil then return nil, failure("INTERNAL", "profile tombstone contains a value") end
        return {profile_id = profile_id, revision = revision, profile = nil, tombstone = true}, nil
    end
    local profile, profile_error = protocol.profile(object.value)
    if profile then return {profile_id = profile_id, revision = revision, profile = profile, tombstone = false}, nil end
    return {profile_id = profile_id, revision = revision, tombstone = false,
        diagnostic = diagnose(object.value, profile_error or "Stored profile requires repair")}, nil
end

local function reply(input: Request, profile_id: string, revision: integer, profile: Profile?, tombstone: boolean, diagnostic: {[string]: unknown}?): {[string]: unknown}
    local value: {[string]: unknown} = {workspace_id = input.workspace_id, profile_id = profile_id, revision = revision, tombstone = tombstone, diagnostic = diagnostic}
    if not tombstone then value.profile = profile end
    return value
end

local function append(store: sync.Store, tx: sql.Transaction, input: Request, node: string, actor: string, feed_name: string,
    profile_id: string, profile: Profile?, tombstone: boolean): Result
    local event_id, identity_error = identity(node, actor, input.workspace_id, input.idempotency_key)
    if not event_id then return failure("INTERNAL", identity_error or "profile event identity failed") end
    local stored: {[string]: unknown}? = nil
    if profile then
        local encoded, err = protocol.storage(profile)
        if not encoded then return failure("INVALID_ARGUMENT", err or "Invalid driver options") end
        stored = encoded
    end
    return store:append_in(tx, {
        feed = feed_name, event_id = event_id, idempotency_key = event_id, event_type = EVENT_TYPE,
        projection_key = profile_id, projection_value = stored,
        payload = {schema_revision = protocol.SCHEMA, workspace_id = input.workspace_id,
            profile_id = profile_id, actor_id = actor, operation = input.operation, profile = stored,
            tombstone = tombstone}, tombstone = tombstone, expected_revision = input.expected_revision,
    })
end

local function get(store: sync.Store, tx: sql.Transaction, input: Request, feed_name: string, owner: string): Result
    local result = store:projection_in(tx, feed_name, input.profile_id)
    if not result.ok then return clean(result) end
    if result.value == nil then return failure("NOT_FOUND", "profile does not exist") end
    local item, item_error = projection(result.value)
    if not item then return item_error or failure("INTERNAL", "decode profile") end
    local value = reply(input, item.profile_id, item.revision, item.profile, item.tombstone, item.diagnostic)
    local err = authority.decorate(tx,owner,value)
    if err then return failure("STORAGE",err) end
    return transaction.success(value, false)
end

-- every visits each projection of the workspace feed in key order and
-- returns the feed cursor, or the failure that stopped the walk.
local function every(store: sync.Store, tx: sql.Transaction, input: Request, feed_name: string, visit: (Stored) -> ()): (integer?, Result?)
    local cursor: integer? = nil
    local after: string? = nil
    repeat
        local result = store:snapshot_in(tx, feed_name, 64, after, cursor or input.expected_cursor)
        if not result.ok then
            if result.code == "RESET_REQUIRED" then
                local raw = bounds.object(result.value)
                return nil, failure("RESET_REQUIRED", "profile cursor changed", {workspace_id = input.workspace_id,
                    cursor = raw and bounds.count(raw.cursor), reset_required = true})
            end
            return nil, clean(result)
        end
        local page = bounds.object(result.value)
        local rows = page and bounds.array(page.items, 64)
        if not page or not rows then return nil, failure("INTERNAL", "profile snapshot is malformed") end
        cursor = bounds.count(page.cursor)
        if not cursor then return nil, failure("INTERNAL", "profile cursor is malformed") end
        for _, row in ipairs(rows) do
            local item, err = projection(row)
            if not item then return nil, err or failure("INTERNAL", "profile row is invalid") end
            visit(item)
        end
        if page.complete == true then after = nil
        else
            local next_key = bounds.id(page.next_key)
            if not next_key or (after and next_key <= after) then return nil, failure("INTERNAL", "profile continuation does not advance") end
            after = next_key
        end
    until not after
    return cursor, nil
end

local function list(store: sync.Store, tx: sql.Transaction, input: Request, feed_name: string, owner: string): Result
    local collected: {Stored} = {}
    local cursor, walk_failure = every(store, tx, input, feed_name, function(item: Stored)
        local profile = item.profile
        local diagnostic = item.diagnostic
        local draft = diagnostic and bounds.object(diagnostic.draft)
        local definition_ref = profile and profile.definition_ref or (draft and bounds.id(draft.definition_ref))
        local name = profile and profile.name or (diagnostic and tostring(diagnostic.title)) or item.profile_id
        if (not input.definition_ref or input.definition_ref == definition_ref)
            and (not input.query or name:lower():find(input.query:lower(), 1, true)) then collected[#collected + 1] = item end
    end)
    if walk_failure then return walk_failure end
    table.sort(collected, function(left: Stored, right: Stored): boolean
        local a, b = left.profile, right.profile
        local x, y = a and a.name:lower() or left.profile_id, b and b.name:lower() or right.profile_id
        if input.sort == "driver" then
            local first, second = a and a.driver_binding_ref or "", b and b.driver_binding_ref or ""
            if first ~= second then return first < second end
        end
        if x ~= y then return x < y end
        return left.profile_id < right.profile_id
    end)
    local start = 1
    if input.after_key ~= "" then
        local found = false
        for index, item in ipairs(collected) do
            if item.profile_id == input.after_key then start = index + 1; found = true; break end
        end
        if not found then return failure("INVALID_ARGUMENT", "profile continuation is outside this selection") end
    end
    local items: {{[string]: unknown}} = {}
    local last = math.floor(math.min(#collected, start + input.limit - 1))
    for index = start, last do
        local item = collected[index]
        local value = reply(input, item.profile_id, item.revision, item.profile, item.tombstone, item.diagnostic)
        local err = authority.decorate(tx,owner,value)
        if err then return failure("STORAGE",err) end
        items[#items + 1] = value
    end
    local complete = last >= #collected
    return transaction.success({workspace_id = input.workspace_id, items = items, cursor = cursor,
        next_key = not complete and collected[last].profile_id or nil, complete = complete}, false)
end

local function propose(store: sync.Store, tx: sql.Transaction, input: Request, feed_name: string): Result
    local profile = input.profile
    if not profile or input.expected_revision ~= 0 then
        return failure("INVALID_ARGUMENT", "only a new saved profile (expected_revision 0) can be proposed")
    end
    local profile_error = authority.check_proposal_profile(profile)
    if profile_error then
        local code = profile_error:sub(1, 8) == "DENIED: " and "DENIED" or "INVALID_ARGUMENT"
        return failure(code, profile_error)
    end
    local existing = store:projection_in(tx, feed_name, input.profile_id)
    if not existing.ok then return clean(existing) end
    if existing.value ~= nil then return failure("CONFLICT", "profile already exists; only a new profile can be proposed") end
    local taken: string? = nil
    local _, walk_failure = every(store, tx, input, feed_name, function(item: Stored)
        local other = item.profile
        if other and item.profile_id ~= input.profile_id
            and protocol.same_name(other.name, profile.name) then taken = other.name end
    end)
    if walk_failure then return walk_failure end
    if taken then return failure("INVALID_ARGUMENT", "Another profile in this workspace is already named " .. taken) end
    local stored, storage_error = protocol.storage(profile)
    if not stored then return failure("INVALID_ARGUMENT", storage_error or "Invalid driver options") end
    local draft_digest, draft_error = proposal.digest(profile)
    local storage_digest, stored_error = proposal.digest(stored)
    if not draft_digest or not storage_digest then return failure("INTERNAL", draft_error or stored_error or "measure profile proposal") end
    return transaction.success({workspace_id = input.workspace_id, profile_id = input.profile_id, expected_revision = 0,
        profile = profile, draft_digest = draft_digest, storage_digest = storage_digest}, false)
end

local function put(store: sync.Store, tx: sql.Transaction, input: Request, node: string, actor: string, feed_name: string, approved_proposal: outcome.Decision?): Result
    local profile = input.profile
    if not profile then return failure("INVALID_ARGUMENT", "put profile is required") end
    local approving, authorization_error = nil, nil
    if not approved_proposal then
        approving, authorization_error = authority.authorize(tx, input.workspace_id, profile)
        if authorization_error then return failure("DENIED", authorization_error) end
    end
    -- A stored value of another revision is never overwritten.
    local existing = store:projection_in(tx, feed_name, input.profile_id)
    if not existing.ok then return clean(existing) end
    if existing.value ~= nil then
        local current, current_error = projection(existing.value)
        if not current then return current_error or failure("INTERNAL", "decode profile") end
        local diagnostic = current.diagnostic
        if diagnostic and not diagnostic.draft then
            local reasons = bounds.array(diagnostic.reasons, 1)
            return failure("INVALID_ARGUMENT", reasons and tostring(reasons[1]) or "Stored profile cannot be replaced")
        end
    end
    local result = append(store, tx, input, node, actor, feed_name, input.profile_id, profile, false)
    if not result.ok then return clean(result) end
    local value = bounds.object(result.value)
    local revision = value and bounds.count(value.revision) or nil
    if not revision then return failure("INTERNAL", "profile append omitted revision") end
    if not result.replayed then
        local taken: string? = nil
        local _, walk_failure = every(store, tx, input, feed_name, function(item: Stored)
            local other = item.profile
            if other and item.profile_id ~= input.profile_id
                and protocol.same_name(other.name, profile.name) then taken = other.name end
        end)
        if walk_failure then return walk_failure end
        if taken then return failure("INVALID_ARGUMENT", "Another profile in this workspace is already named " .. taken) end
        local retired = authority.retire(tx,node,input.workspace_id,input.profile_id,actor,approving and approving.grant_id or nil,true)
        if retired then return failure("STORAGE",retired) end
        local stored = assert(protocol.storage(profile))
        local record, err = authority.save(tx,node,input.workspace_id,input.profile_id,revision,stored,actor,approving,approved_proposal)
        if not record then return failure("STORAGE",err or "save profile grant") end
    end
    local saved = reply(input,input.profile_id,revision,profile,false)
    local err = authority.decorate(tx,node,saved)
    if err then return failure("STORAGE",err) end
    return transaction.success(saved,result.replayed)
end

local function remove(store: sync.Store, tx: sql.Transaction, input: Request, node: string, actor: string, feed_name: string): Result
    -- Keep this read and append in the same transaction. For an existing row,
    -- append_in checks receipts before CAS, allowing an old remove to replay
    -- after a later edit. A fresh remove of a tombstone is refused before it
    -- could append another tombstone.
    local current_result = store:projection_in(tx, feed_name, input.profile_id)
    if not current_result.ok then return clean(current_result) end
    if current_result.value == nil then return failure("NOT_FOUND", "profile does not exist") end
    local current, current_error = projection(current_result.value)
    if not current then return current_error or failure("INTERNAL", "decode profile") end
    if current.tombstone and input.expected_revision == current.revision then
        return failure("CONFLICT", "profile is already removed")
    end
    local result = append(store, tx, input, node, actor, feed_name, input.profile_id, nil, true)
    if not result.ok then return clean(result) end
    local value = bounds.object(result.value)
    local revision = value and bounds.count(value.revision) or nil
    if not revision then return failure("INTERNAL", "profile removal omitted revision") end
    if not result.replayed then
        local err = authority.retire(tx,node,input.workspace_id,input.profile_id,actor)
        if err then return failure("STORAGE",err) end
    end
    return transaction.success(reply(input, input.profile_id, revision, nil, true), result.replayed)
end

function M.call(input: Request, node: string, actor: string, home: ((sql.Transaction, boolean) -> string?)?): Result
    local feed_name, feed_error = feed(input.workspace_id)
    if not feed_name then return failure("INTERNAL", feed_error or "profile feed failed") end
    local owner: string = node
    local caller: string = actor
    local selected_feed: string = feed_name
    local store, open_error = open(owner)
    if not store then return failure("UNAVAILABLE", open_error or "profile store unavailable") end
    local request: Request = {operation = input.operation, workspace_id = input.workspace_id,
        profile_id = input.profile_id, profile = input.profile, expected_revision = input.expected_revision,
        idempotency_key = input.idempotency_key, approval_id = input.approval_id, after_key = input.after_key,
        expected_cursor = input.expected_cursor, limit = input.limit, definition_ref = input.definition_ref,
        query = input.query, sort = input.sort}
    local result: Result
    if input.operation == "get" then
        result = transaction.read(store.db, "profiles", function(tx: sql.Transaction): Result return get(store, tx, request, selected_feed,owner) end)
    elseif input.operation == "list" then
        result = transaction.read(store.db, "profiles", function(tx: sql.Transaction): Result return list(store, tx, request, selected_feed,owner) end)
    elseif input.operation == "propose" then
        result = transaction.read(store.db, "profiles", function(tx: sql.Transaction): Result return propose(store, tx, request, selected_feed) end)
    elseif input.operation == "put" then
        result = transaction.write(store.db, "profiles", function(tx: sql.Transaction): Result
            local approval_id, profile = request.approval_id, request.profile
            if not approval_id then return put(store, tx, request, owner, caller, selected_feed) end
            if not profile then return failure("INVALID_ARGUMENT", "put profile is required") end
            local stored, storage_error = protocol.storage(profile)
            if not stored then return failure("INVALID_ARGUMENT", storage_error or "Invalid driver options") end
            local approved, decision_error = authority.proposal_decision(tx, approval_id, request.workspace_id, request, stored)
            if not approved then return failure("DENIED", decision_error or "DENIED: profile approval is invalid") end
            local saved = put(store, tx, request, owner, caller, selected_feed, approved)
            local value = saved.ok and bounds.object(saved.value) or nil
            if not value then return saved end
            local problem = outcome.report(tx, approval_id, "succeeded", {ok = true, profile_id = value.profile_id,
                revision = value.revision, grant_id = value.grant_id}, clock.stamp(clock.milliseconds()))
            return problem and failure("STORAGE", problem) or saved
        end)
    else
        result = transaction.write(store.db, "profiles", function(tx: sql.Transaction): Result
            local changed: Result
            if input.operation == "reset_home" then
                if not home then return failure("UNAVAILABLE", "Profile home lifecycle unavailable") end
                local current = get(store, tx, request, selected_feed, owner)
                local value = current.ok and bounds.object(current.value)
                local profile = value and value.tombstone == false and protocol.profile(value.profile)
                if not profile or not profile.placement or profile.placement.kind ~= "docker" then return failure("INVALID_ARGUMENT", "Select a saved Docker profile") end
                request.profile = profile
                changed = put(store, tx, request, owner, caller, selected_feed)
            else
                changed = remove(store, tx, request, owner, caller, selected_feed)
            end
            if changed.ok and not changed.replayed and home then
                local err = home(tx, input.operation == "reset_home")
                if err then return failure("UNAVAILABLE", err) end
            end
            return changed
        end)
    end
    store:close()
    return result
end

return M

-- MIT. Queries for the approvals authority.
local sql = require("sql")
local hash = require("hash")
local security = require("security")
local bounds = require("bounds")
local canonical = require("canonical")
local resources = require("resources")
local store = require("store")
local part_authority = require("part_authority")
local part_model = require("part_model")
local part_projections = require("part_projections")
local part_records = require("part_records")
local lifecycle = require("lifecycle")
local part_values = require("part_values")
local M = {}
type Result = part_model.Result
type Object = part_model.Object
type Row = part_model.Row
local failure = part_values.failure
local storage = part_values.storage
local success = part_values.success
local node = part_values.node
local text = part_values.text
local integer = part_values.integer
local decode_row = part_records.decode_row
local load = part_records.load
local authenticated_definition = part_authority.authenticated_definition
local eligible = part_authority.eligible
local expire_if_due = part_projections.expire_if_due
local function may_read(actor: string, row: Row): (boolean, string?)
    if row.requester_id == actor then return true, nil end
    if security.can(part_model.MANAGE, text(row.workspace_id) or "") then return true, nil end
    return eligible(actor, row)
end
local function op_read(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local unknown_field = bounds.fields(object, {"approval_id"})
    if unknown_field then return failure("INVALID_ARGUMENT", unknown_field) end
    local approval_id = bounds.id(object.approval_id)
    if not approval_id then return failure("INVALID_ARGUMENT", "approval_id is not an identifier") end
    local row, load_error = load(tx, approval_id)
    if load_error then return storage(load_error) end
    if not row then return failure("NOT_FOUND", "approval request does not exist") end
    local allowed, policy_error = may_read(actor, row)
    if policy_error then return storage(policy_error) end
    if not allowed then return failure("DENIED", "caller may not read this request") end
    local current, expire_error, expired_now = expire_if_due(tx, row, now)
    if not current then return storage(expire_error or "expire approval") end
    return success(part_records.view(current), not expired_now)
end
-- changes: an approver's bounded catch-up over one workspace's changes.
local function changes_after(tx: sql.Transaction, actor: string, owner: string, workspace: string, after: integer, limit: integer): ({Object}?, integer, boolean, string?)
    local rows, rows_error = store.changed_after(tx, after, limit, workspace)
    if not rows then return nil, after, false, rows_error end
    local changes: {Object} = {}
    local next_seq = after
    for _, raw in ipairs(rows) do
        local row, decode_error = decode_row(raw, tx)
        local sequence = bounds.count((bounds.object(raw) or {}).seq)
        if not row or not sequence then return nil, after, false, "decode approval change: " .. tostring(decode_error) end
        next_seq = sequence
        if row.owner_node == owner then
            local visible, policy_error = eligible(actor, row)
            if policy_error then return nil, after, false, policy_error end
            if visible then changes[#changes + 1] = {seq = sequence, approval_id = row.approval_id, revision = row.revision, at = row.updated_at, request = part_records.view(row)} end
        end
    end
    return changes, next_seq, #rows == limit, nil
end
local function op_inbox(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local unknown_field = bounds.fields(object, {"workspace_id", "after_seq", "limit"})
    if unknown_field then return failure("INVALID_ARGUMENT", unknown_field) end
    local workspace_id = bounds.id(object.workspace_id)
    local after = bounds.count(object.after_seq == nil and 0 or object.after_seq)
    local limit = bounds.integer(object.limit == nil and part_model.MAX_INBOX or object.limit)
    if not workspace_id then return failure("INVALID_ARGUMENT", "workspace_id is not an identifier") end
    if not after then return failure("INVALID_ARGUMENT", "after_seq must be a nonnegative integer") end
    if not limit or limit < 1 or limit > part_model.MAX_INBOX then return failure("INVALID_ARGUMENT", "limit must be between 1 and " .. tostring(part_model.MAX_INBOX)) end
    if not security.can(part_model.DECIDE, workspace_id) then return failure("DENIED", "caller may not read the inbox of workspace " .. workspace_id) end
    local owner, node_error = node()
    if not owner then return failure("UNAVAILABLE", node_error or "native node identity is unavailable") end
    local changes, next_seq, more, err = changes_after(tx, actor, owner, workspace_id, after, limit)
    if not changes then return storage(err or "read inbox") end
    return success({changes = changes, next_seq = next_seq, more = more}, false)
end
-- list: the requester's own requests, newest first, bounded.
-- A visibility-scoped snapshot/feed adapter over the approval owner's existing
-- transactional ledger. It never copies approval authority into the sync store.
local function feed_scope(actor: string, workspace: string): (string?, string?, string?, Result?)
    local native, native_error = node()
    if not native then return nil, nil, nil, failure("UNAVAILABLE", "native node identity unavailable: " .. tostring(native_error)) end
    if not security.can(part_model.DECIDE, workspace) then return nil, nil, nil, failure("DENIED", "caller may not read this workspace inbox") end
    local policies, policy_error = resources.policies()
    if not policies then return nil, nil, nil, storage(policy_error or "read approver policies") end
    local encoded, encode_error = canonical.encode({actor = actor, definition_id = authenticated_definition(actor),
        workspace = workspace, policies = policies})
    if not encoded then return nil, nil, nil, storage(encode_error or "encode approval visibility") end
    local scope, scope_error = hash.sha256(encoded)
    local feed, feed_error = hash.sha256(workspace)
    if not scope or scope_error or not feed or feed_error then return nil, nil, nil, storage("measure approval visibility") end
    return "approvals." .. feed, scope, native, nil
end
local function op_feed_snapshot(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local extra = bounds.fields(object, {"workspace_id", "limit", "after_key", "expected_cursor", "expected_scope_revision"})
    if extra then return failure("INVALID_ARGUMENT", extra) end
    local workspace = bounds.id(object.workspace_id)
    local parsed_limit = bounds.integer(object.limit == nil and 64 or object.limit)
    local after = object.after_key == nil and "" or bounds.id(object.after_key)
    if not workspace then return failure("INVALID_ARGUMENT", "invalid snapshot workspace") end
    if not parsed_limit then return failure("INVALID_ARGUMENT", "invalid snapshot limit") end
    local fetch_limit: integer = parsed_limit + 1
    if parsed_limit < 1 or parsed_limit > 64 then return failure("INVALID_ARGUMENT", "snapshot limit must be between 1 and 64") end
    if not after then return failure("INVALID_ARGUMENT", "invalid snapshot after_key") end
    local limit: integer = parsed_limit
    local feed, scope, owner, refused = feed_scope(actor, workspace)
    if not feed or not scope or not owner then return refused or storage("read feed scope") end
    local cursor, cursor_error = store.head(tx)
    if not cursor then return storage(cursor_error or "read approval changes") end
    if object.expected_cursor ~= nil and bounds.count(object.expected_cursor) == nil then return failure("INVALID_ARGUMENT", "invalid expected_cursor") end
    if object.expected_scope_revision ~= nil and (type(object.expected_scope_revision) ~= "string" or
        #object.expected_scope_revision ~= 64 or not object.expected_scope_revision:match("^[0-9a-f]+$")) then
        return failure("INVALID_ARGUMENT", "invalid expected_scope_revision")
    end
    if after ~= "" and (object.expected_cursor == nil or object.expected_scope_revision == nil) then return failure("INVALID_ARGUMENT", "snapshot continuation requires cursor and scope revision") end
    if (object.expected_cursor ~= nil and object.expected_cursor ~= cursor) or
        (object.expected_scope_revision ~= nil and object.expected_scope_revision ~= scope) then
        return failure("RESET_REQUIRED", "snapshot changed; restart from its first page")
    end
    local rows, err = store.snapshot(tx, owner, workspace, after, fetch_limit)
    if err or not rows then return storage("read approval snapshot") end
    local items: {Object} = {}
    local next_key: string? = nil
    local page_bytes, truncated = 0, false
    for index, raw in ipairs(rows) do
        if index > limit then break end
        local row, decode_error = decode_row(raw, tx)
        if not row then return storage("decode approval snapshot: " .. tostring(decode_error)) end
        local raw_row = bounds.object(raw)
        local sequence = raw_row and bounds.count(raw_row.seq)
        if not sequence then return storage("approval projection has no valid ledger position") end
        local visible, policy_error = eligible(actor, row)
        if policy_error then return storage(policy_error) end
        if visible then
            local item: Object = {schema = "bee.sync-projection@1", owner_id = owner, feed = feed,
                key = row.approval_id, revision = row.revision, value = part_records.view(row), tombstone = false,
                sequence = sequence, updated_at = row.updated_at}
        local encoded = canonical.encode(item, 196608)
            if not encoded then return storage("encode approval projection") end
            if #encoded > 196608 then return failure("CAPACITY_EXHAUSTED", "approval projection exceeds feed capacity") end
            if page_bytes + #encoded > 196608 then truncated = true; break end
            page_bytes = page_bytes + #encoded
            items[#items + 1] = item
        end
        next_key = text(row.approval_id)
    end
    local _, checked_scope, checked_owner, checked_error = feed_scope(actor, workspace)
    if checked_error then return checked_error end
    if checked_scope ~= scope or checked_owner ~= owner then return failure("RESET_REQUIRED", "approval visibility changed") end
    return success({schema = "bee.sync-snapshot@1", owner_id = owner, feed = feed, cursor = cursor,
        earliest_cursor = 0, scope_revision = scope, items = items, complete = not truncated and #rows <= limit,
        next_key = (truncated or #rows > limit) and next_key or nil, reset_required = false}, false)
end
local function op_feed_read_after(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local extra = bounds.fields(object, {"workspace_id", "cursor", "limit", "expected_scope_revision"})
    if extra then return failure("INVALID_ARGUMENT", extra) end
    local workspace, cursor = bounds.id(object.workspace_id), bounds.count(object.cursor)
    if not workspace or not cursor then return failure("INVALID_ARGUMENT", "invalid feed request") end
    if type(object.expected_scope_revision) ~= "string" or #object.expected_scope_revision ~= 64 or
        not object.expected_scope_revision:match("^[0-9a-f]+$") then return failure("INVALID_ARGUMENT", "invalid expected_scope_revision") end
    local feed, scope, owner, refused = feed_scope(actor, workspace)
    if not feed or not scope or not owner then return refused or storage("read feed scope") end
    if object.expected_scope_revision ~= scope then return failure("RESET_REQUIRED", "take a snapshot of the current approval visibility") end
    local limit = bounds.integer(object.limit == nil and part_model.MAX_INBOX or object.limit)
    if not limit or limit < 1 or limit > part_model.MAX_INBOX then return failure("INVALID_ARGUMENT", "limit must be between 1 and " .. tostring(part_model.MAX_INBOX)) end
    local changes, last, more, page_error = changes_after(tx, actor, owner, workspace, cursor, limit)
    if not changes then return storage(page_error or "read approval page") end
    local events: {Object} = {}
    local page_bytes, truncated = 0, false
    local next_cursor = last
    for _, change in ipairs(changes) do
        local request = bounds.object(change.request)
        if not request then return storage("read approval change") end
        local item: Object = {schema = "bee.sync-event@1", owner_id = owner, feed = feed, sequence = change.seq,
            event_id = tostring(request.approval_id) .. "/" .. tostring(change.seq), event_type = "approval.changed",
            projection_key = request.approval_id, revision = request.revision, tombstone = false,
            payload = {schema_revision = "bee.approval-projection@1", request = request}, committed_at = request.updated_at}
            local encoded = canonical.encode(item, 196608)
        if not encoded then return storage("encode approval event") end
        if #encoded > 196608 then return failure("CAPACITY_EXHAUSTED", "approval event exceeds feed capacity") end
        if page_bytes + #encoded > 196608 then
            truncated = true
            next_cursor = events[#events].sequence
            break
        end
        page_bytes = page_bytes + #encoded
        events[#events + 1] = item
    end
    local head, head_error = store.head(tx)
    if not head then return storage(head_error or "read approval changes") end
    if cursor > head then return failure("INVALID_ARGUMENT", "cursor is ahead of the inbox") end
    local _, checked_scope, checked_owner, checked_error = feed_scope(actor, workspace)
    if checked_error then return checked_error end
    if checked_scope ~= scope or checked_owner ~= owner then return failure("RESET_REQUIRED", "approval visibility changed") end
    return success({schema = "bee.sync-page@1", owner_id = owner, feed = feed, scope_revision = scope,
        events = events, next_cursor = next_cursor, more = truncated or more, head_cursor = head,
        earliest_cursor = 0, reset_required = false}, false)
end
local function list_filter(object: Object, now: integer): (store.ListFilter?, string?)
    local filter: store.ListFilter = {now = now}
    if object.policy ~= nil then
        local policy = bounds.id(object.policy)
        if not policy then return nil, "policy is not an identifier" end
        filter.policy = policy
    end
    if object.ref ~= nil then
        local ref = bounds.id(object.ref)
        if not ref then return nil, "ref is not an identifier" end
        filter.ref = ref
    end
    if object.states ~= nil then
        local raw_states = bounds.dense_list(object.states, #part_model.STATES, "states")
        if not raw_states or #raw_states == 0 then return nil, "states must be a non-empty list of approval states" end
        local states: {string} = {}
        for _, raw in ipairs(raw_states) do
            local state = bounds.member(raw, part_model.STATES)
            if not state then return nil, "state is invalid" end
            states[#states + 1] = state
        end
        filter.states = states
    end
    if object.decision ~= nil then
        local decision = bounds.member(object.decision, {"approved", "denied"})
        if not decision then return nil, "decision must be approved or denied" end
        filter.decision = decision
    end
    if object.active_window ~= nil then
        if type(object.active_window) ~= "boolean" then return nil, "active_window must be a boolean" end
        filter.active_window = object.active_window
    end
    if object.live_pending ~= nil then
        if type(object.live_pending) ~= "boolean" then return nil, "live_pending must be a boolean" end
        filter.live_pending = object.live_pending
    end
    if filter.active_window and filter.live_pending then
        return nil, "active_window and live_pending cannot both be true"
    end
    if object.payload_match ~= nil then
        local raw_match = bounds.object(object.payload_match)
        if not raw_match then return nil, "payload_match must be an object" end
        local keys: {string} = {}
        for key, value in pairs(raw_match) do
            if type(key) ~= "string" or #key > 64 or not key:match("^[a-z][a-z0-9_]*$") then
                return nil, "payload_match key is invalid"
            end
            if not bounds.id(value) then return nil, "payload_match value for " .. key .. " is not an identifier" end
            keys[#keys + 1] = key
            if #keys > 8 then return nil, "payload_match exceeds 8 fields" end
        end
        table.sort(keys)
        local pairs_list: {{key: string, value: string}} = {}
        for _, key in ipairs(keys) do
            pairs_list[#pairs_list + 1] = {key = key, value = tostring(raw_match[key])}
        end
        filter.payload_match = pairs_list
    end
    return filter, nil
end
local function op_list(tx: sql.Transaction, actor: string, object: Object, now: integer, prepared: Object?): Result
    local unknown_field = bounds.fields(object, {"workspace_id", "limit", "policy", "ref", "states", "decision", "active_window", "live_pending", "payload_match"})
    if unknown_field then return failure("INVALID_ARGUMENT", unknown_field) end
    local limit = bounds.integer(object.limit == nil and part_model.MAX_LIST or object.limit)
    if not limit or limit < 1 or limit > part_model.MAX_LIST then return failure("INVALID_ARGUMENT", "limit must be between 1 and " .. tostring(part_model.MAX_LIST)) end
    local workspace_id: string? = nil
    if object.workspace_id ~= nil then
        workspace_id = bounds.id(object.workspace_id)
        if not workspace_id then return failure("INVALID_ARGUMENT", "workspace_id is not an identifier") end
    end
    local filter, filter_error = list_filter(object, now)
    if not filter then return failure("INVALID_ARGUMENT", filter_error or "invalid list filter") end
    local rows, err = store.list(tx, actor, workspace_id, limit, filter)
    if err or not rows then return storage("list approval requests") end
    local ids: {string} = {}
    for _, raw in ipairs(rows) do
        local id = bounds.object(raw) and bounds.id((bounds.object(raw) or {}).approval_id)
        if id then ids[#ids + 1] = id end
    end
    local fetched, fetch_error = lifecycle.fetch(tx, ids)
    if not fetched then return storage(fetch_error or "read approval lifecycles") end
    local views: {Object} = {}
    for _, raw in ipairs(rows) do
        local row, decode_error = decode_row(raw, tx, fetched)
        if not row then return storage("decode approval list: " .. tostring(decode_error)) end
        views[#views + 1] = part_records.view(row)
    end
    return success({requests = views}, false)
end
local function op_node_summary(tx: sql.Transaction, _: string, object: Object, now: integer, _prepared: Object?): Result
    if next(object) ~= nil then return failure("INVALID_ARGUMENT", "node summary accepts an empty object") end
    if not security.can("bee.approvals.summary", "node") then return failure("DENIED", "caller may not summarize node approvals") end
    local current, node_error = node()
    if not current then return failure("UNAVAILABLE", node_error or "node identity is unavailable") end
    local count, count_error = store.node_pending_count(tx, current, now)
    if count == nil then return storage(count_error or "count node pending approvals") end
    return success({pending_approvals = count}, false)
end
M.op_feed_read_after = op_feed_read_after
M.op_feed_snapshot = op_feed_snapshot
M.op_inbox = op_inbox
M.op_list = op_list
M.op_node_summary = op_node_summary
M.op_read = op_read
return M

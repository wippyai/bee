-- MIT. Pure decoder and reducer for records transported from bee.sync. Feed
-- adapters supply their own payload decoder; this layer verifies the common
-- owner, feed, cursor, revision and tombstone envelope before a UI folds it.
local bounds = require("bounds")
local limits = require("limits")
local M = {}
M.EVENT_SCHEMA = "bee.sync-event@1"
M.PROJECTION_SCHEMA = "bee.sync-projection@1"
M.PAGE_SCHEMA = "bee.sync-page@1"
M.SNAPSHOT_SCHEMA = "bee.sync-snapshot@1"
type Object = {[string]: unknown}
type PayloadDecoder = (unknown) -> (unknown?, string?)
type Event = {owner_id: string, feed: string, sequence: integer, event_id: string, event_type: string, payload: unknown,
    projection_key: string, revision: integer, tombstone: boolean, committed_at: string}
type Projection = {owner_id: string, feed: string, key: string, revision: integer, value: unknown, tombstone: boolean,
    sequence: integer, updated_at: string}
type Page = {owner_id: string, feed: string, events: {Event}, next_cursor: integer, more: boolean, head_cursor: integer,
    earliest_cursor: integer, scope_revision: string?}
type Snapshot = {owner_id: string, feed: string, items: {Projection}, next_key: string?, complete: boolean, cursor: integer,
    earliest_cursor: integer, scope_revision: string?}
type State = {owner_id: string, feed: string, cursor: integer, earliest_cursor: integer, projections: {[string]: Projection},
    snapshot_cursor: integer?, snapshot_after: string?, scope_revision: string?}
type EventReducer = (State, Event) -> (boolean?, string?)
local function envelope(value: Object, schema: string, owner: string, feed: string): string?
    if value.schema ~= schema then return "sync schema is unsupported" end
    if value.owner_id ~= owner then return "sync owner does not match" end
    if value.feed ~= feed then return "sync feed does not match" end
    return nil
end
local function optional_scope(value: unknown, label: string): (string?, string?)
    if value == nil then return nil, nil end
    local scope = bounds.id(value)
    if not scope then return nil, label .. " scope_revision is invalid" end
    return scope, nil
end
local function open(value: unknown, schema: string, owner: string, feed: string, allowed: {string}, label: string): (Object?, string?)
    local item = bounds.object(value)
    if not item then return nil, label .. " is not an object" end
    local unexpected = bounds.fields(item, allowed)
    if unexpected then return nil, unexpected end
    local common = envelope(item, schema, owner, feed)
    if common then return nil, common end
    return item, nil
end
function M.event(value: unknown, owner: string, feed: string, decode_payload: PayloadDecoder?): (Event?, string?)
    local item, open_error = open(value, M.EVENT_SCHEMA, owner, feed,
        {"schema", "owner_id", "feed", "sequence", "event_id", "event_type", "payload", "projection_key", "revision", "tombstone", "committed_at"}, "sync event")
    if not item then return nil, open_error end
    local sequence, revision = bounds.count(item.sequence, bounds.MAX_SAFE_INTEGER), bounds.count(item.revision, bounds.MAX_SAFE_INTEGER)
    local event_id, event_type, projection_key, committed_at = bounds.id(item.event_id), bounds.id(item.event_type), bounds.id(item.projection_key), bounds.id(item.committed_at)
    local tombstone = item.tombstone
    if not sequence or sequence < 1 or not revision or revision < 1 or not event_id or not event_type or not projection_key or not committed_at or type(tombstone) ~= "boolean" or item.payload == nil then
        return nil, "sync event has invalid fields"
    end
    local payload = item.payload
    if decode_payload then
        local decoded, decode_error = decode_payload(payload)
        if decoded == nil then return nil, decode_error or "sync event payload is invalid" end
        payload = decoded
    end
    return {owner_id = owner, feed = feed, sequence = sequence, event_id = event_id, event_type = event_type, payload = payload,
        projection_key = projection_key, revision = revision, tombstone = tombstone, committed_at = committed_at}, nil
end
function M.projection(value: unknown, owner: string, feed: string, decode_value: PayloadDecoder?): (Projection?, string?)
    local item, open_error = open(value, M.PROJECTION_SCHEMA, owner, feed,
        {"schema", "owner_id", "feed", "key", "revision", "value", "tombstone", "sequence", "updated_at"}, "sync projection")
    if not item then return nil, open_error end
    local key, updated_at = bounds.id(item.key), bounds.id(item.updated_at)
    local revision, sequence = bounds.count(item.revision, bounds.MAX_SAFE_INTEGER), bounds.count(item.sequence, bounds.MAX_SAFE_INTEGER)
    local tombstone = item.tombstone
    if not key or not updated_at or not revision or revision < 1 or not sequence or sequence < 1 or type(tombstone) ~= "boolean" then
        return nil, "sync projection has invalid fields"
    end
    if tombstone then
        if item.value ~= nil then return nil, "sync tombstone has a value" end
        return {owner_id = owner, feed = feed, key = key, revision = revision, value = nil, tombstone = true, sequence = sequence, updated_at = updated_at}, nil
    end
    if item.value == nil then return nil, "sync projection has no value" end
    local decoded = item.value
    if decode_value then
        local decode_error: string?
        decoded, decode_error = decode_value(item.value)
        if decoded == nil then return nil, decode_error or "sync projection value is invalid" end
    end
    return {owner_id = owner, feed = feed, key = key, revision = revision, value = decoded, tombstone = false, sequence = sequence, updated_at = updated_at}, nil
end
function M.page(value: unknown, owner: string, feed: string, decode_payload: PayloadDecoder?): (Page?, string?)
    local item, open_error = open(value, M.PAGE_SCHEMA, owner, feed,
        {"schema", "owner_id", "feed", "events", "next_cursor", "more", "head_cursor", "earliest_cursor", "scope_revision", "reset_required"}, "sync page")
    if not item then return nil, open_error end
    if item.reset_required ~= false then return nil, "sync page requires reset" end
    local raw_events = bounds.array(item.events, limits.MAX_PAGE)
    local next_cursor, head, earliest = bounds.count(item.next_cursor, bounds.MAX_SAFE_INTEGER), bounds.count(item.head_cursor, bounds.MAX_SAFE_INTEGER), bounds.count(item.earliest_cursor, bounds.MAX_SAFE_INTEGER)
    local more = item.more
    local scope_revision, scope_error = optional_scope(item.scope_revision, "sync page")
    if scope_error then return nil, scope_error end
    if not raw_events or next_cursor == nil or head == nil or earliest == nil or type(more) ~= "boolean" or earliest > head or next_cursor > head then
        return nil, "sync page has invalid fields"
    end
    local events: {Event} = {}
    local prior = 0
    for index, raw in ipairs(raw_events) do
        local event, event_error = M.event(raw, owner, feed, decode_payload)
        if not event then return nil, event_error end
        if event.sequence <= prior then return nil, "sync page is not ordered" end
        prior = event.sequence
        events[index] = event
    end
    if #events > 0 and events[#events].sequence > next_cursor then return nil, "sync page cursor precedes events" end
    return {owner_id = owner, feed = feed, events = events, next_cursor = next_cursor,
        more = more, head_cursor = head, earliest_cursor = earliest, scope_revision = scope_revision}, nil
end
function M.snapshot(value: unknown, owner: string, feed: string, decode_value: PayloadDecoder?): (Snapshot?, string?)
    local item, open_error = open(value, M.SNAPSHOT_SCHEMA, owner, feed,
        {"schema", "owner_id", "feed", "items", "next_key", "complete", "cursor", "earliest_cursor", "scope_revision", "reset_required"}, "sync snapshot")
    if not item then return nil, open_error end
    if item.reset_required ~= false then return nil, "sync snapshot requires reset" end
    local raw_items = bounds.array(item.items, limits.MAX_PAGE)
    local cursor, earliest = bounds.count(item.cursor, bounds.MAX_SAFE_INTEGER), bounds.count(item.earliest_cursor, bounds.MAX_SAFE_INTEGER)
    local complete = item.complete
    local next_key: string? = nil
    if item.next_key ~= nil then
        next_key = bounds.id(item.next_key)
        if not next_key then return nil, "sync snapshot has invalid fields" end
    end
    local scope_revision, scope_error = optional_scope(item.scope_revision, "sync snapshot")
    if scope_error then return nil, scope_error end
    if not raw_items or cursor == nil or earliest == nil or earliest > cursor or type(complete) ~= "boolean" or (not complete and not next_key) or (complete and next_key ~= nil) then
        return nil, "sync snapshot has invalid fields"
    end
    local items: {Projection} = {}
    local prior = ""
    for index, raw in ipairs(raw_items) do
        local projection, projection_error = M.projection(raw, owner, feed, decode_value)
        if not projection then return nil, projection_error end
        if projection.key <= prior then return nil, "sync snapshot is not ordered" end
        prior = projection.key
        items[index] = projection
    end
    if next_key and #items > 0 and next_key ~= items[#items].key then return nil, "sync snapshot key does not match items" end
    return {owner_id = owner, feed = feed, items = items, next_key = next_key,
        complete = complete, cursor = cursor, earliest_cursor = earliest, scope_revision = scope_revision}, nil
end
function M.new(owner: string, feed: string): State
    return {owner_id = owner, feed = feed, cursor = 0, earliest_cursor = 0, projections = {},
        snapshot_cursor = nil, snapshot_after = nil, scope_revision = nil}
end
function M.fold_projection(state: State, projection: Projection): boolean
    local current = state.projections[projection.key]
    if current and current.revision >= projection.revision then return false end
    state.projections[projection.key] = projection
    return true
end
local function copy_state(state: State): State
    local projections: {[string]: Projection} = {}
    for key, value in pairs(state.projections) do projections[key] = value end
    return {owner_id = state.owner_id, feed = state.feed, cursor = state.cursor, earliest_cursor = state.earliest_cursor,
        projections = projections, snapshot_cursor = state.snapshot_cursor, snapshot_after = state.snapshot_after,
        scope_revision = state.scope_revision}
end
function M.apply_page(state: State, page: Page, reduce_event: EventReducer?): (boolean?, string?)
    if state.snapshot_cursor ~= nil then return nil, "finish snapshot before reading events" end
    if page.owner_id ~= state.owner_id or page.feed ~= state.feed then return nil, "sync page belongs to another feed" end
    if state.cursor < page.earliest_cursor then return nil, "sync state requires reset" end
    if state.scope_revision ~= nil and page.scope_revision ~= state.scope_revision then return nil, "sync page scope changed" end
    local working = copy_state(state)
    if working.scope_revision == nil then working.scope_revision = page.scope_revision end
    local changed = false
    local prior = working.cursor
    for _, event in ipairs(page.events) do
        -- Feed adapters may apply an authorized filter. The cursor still
        -- advances over invisible records, so visible event sequence values
        -- need only increase; they need not be consecutive.
        if event.sequence <= prior or event.sequence > page.next_cursor then return nil, "sync event is outside the page cursor" end
        prior = event.sequence
        if reduce_event then
            local did_change, reduce_error = reduce_event(working, event)
            if did_change == nil then return nil, reduce_error or "sync event reducer failed" end
            if did_change then changed = true end
        end
    end
    if page.next_cursor < working.cursor then return nil, "sync page moves cursor backwards" end
    -- Invisible trailing events still advance the owner's scan cursor.
    if page.next_cursor < prior then return nil, "sync page cursor precedes events" end
    state.cursor, state.earliest_cursor, state.projections = page.next_cursor, page.earliest_cursor, working.projections
    state.snapshot_cursor, state.snapshot_after, state.scope_revision = working.snapshot_cursor, working.snapshot_after, working.scope_revision
    return changed, nil
end
function M.apply_snapshot(state: State, snapshot: Snapshot): (boolean?, string?)
    if snapshot.owner_id ~= state.owner_id or snapshot.feed ~= state.feed then return nil, "sync snapshot belongs to another feed" end
    if state.snapshot_cursor == nil then
        state.snapshot_cursor = snapshot.cursor
        state.snapshot_after = ""
        state.projections = {}
        state.scope_revision = snapshot.scope_revision
    elseif state.snapshot_cursor ~= snapshot.cursor then
        return nil, "sync snapshot cursor changed"
    elseif state.scope_revision ~= snapshot.scope_revision then
        return nil, "sync snapshot scope changed"
    end
    local changed = false
    for _, projection in ipairs(snapshot.items) do if M.fold_projection(state, projection) then changed = true end end
    state.snapshot_after = snapshot.next_key
    if snapshot.complete then
        state.cursor = snapshot.cursor
        state.earliest_cursor = snapshot.earliest_cursor
        state.snapshot_cursor, state.snapshot_after = nil, nil
    end
    return changed, nil
end
function M.reset(state: State)
    state.cursor, state.earliest_cursor, state.projections, state.snapshot_cursor, state.snapshot_after, state.scope_revision = 0, 0, {}, nil, nil, nil
end
return M

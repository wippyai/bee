-- MIT. The records a carrier commits besides its agent's output: its own
-- control events, and the hooks it claimed from the gateway.
local bounds = require("bounds")
local hash = require("hash")
local canonical = require("canonical")
local gateway_hooks = require("gateway_hooks")
local M = {}
M.MAX_CLAIMED_HOOKS = 16
type Object = {[string]: unknown}
type Batch = {records: {Object}, event_ids: {string}, activity: string?}
-- control is one event of Bee's own on the thread, under a key that a
-- replacement carrier derives again.
function M.control(event_name: string, event_key: string, payload: Object): Object
    return {source = "bee", body = {type = "extension", event_key = event_key,
        data = {type = "extension", event_name = event_name, event_revision = "1", payload_json = assert(canonical.encode(payload))}}}
end
-- hook_write is a permission answer handed to the hook that waits for it.
function M.hook_write(write_id: string): Object
    return M.control("bee.carrier.write", "write:" .. write_id .. ":prepared", {write_id = write_id, phase = "prepared", delivery = "hook", acknowledgment = "unproven"})
end
-- What the person reads of an event. An event that describes one occurrence
-- cannot be attributed without that occurrence's identity; a stop has none by
-- design and reports only that activity ended.
local ACTIVITY: {[string]: {label: string, attributed: boolean?}} = {
    SessionStart = {label = "Session started"}, UserPromptSubmit = {label = "Working", attributed = true},
    PreToolUse = {label = "Using tool", attributed = true}, PostToolUse = {label = "Working", attributed = true},
    PostToolUseFailure = {label = "Tool failed", attributed = true}, Stop = {label = "Idle"},
    StopFailure = {label = "Needs attention"}, SessionEnd = {label = "Session ended"},
}
local function text(value: unknown, maximum: integer): boolean
    return type(value) == "string" and #value > 0 and #value <= maximum and not value:find("%c")
end
-- invalid says what is wrong with one claimed hook.
local function invalid(item: Object): string?
    local unknown_field = bounds.fields(item, {"event_id", "event", "occurrence", "ambiguous", "provenance", "sequence", "fields", "digest", "created_at"})
    if unknown_field then return unknown_field end
    if not bounds.id(item.event_id) then return "invalid event_id" end
    if type(item.event) ~= "string" or not gateway_hooks.known(item.event) then return "unknown hook event: " .. tostring(item.event) end
    if not text(item.occurrence, 512) then return "invalid occurrence" end
    if type(item.ambiguous) ~= "boolean" then return "ambiguous must be boolean" end
    if not bounds.id(item.provenance) then return "invalid provenance" end
    if not bounds.count(item.sequence) then return "invalid sequence" end
    if item.digest ~= nil and not bounds.id(item.digest) then return "invalid digest" end
    if item.created_at ~= nil and not text(item.created_at, 128) then return "invalid created_at" end
    return nil
end
-- batch turns claimed hooks into records. A hook that is malformed refuses the
-- whole claim, so none is skipped silently.
function M.batch(binding_id: string, turn_id: string?, items: unknown): (Batch?, string?)
    if not bounds.id(binding_id) then return nil, "invalid binding_id" end
    if turn_id ~= nil and not bounds.id(turn_id) then return nil, "invalid turn_id" end
    local rows, array_error = bounds.array(items, M.MAX_CLAIMED_HOOKS)
    if not rows then return nil, "hook records: " .. tostring(array_error) end
    local batch: Batch = {records = {}, event_ids = {}, activity = nil}
    local seen: {[string]: boolean} = {}
    for index, raw in ipairs(rows) do
        local where = "hook record " .. tostring(index) .. ": "
        local item = bounds.object(raw)
        if not item then return nil, where .. "must be an object" end
        local problem = invalid(item)
        if problem then return nil, where .. problem end
        local event, event_id = tostring(item.event), tostring(item.event_id)
        if seen[event_id] then return nil, where .. "duplicate event_id: " .. event_id end
        seen[event_id] = true
        local fields, fields_error = gateway_hooks.stored_fields(item.fields)
        if not fields or fields.event ~= event then return nil, where .. tostring(fields_error or "event mismatch between record and fields") end
        -- A known occurrence keys its record by the occurrence's digest, so the
        -- key stays within the observation key bound for any valid occurrence
        -- and the same occurrence always yields the same record.
        local key = "hook:" .. event_id
        if not item.ambiguous then key = "hook:" .. binding_id .. ":" .. event .. ":" .. assert(hash.sha256(tostring(item.occurrence))) end
        local record = M.control("bee.harness.hook", key, {event_id = event_id, event = event, occurrence = item.occurrence, ambiguous = item.ambiguous,
            provenance = item.provenance, sequence = item.sequence, fields = fields, binding_id = binding_id})
        record.turn_id = turn_id
        batch.records[#batch.records + 1] = record
        batch.event_ids[index] = event_id
        -- A turn-ending hook is also a hook-sourced turn signal, keyed to the
        -- same occurrence, so thread readers see a window harness end its
        -- turn the way a stream harness reports it. Only a failure names an
        -- outcome.
        if event == "Stop" or event == "StopFailure" then
            batch.records[#batch.records + 1] = {source = "hook", turn_id = turn_id, body = {type = "turn.signal", event_key = key .. ":turn",
                data = {type = "turn.signal", phase = "ended", reported_outcome = event == "StopFailure" and "failed" or nil}}}
        end
        -- Only these labels leave the decoder; no prompt, tool input or
        -- provider text becomes presentation.
        local activity = ACTIVITY[event]
        if activity then batch.activity = item.ambiguous and activity.attributed and "Activity uncertain" or activity.label end
    end
    return batch, nil
end
return M

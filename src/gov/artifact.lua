-- SPDX-License-Identifier: MIT
-- Immutable artifact owner: canonical bytes, SHA-256 digest, Origin, Artifact,
-- and bounded entry decoding. Only artifact bytes and approved Review bytes
-- receive canonical encodings.
local canonical = require("canonical")
local bounds = require("bounds")
local hash = require("hash")
local json = require("json")
local hive_operations = require("hive_operations")
local descriptor = require("descriptor")
local store = require("store")

local M = {}

M.SCHEMA = "bee.governance-artifact@1"
M.MAX_ENTRIES = 512
M.MAX_ID_BYTES = 160
M.MAX_DEPTH = 16
M.MAX_BYTES = 262144
M.MAX_CONFIG_FIELDS = 32
M.MAX_VALUES = 8192
M.MAX_TITLE = 80

type Meta = {[string]: unknown}
type Entry = {id: string, kind: string, meta: Meta, data: {[string]: unknown}}
type Origin = {node: string, component: string, version: string, maker: string}
type Artifact = {digest: string, bytes: string, title: string, origin: Origin}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Meter = {bytes: integer, values: integer}

local function refuse(code: string, message: string, target: string?): Refusal
    return {code = code, target = target, message = message, remedy = "supply a valid canonical artifact"}
end

local function entry_id(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > M.MAX_ID_BYTES then return nil end
    if value:find("%c") or not value:match("^[A-Za-z0-9][A-Za-z0-9_.-]*:[A-Za-z0-9][A-Za-z0-9_.-]*$") then return nil end
    return value
end

local function entry_kind(value: unknown): string?
    if type(value) ~= "string" or #value == 0 or #value > M.MAX_ID_BYTES then return nil end
    if value:find("%c") or not value:match("^[A-Za-z0-9][A-Za-z0-9_.-]*$") then return nil end
    return value
end

local function copy_value(value: unknown, depth: integer, active: {[table]: boolean}, meter: Meter): (unknown?, string?)
    if depth > M.MAX_DEPTH then return nil, "artifact value nests too deeply" end
    meter.values = meter.values + 1
    if meter.values > M.MAX_VALUES then return nil, "artifact contains too many values" end
    local value_type = type(value)
    if value_type == "string" then
        meter.bytes = meter.bytes + #value
        if meter.bytes > M.MAX_BYTES then return nil, "artifact values exceed bound" end
        return value, nil
    end
    if value == nil or value_type == "boolean" or value_type == "number" then return value, nil end
    if value_type ~= "table" then return nil, "artifact contains an unsupported value" end
    local source = value :: {[unknown]: unknown}
    if active[source] then return nil, "artifact contains a cyclic value" end
    active[source] = true
    local total = 0
    local strings: {string} = {}
    for key in pairs(source) do
        total = total + 1
        if type(key) == "string" then
            meter.bytes = meter.bytes + #key
            if meter.bytes > M.MAX_BYTES then active[source] = nil; return nil, "artifact values exceed bound" end
            strings[#strings + 1] = key
        elseif type(key) ~= "number" or key ~= math.floor(key) or key < 1 then
            active[source] = nil
            return nil, "artifact table key is not encodable"
        end
    end
    if #strings > 0 and #strings ~= total then
        active[source] = nil
        return nil, "artifact table mixes list and object keys"
    end
    local result: {[unknown]: unknown} = total == 0 and canonical.empty_like(source) or {}
    if #strings == 0 and total > 0 then
        for index = 1, total do
            if source[index] == nil then active[source] = nil; return nil, "artifact list is not dense" end
            local item, err = copy_value(source[index], depth + 1, active, meter)
            if err then active[source] = nil; return nil, err end
            result[index] = item
        end
    else
        for _, key in ipairs(strings) do
            local item, err = copy_value(source[key], depth + 1, active, meter)
            if err then active[source] = nil; return nil, err end
            result[key] = item
        end
    end
    active[source] = nil
    return result, nil
end

function M.decode_origin(raw: unknown): (Origin?, Refusal?)
    local value = bounds.object(raw)
    if not value then return nil, refuse("INVALID", "artifact origin must be an object") end
    local extra = bounds.fields(value, {"node", "component", "version", "maker"})
    if extra then return nil, refuse("INVALID", "artifact origin: " .. extra) end
    local node = bounds.id(value.node)
    local component = bounds.text(value.component, 160)
    local version = bounds.id(value.version)
    local raw_maker = value.maker == nil and "" or value.maker
    local maker = raw_maker == "" and "" or bounds.line(raw_maker, 160)
    if not node or not component or component == "" or not version or not maker then
        return nil, refuse("INVALID", "artifact origin fields are invalid")
    end
    return {node = node, component = component, version = version, maker = maker}, nil
end

local function normalize_entries(raw: unknown): ({Entry}?, string?)
    if type(raw) ~= "table" then return nil, "artifact entries must be a list" end
    local source = raw :: {[unknown]: unknown}
    local count = 0
    for key in pairs(source) do
        if type(key) ~= "number" or key ~= math.floor(key) or key < 1 then
            return nil, "artifact entries must be a dense list"
        end
        count = count + 1
    end
    if count == 0 or count > M.MAX_ENTRIES then return nil, "artifact entry count exceeds bound" end
    local copied: {Entry} = {}
    local seen: {[string]: boolean} = {}
    local meter: Meter = {bytes = 0, values = 0}
    for index = 1, count do
        if source[index] == nil then return nil, "artifact entries must be a dense list" end
        local raw_item, copy_err = copy_value(source[index], 1, {}, meter)
        if copy_err then return nil, "entries[" .. tostring(index) .. "]: " .. copy_err end
        local item = bounds.object(raw_item)
        if not item then return nil, "entries[" .. tostring(index) .. "] must be an object" end
        local extra = bounds.fields(item, {"id", "kind", "meta", "data"})
        if extra then return nil, "entries[" .. tostring(index) .. "]: " .. extra .. "; registry configuration belongs in data" end
        local data = bounds.object(item.data)
        if not data then return nil, "entries[" .. tostring(index) .. "] requires a registry data object" end
        local meta: Meta? = nil
        if item.meta ~= nil then
            meta = bounds.object(item.meta)
            if not meta then return nil, "entries[" .. tostring(index) .. "] metadata must be an object" end
        end
        local id = entry_id(item.id)
        local kind = entry_kind(item.kind)
        if not id or not kind then return nil, "entries[" .. tostring(index) .. "] has an invalid id or kind" end
        if seen[id] then return nil, "duplicate registry entry " .. id end
        seen[id] = true
        local normalized: {[string]: unknown} = {id = id, kind = kind, data = data}
        if meta ~= nil then normalized.meta = meta end
        copied[index] = normalized :: Entry
    end
    local hive_err = hive_operations.validate(copied)
    if hive_err then return nil, hive_err end
    table.sort(copied, function(left: Entry, right: Entry): boolean return left.id < right.id end)
    return copied, nil
end

local function encode_entries(raw: unknown): ({Entry}?, string?, string?)
    local copied, err = normalize_entries(raw)
    if not copied then return nil, nil, err end
    local encoded, enc_err = canonical.encode({schema_revision = M.SCHEMA, entries = copied}, M.MAX_BYTES)
    if not encoded or #encoded > M.MAX_BYTES then return nil, nil, enc_err or "artifact exceeds encoded bound" end
    return copied, encoded, nil
end

function M.title_of(items: {Entry}): string?
    for _, item in ipairs(items) do
        local meta = bounds.object(item.meta)
        local app = meta and meta.type == "bee.application" and bounds.object(meta.application) or nil
        local title = app and bounds.line(app.title, M.MAX_TITLE) or nil
        if title and title ~= "" then return title end
    end
    return nil
end

function M.application_problem(entry: Entry): string?
    local meta = bounds.object(entry.meta)
    if not meta or meta.type ~= "bee.application" then return nil end
    return descriptor.problem(meta.application)
end

function M.application_unplaced(entry: Entry): boolean
    local meta = bounds.object(entry.meta)
    local app = meta and meta.type == "bee.application" and bounds.object(meta.application) or nil
    if not app then return false end
    local menus = app.menus
    return type(menus) ~= "table" or (menus :: {[integer]: unknown})[1] == nil
end

local function reaching_shape(item: unknown): string
    if type(item) ~= "table" then return "value" end
    local source = item :: {[unknown]: unknown}
    if next(source) == nil then return "empty" end
    for key in pairs(source) do
        if type(key) == "number" then return "array" end
    end
    return "object"
end

function M.config_shapes(value: unknown): ({string}?, {string}?, {string}?, string?)
    local objects: {string}, lists: {string}, empty: {string} = {}, {}, {}
    if value ~= nil then
        if type(value) ~= "table" then return nil, nil, nil, "registry entry configuration is not an object" end
        for field, item in pairs(value :: {[unknown]: unknown}) do
            if type(field) ~= "string" then return nil, nil, nil, "registry entry configuration field is not a name" end
            local shape = reaching_shape(item)
            if shape == "object" then objects[#objects + 1] = field
            elseif shape == "array" then lists[#lists + 1] = field
            elseif shape == "empty" then empty[#empty + 1] = field end
        end
    end
    if #objects > M.MAX_CONFIG_FIELDS or #lists > M.MAX_CONFIG_FIELDS or #empty > M.MAX_CONFIG_FIELDS then
        return nil, nil, nil, "registry entry configuration exceeds its field bound"
    end
    table.sort(objects); table.sort(lists); table.sort(empty)
    return objects, lists, empty, nil
end

function M.digest(bytes: unknown): (string?, string?)
    if type(bytes) ~= "string" or #bytes == 0 or #bytes > M.MAX_BYTES then return nil, "artifact bytes exceed bound" end
    local measured, err = hash.sha256(bytes)
    if not measured then return nil, tostring(err) end
    return measured, nil
end

function M.empty_digest(): (string?, string?)
    local bytes, enc_err = canonical.encode({schema_revision = M.SCHEMA, entries = canonical.empty_like({})}, M.MAX_BYTES)
    if not bytes then return nil, tostring(enc_err or "measure empty artifact") end
    return M.digest(bytes)
end

function M.create(entries_raw: unknown, origin_raw: Origin?, title_raw: string?): (Artifact?, Refusal?)
    local copied, encoded, err = encode_entries(entries_raw)
    if not copied or not encoded then return nil, refuse("INVALID", err or "artifact entries are invalid") end
    local measured, dig_err = M.digest(encoded)
    if not measured then return nil, refuse("INVALID", dig_err or "measure artifact") end
    local origin: Origin = origin_raw or {node = "local", component = "local", version = "0.0.0", maker = ""}
    local valid_origin, origin_err = M.decode_origin(origin)
    if not valid_origin then return nil, origin_err end
    local title = bounds.line(title_raw or M.title_of(copied) or valid_origin.component, M.MAX_TITLE) or valid_origin.component
    return {digest = measured, bytes = encoded, title = title, origin = valid_origin}, nil
end

function M.decode(bytes_raw: unknown, expected_raw: unknown?, origin_raw: Origin?, title_raw: string?): (Artifact?, Refusal?)
    if type(bytes_raw) ~= "string" or #bytes_raw == 0 or #bytes_raw > M.MAX_BYTES then
        return nil, refuse("INVALID", "artifact bytes exceed bound")
    end
    local measured, dig_err = M.digest(bytes_raw)
    if not measured then return nil, refuse("INVALID", dig_err or "measure artifact") end
    if expected_raw ~= nil then
        local expected = bounds.digest_hex(expected_raw)
        if not expected then return nil, refuse("INVALID", "artifact digest is malformed") end
        if measured ~= expected then return nil, refuse("DIGEST_MISMATCH", "artifact digest does not match bytes") end
    end
    local decoded, dec_err = json.decode(bytes_raw)
    if dec_err or type(decoded) ~= "table" then return nil, refuse("INVALID", "artifact bytes are not a JSON object") end
    local envelope = bounds.object(decoded)
    if not envelope then return nil, refuse("INVALID", "artifact envelope has invalid keys") end
    local extra = bounds.fields(envelope, {"schema_revision", "entries"})
    if extra then return nil, refuse("INVALID", extra) end
    if envelope.schema_revision ~= M.SCHEMA then return nil, refuse("INVALID", "unsupported artifact schema") end
    local copied, canonical_bytes, err = encode_entries(envelope.entries)
    if not copied or not canonical_bytes then return nil, refuse("INVALID", err or "artifact entries are invalid") end
    if canonical_bytes ~= bytes_raw then return nil, refuse("INVALID", "artifact bytes are not canonical") end
    local origin: Origin = origin_raw or {node = "local", component = "local", version = "0.0.0", maker = ""}
    local valid_origin, origin_err = M.decode_origin(origin)
    if not valid_origin then return nil, origin_err end
    local title = bounds.line(title_raw or M.title_of(copied) or valid_origin.component, M.MAX_TITLE) or valid_origin.component
    return {digest = measured, bytes = bytes_raw, title = title, origin = valid_origin}, nil
end

function M.entries(art: Artifact): ({Entry}?, Refusal?)
    local verified, err = M.decode(art.bytes, art.digest, art.origin, art.title)
    if not verified then return nil, err end
    local decoded = assert(json.decode(verified.bytes)) :: {[string]: unknown}
    local copied, copy_err = normalize_entries(decoded.entries)
    if not copied then return nil, refuse("INVALID", copy_err or "artifact entries are invalid") end
    for _, item in ipairs(copied) do
        if item.meta == nil then item.meta = {} end
    end
    return copied, nil
end

function M.verify(art: Artifact): (boolean, Refusal?)
    local ok, err = M.decode(art.bytes, art.digest, art.origin, art.title)
    if not ok then return false, err end
    return true, nil
end

function M.save(art: Artifact): (string?, Refusal?)
    local ok, err = M.verify(art)
    if not ok then return nil, err end
    return store.save_artifact(art)
end

function M.load(digest_raw: string): (Artifact?, Refusal?)
    local stored, err = store.get_artifact(digest_raw)
    if not stored then return nil, err or refuse("NOT_FOUND", "artifact not found", digest_raw) end
    return M.decode(stored.bytes, stored.digest, stored.origin, stored.title)
end

return M

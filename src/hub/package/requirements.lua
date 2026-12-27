-- MIT. Reads declared Hub requirement holes without resolving, linking, or
-- mutating them. The caller supplies already-decoded configuration values.
local bounds = require("bounds")
local canonical = require("canonical")
local json = require("json")
local json_schema = require("json_schema")
local limits = require("limits")
local M = {}
M.MAX_PACKAGE_ENTRIES = limits.MAX_PACKAGE_ENTRIES
M.MAX_REQUIREMENTS = 128
M.MAX_PARAMETERS = 128
M.MAX_TARGETS = 128
M.MAX_TARGET_PATH_BYTES = 512
M.MAX_PARAMETER_BYTES = 16384
type Parameter = {name: string, value: unknown}
type Target = {entry: string, path: string}
type Requirement = {
    id: string,
    default: unknown?,
    has_default: boolean,
    targets: {Target},
    selected: unknown?,
    has_selected: boolean,
    schema: {[string]: unknown}?,
    description: string?,
    schema_default: boolean?,
}
type Result = {requirements: {Requirement}, missing: {string}}

function M.defaults(schema: {[string]: unknown}, value: unknown): unknown
    if value == nil then value = schema.default end
    local properties = bounds.object(schema.properties)
    if properties and (value == nil or bounds.object(value)) then
        local result: {[string]: unknown} = {}
        for name, item in pairs(bounds.object(value) or {}) do result[name] = item end
        for name, raw in pairs(properties) do
            local child = bounds.object(raw)
            if child then result[name] = M.defaults(child, result[name]) end
        end
        if next(result) ~= nil or value ~= nil then return result end
    end
    local items = bounds.object(schema.items)
    if items and type(value) == "table" then
        local result: {unknown} = {}
        for index, item in ipairs(value) do result[index] = M.defaults(items, item) end
        return result
    end
    return value
end

-- Capabilities are listed on the application's own declaration; a
-- requirement names configuration and dependency bindings only.
function M.capability_problem(id: unknown, meta: {[string]: unknown}?): string?
    if not meta or meta.capability == nil then return nil end
    return tostring(id) .. ": an ns.requirement has no meta.capability; list {capability, parameters, reason} in the application's meta.application.capabilities"
end

function M.validate(requirement: Requirement, value: unknown): string?
    local problem = json_schema.validate(requirement.schema or {}, value)
    return problem and requirement.id .. ": " .. problem or nil
end

local function qualified_name(value: unknown, label: string): (string?, string?)
    local name = bounds.id(value)
    if not name or not name:match("^[^:%s]+:[^:%s]+$") then return nil, label .. " must be a qualified identifier" end
    return name, nil
end

-- A dependency parameter addresses requirements the way the native linker
-- does: a canonical ns:name selects that exact requirement, and a bare name
-- selects every requirement of that name the dependency owns.
local function parameter_name(value: unknown, label: string): (string?, string?)
    local name = bounds.id(value)
    if not name or not (name:match("^[^:%s]+$") or name:match("^[^:%s]+:[^:%s]+$")) then
        return nil, label .. " must be a requirement name or a qualified identifier"
    end
    return name, nil
end

-- target_path reads the path language of the native linker: field names joined
-- by dots after an optional leading dot, and "+=" to append. A name is literal,
-- so there are no selectors. The linker keeps an empty name and trims Unicode
-- spaces, which no declared field needs; those paths are refused.
local function target_path(value: unknown): ({string}?, boolean, string?)
    local path = bounds.line(value, M.MAX_TARGET_PATH_BYTES)
    if not path then return nil, false, "path must be a bounded target path" end
    local body = path:match("^ *%.?(.-) *$") or ""
    local append = body:match("^(.-) *%+=$")
    local names: {string} = {}
    for name in ((append or body) .. "."):gmatch("([^.]*)%.") do
        if name == "" or name:find("[^!-~]") then return nil, false, "path is no list of field names" end
        names[#names + 1] = name
    end
    if names[1] ~= "meta" and names[1] ~= "data" then table.insert(names, 1, "data") end
    return names, append ~= nil, nil
end

function M.parameters(value: unknown): ({Parameter}?, string?)
    local raw, raw_error = bounds.dense_list(value, M.MAX_PARAMETERS, "parameters")
    if not raw then return nil, raw_error end
    local result: {Parameter} = {}
    local names: {[string]: boolean} = {}
    for index, item in ipairs(raw) do
        local parameter = bounds.object(item)
        if not parameter then return nil, "parameters[" .. tostring(index) .. "] must be an object" end
        local unexpected = bounds.fields(parameter, {"name", "value"})
        if unexpected then return nil, "parameters[" .. tostring(index) .. "]: " .. unexpected end
        local name, name_error = parameter_name(parameter.name, "parameters[" .. tostring(index) .. "].name")
        if not name then return nil, name_error end
        local supplied = parameter.value
        if supplied == nil then return nil, "parameters[" .. tostring(index) .. "].value is required" end
        local encoded, encode_error = canonical.encode(supplied)
        if not encoded or #encoded > M.MAX_PARAMETER_BYTES then
            return nil, encode_error or "parameter value exceeds its bound"
        end
        if names[name] then return nil, "parameters name " .. name .. " twice" end
        names[name] = true
        result[index] = {name = name, value = supplied}
    end
    return result, nil
end

local function decode_targets(value: unknown, label: string): ({Target}?, string?)
    local raw, raw_error = bounds.dense_list(value, M.MAX_TARGETS, label)
    if not raw then return nil, raw_error end
    if #raw == 0 then return nil, label .. " must not be empty" end
    local targets: {Target} = {}
    for index, item in ipairs(raw) do
        local target = bounds.object(item)
        if not target then return nil, label .. "[" .. tostring(index) .. "] must be an object" end
        local unexpected = bounds.fields(target, {"entry", "path"})
        if unexpected then return nil, label .. "[" .. tostring(index) .. "]: " .. unexpected end
        local entry = bounds.id(target.entry)
        if not entry then return nil, label .. "[" .. tostring(index) .. "].entry is not an identifier" end
        local names, _, path_error = target_path(target.path)
        if not names then return nil, label .. "[" .. tostring(index) .. "]." .. tostring(path_error) end
        targets[index] = {entry = entry, path = tostring(target.path)}
    end
    return targets, nil
end

function M.read(entries: unknown, parameters: {Parameter}): (Result?, string?)
    local raw_entries, entries_error = bounds.dense_list(entries, M.MAX_PACKAGE_ENTRIES, "package entries")
    if not raw_entries then return nil, entries_error end
    local requirements: {Requirement} = {}
    local by_id: {[string]: integer} = {}
    local by_name: {[string]: {integer}} = {}
    for index, item in ipairs(raw_entries) do
        local entry = bounds.object(item)
        if not entry then return nil, "package entry must be an object" end
        local entry_id = qualified_name(entry.id, "package entry id")
        if not entry_id or not bounds.id(entry.kind) then return nil, "invalid package entry identity" end
        if entry.kind == "ns.requirement" then
            local unexpected = bounds.fields(entry, {"id", "kind", "meta", "data"})
            if unexpected then return nil, "package entries[" .. tostring(index) .. "]: " .. unexpected end
            local id = entry_id
            if by_id[id] then return nil, "requirement id " .. id .. " twice" end
            local data = bounds.object(entry.data)
            if not data then return nil, "package entries[" .. tostring(index) .. "].data must be an object" end
            local data_unexpected = bounds.fields(data, {"default", "targets"})
            if data_unexpected then return nil, "package entries[" .. tostring(index) .. "].data: " .. data_unexpected end
            local targets, targets_error = decode_targets(data.targets, "package entries[" .. tostring(index) .. "].data.targets")
            if not targets then return nil, targets_error end
            if #requirements >= M.MAX_REQUIREMENTS then return nil, "package requirements exceeds " .. tostring(M.MAX_REQUIREMENTS) .. " items" end
            local meta = bounds.object(entry.meta) or {}
            local raw_schema = meta.schema or meta.json_schema
            if type(raw_schema) == "string" then
                local decoded, problem = json.decode(raw_schema)
                if problem then return nil, id .. ": invalid declared schema" end
                raw_schema = decoded
            end
            local schema = raw_schema == nil and {} or bounds.object(raw_schema)
            if not schema then return nil, id .. ": invalid declared schema" end
            local fallback = M.defaults(schema, data.default)
            local schema_default = canonical.encode(fallback) ~= canonical.encode(data.default)
            local has_default = fallback ~= nil
            if has_default then
                local encoded, encode_error = canonical.encode(fallback)
                if not encoded or #encoded > M.MAX_PARAMETER_BYTES then
                    return nil, encode_error or "requirement default exceeds its bound"
                end
            end
            local misplaced = M.capability_problem(id, meta)
            if misplaced then return nil, misplaced end
            local description = bounds.text(schema.description or meta.description or meta.comment, 4096)
            local requirement: Requirement = {id = id, default = fallback, has_default = has_default,
                targets = targets, has_selected = false, schema = schema, description = description, schema_default = schema_default}
            if has_default then
                local problem = M.validate(requirement, fallback)
                if problem then return nil, problem end
            end
            requirements[#requirements + 1] = requirement
            by_id[id] = #requirements
            local bare = id:match(":([^:]+)$")
            if bare then
                local owned = by_name[bare] or {}
                owned[#owned + 1] = #requirements
                by_name[bare] = owned
            end
        end
    end
    for _, parameter in ipairs(parameters) do
        local addressed = by_name[parameter.name]
        local exact = by_id[parameter.name]
        if exact then addressed = {exact} end
        if not addressed then return nil, "parameter names no requirement " .. parameter.name end
        for _, requirement_index in ipairs(addressed) do
            local requirement = requirements[requirement_index]
            local problem = M.validate(requirement, M.defaults(requirement.schema or {}, parameter.value))
            if problem then return nil, problem end
            requirement.selected = M.defaults(requirement.schema or {}, parameter.value)
            requirement.has_selected = true
        end
    end
    local missing: {string} = {}
    for _, requirement in ipairs(requirements) do
        if not requirement.has_selected and not requirement.has_default then missing[#missing + 1] = requirement.id end
    end
    return {requirements = requirements, missing = missing}, nil
end
type Entry = {id: string, kind: string, meta: {[string]: unknown}, data: unknown}

-- databases lists the requirements that name the database a package keeps its
-- data in: one that writes the target of a migration or the database of a
-- store. The host chooses that database.
function M.databases(entries: {Entry}, declared: {Requirement}): {string}
    local by_id: {[string]: Entry} = {}
    for _, entry in ipairs(entries) do by_id[entry.id] = entry end
    local found: {string} = {}
    for _, requirement in ipairs(declared) do
        local namespace = requirement.id:match("^[^:]+:") or ""
        for _, target in ipairs(requirement.targets) do
            local entry = by_id[target.entry:find(":", 1, true) and target.entry or namespace .. target.entry]
            local names = target_path(target.path)
            local field = names and table.concat(names, ".") or ""
            if entry and ((field == "meta.target_db" and entry.meta.type == "migration") or (field == "data.database" and entry.kind == "store.sql")) then
                found[#found + 1] = requirement.id
                break
            end
        end
    end
    return found
end

-- linked writes every requirement's value into the entries it targets, by the
-- native linker's path rules: a path outside meta addresses data and "+="
-- appends once. Untouched entries are returned as supplied; a target another
-- package holds stays unwritten. Requirements are written in the order of
-- their ids, as the linker does, so the last writer of a field is the same.
function M.linked(raw: unknown, selected: Result): ({Entry}?, string?)
    local supplied, supplied_error = bounds.dense_list(raw, M.MAX_PACKAGE_ENTRIES, "package entries")
    if not supplied then return nil, supplied_error end
    local entries: {Entry} = {}
    local position: {[string]: integer}, owned: {[string]: boolean}, assigned: {[string]: string} = {}, {}, {}
    for index, item in ipairs(supplied) do
        local entry = bounds.object(item)
        local id = entry and bounds.id(entry.id) or nil
        local kind = entry and bounds.id(entry.kind) or nil
        local meta = entry and bounds.object(entry.meta) or nil
        if not entry or not id or not kind or not meta then return nil, "invalid package entry" end
        entries[index], position[id] = {id = id, kind = kind, meta = meta, data = entry.data}, index
    end
    local function writable(id: string): ({[string]: unknown}?, string?)
        local index = position[id]
        if not owned[id] then
            local encoded = canonical.encode(entries[index])
            local copy = encoded and bounds.object((json.decode(encoded))) or nil
            if not copy then return nil, id .. ": entry is not encodable" end
            entries[index], owned[id] = copy :: Entry, true
        end
        return entries[index] :: {[string]: unknown}, nil
    end
    local ordered: {Requirement} = {}
    for _, requirement in ipairs(selected.requirements) do ordered[#ordered + 1] = requirement end
    table.sort(ordered, function(a: Requirement, b: Requirement): boolean return a.id < b.id end)
    for _, requirement in ipairs(ordered) do
        local value = requirement.default
        if requirement.has_selected then value = requirement.selected end
        if value ~= nil then
            local measured, unmeasured = canonical.encode(value)
            local namespace = requirement.id:match("^[^:]+:")
            if not measured or not namespace then return nil, requirement.id .. ": " .. (unmeasured or "requirement id is not qualified") end
            if position[requirement.id] and (requirement.has_selected or requirement.schema_default) then
                local declared, uncopied = writable(requirement.id)
                local data = declared and bounds.object(declared.data) or nil
                if not data then return nil, uncopied or requirement.id .. ": requirement data is no object" end
                data.default = value
            end
            for _, target in ipairs(requirement.targets) do
                local id = target.entry:find(":", 1, true) and target.entry or namespace .. target.entry
                local names, append, path_error = target_path(target.path)
                if not names then return nil, requirement.id .. ": " .. tostring(path_error) end
                if position[id] then
                    if #names < 2 then return nil, requirement.id .. " writes over a whole entry section: " .. target.path end
                    local parent, uncopied = writable(id)
                    if not parent then return nil, uncopied end
                    for index = 1, #names - 1 do
                        local child = parent[names[index]]
                        if child == nil then child = {}; parent[names[index]] = child end
                        local object = bounds.object(child)
                        if not object then return nil, requirement.id .. " writes into a value that is no object: " .. target.path end
                        parent = object
                    end
                    local field = names[#names]
                    if append then
                        local list = bounds.array(parent[field] == nil and {} or parent[field], M.MAX_PACKAGE_ENTRIES)
                        if not list then return nil, requirement.id .. " appends to a value that is no list: " .. target.path end
                        local present = false
                        for _, item in ipairs(list) do present = present or canonical.encode(item) == measured end
                        if not present then list[#list + 1] = value end
                        parent[field] = list
                    else
                        local address = id .. " " .. table.concat(names, ".")
                        if assigned[address] and assigned[address] ~= measured then return nil, "conflicting requirements write " .. address end
                        assigned[address], parent[field] = measured, value
                    end
                end
            end
        end
    end
    return entries, nil
end

return M

-- MIT. The service transitions of one Hub operation, recorded in its receipt:
-- which services the change installs, updates or removes and how each measures.
-- Admission decides what a package may contain; this module only orders it.
local bounds = require("bounds")
local canonical = require("canonical")
local hash = require("hash")
local operations = require("operations")
local M = {}
type Entry = {id: string, kind: string, meta: {[string]: unknown}, data: unknown, owner: string}
type Change = {component: string, change: string}
-- before and candidate measure a service's registration with the process it
-- runs; the side a service is absent from is empty. starts says the approved
-- definition starts by itself.
type Service = {id: string, change: string, before: string, candidate: string, starts: boolean}
-- resume names the services that ran before Hub stopped them.
type Work = {version: integer, phase: string, services: {Service}, resume: {string}}
type CodeVisit = {entries: {[string]: boolean}, count: integer}
-- State is what the supervisor answers for one service; last_update is when
-- its status last changed.
type State = {status: string, desired: string, details: string?, last_update: integer}
-- stopped says a service runs no more.
function M.stopped(state: State): boolean
    return state.status == "stopped" or state.status == "exited" or state.status == "unknown"
end
-- started says a service came up since asked_at, its last change when it was
-- asked to start: it runs, or finished its work without an error. The
-- supervisor takes the request before the service changes, so an earlier
-- finish still shows until it does.
function M.started(state: State, asked_at: integer?): boolean
    if state.desired ~= "running" then return false end
    return state.status == "running" or (state.status == "exited" and state.details == nil and state.last_update ~= asked_at)
end
local function measured(raw: unknown): string?
    if type(raw) == "string" and #raw == 64 and raw:match("^[0-9a-f]+$") then return raw end
    return nil
end
local function encoded_entry(entry: Entry): (string?, string?)
    return canonical.encode({id = entry.id, kind = entry.kind, meta = entry.meta, data = entry.data}, 1048576)
end
function M.entries(raw: unknown): ({Entry}?, string?)
    local value = bounds.object(raw)
    local entries = value and bounds.array(value.entries, 32768)
    if not entries then return nil, "invalid lifecycle registry entries" end
    local result: {Entry} = {}
    local seen: {[string]: boolean} = {}
    for _, item in ipairs(entries) do
        local entry = bounds.object(item)
        local id, kind = entry and bounds.id(entry.id), entry and bounds.id(entry.kind)
        local owned = entry and bounds.object(entry.registry)
        local owner = owned and bounds.line(owned.owner, 160) or ""
        if not entry or not id or not kind or not owner or seen[id] then return nil, "invalid lifecycle entry" end
        result[#result + 1] = {id = id, kind = kind, meta = bounds.object(entry.meta) or {}, data = entry.data, owner = owner}
        seen[id] = true
    end
    return result, nil
end
function M.decode(raw: unknown): Work?
    local value = bounds.object(raw)
    if not value or bounds.fields(value, {"version", "phase", "services", "resume"}) or value.version ~= 1 then return nil end
    local phase = bounds.member(value.phase, {"prepared", "quiesced", "published", "ready"})
    local entries = bounds.dense_list(value.services, 128, "lifecycle services")
    local resume = bounds.ids(value.resume == nil and {} or value.resume, true)
    if not phase or not entries or not resume then return nil end
    local services: {Service} = {}
    local seen: {[string]: boolean} = {}
    for _, raw_entry in ipairs(entries) do
        local entry = bounds.object(raw_entry)
        if not entry or bounds.fields(entry, {"id", "change", "before", "candidate", "starts"}) then return nil end
        local id, change = bounds.id(entry.id), bounds.member(entry.change, {"install", "update", "remove"})
        local before, candidate, starts = entry.before, entry.candidate, entry.starts
        if not id or not change or seen[id] or type(before) ~= "string" or type(candidate) ~= "string" or type(starts) ~= "boolean" then return nil end
        if (change == "install") ~= (before == "") or (change == "remove") ~= (candidate == "") then return nil end
        if (before ~= "" and not measured(before)) or (candidate ~= "" and not measured(candidate)) then return nil end
        services[#services + 1] = {id = id, change = change, before = before, candidate = candidate, starts = starts}
        seen[id] = true
    end
    return {version = 1, phase = phase, services = services, resume = resume}
end
function M.withdrawn(raw: unknown): {[string]: boolean}
    local state = bounds.object(raw)
    local entries = state and bounds.array(state.entries, 32768)
    if not entries then error("component removal fence is unavailable") end
    local removed: {[string]: boolean} = {}
    for _, raw_entry in ipairs(entries) do
        local entry = bounds.object(raw_entry)
        local receipt, receipt_error = operations.record(entry)
        if receipt_error then error(receipt_error) end
        local modules = receipt and bounds.array(receipt.expected_modules, 512)
        if receipt and modules and receipt.action == "uninstall" and receipt.state ~= "complete" and receipt.state ~= "failed" then
            for _, raw_module in ipairs(modules) do
                local module = bounds.object(raw_module)
                local owner = module and bounds.line(module.component, 160)
                if owner and module and module.change == "remove" then removed[owner] = true end
            end
        end
    end
    local result: {[string]: boolean} = {}
    for _, raw_entry in ipairs(entries) do
        local entry = bounds.object(raw_entry)
        local id = entry and bounds.id(entry.id)
        local owned = entry and bounds.object(entry.registry)
        local owner = owned and bounds.line(owned.owner, 160)
        if id and owner and removed[owner] then result[id] = true end
    end
    return result
end
local function retained_code_unchanged(id: string, before: {[string]: Entry}, after: {[string]: Entry},
    visited: CodeVisit): (boolean?, string?)
    if visited.entries[id] then return true, nil end
    if visited.count >= 1024 then return nil, "service code dependency capacity exceeded" end
    local old, candidate = before[id], after[id]
    if not old or not candidate then return false, nil end
    local old_bytes, old_error = encoded_entry(old)
    if not old_bytes then return nil, old_error end
    local new_bytes, new_error = encoded_entry(candidate)
    if not new_bytes then return nil, new_error end
    if old_bytes ~= new_bytes then return false, nil end
    visited.entries[id] = true
    visited.count = visited.count + 1
    local data = bounds.object(old.data)
    if not data then return nil, "service code definition is malformed: " .. id end
    if data.imports == nil then return true, nil end
    local imports = bounds.object(data.imports)
    if not imports then return nil, "service code imports are malformed: " .. id end
    for _, raw in pairs(imports) do
        local target = bounds.id(raw)
        if not target then return nil, "service code import is invalid: " .. id end
        local old_import, new_import = before[target], after[target]
        if not old_import or not new_import then return false, nil end
        if old_import.kind == "library.lua" or new_import.kind == "library.lua" then
            local unchanged, problem = retained_code_unchanged(target, before, after, visited)
            if unchanged ~= true then return unchanged, problem end
        end
    end
    return true, nil
end
-- named reads a reference a service makes: a bare name is an entry of the
-- service's own namespace.
local function named(service: string, raw: unknown): string?
    local name = bounds.id(raw)
    if not name or name:find(":", 1, true) then return name end
    return (service:match("^(.*):") or "") .. ":" .. name
end
local function process_of(entry: Entry): string?
    return named(entry.id, (bounds.object(entry.data) or {}).process)
end
local function lifecycle_of(entry: Entry): {[string]: unknown}
    return bounds.object((bounds.object(entry.data) or {}).lifecycle) or {}
end
local KINDS = {["process.service"] = true, ["process.host"] = true, ["http.service"] = true} :: {[string]: boolean}
function M.index(entries: {Entry}): {[string]: Entry}
    local by_id: {[string]: Entry} = {}
    for _, entry in ipairs(entries) do by_id[entry.id] = entry end
    return by_id
end
-- measure is the digest of a service's registration and of the process it
-- runs, empty when the entries hold no such service.
function M.measure(by_id: {[string]: Entry}, id: string): (string?, string?)
    local entry = by_id[id]
    if not entry then return "", nil end
    local registration, problem = encoded_entry(entry)
    if not registration then return nil, problem end
    local source = by_id[process_of(entry) or ""]
    if not source then return hash.sha256(registration), nil end
    local code, code_problem = encoded_entry(source)
    if not code then return nil, code_problem end
    return hash.sha256(registration .. "\n" .. source.owner .. "\n" .. code), nil
end
-- unchanged reports whether an update leaves a service as it runs: the same
-- registration over the same retained code.
local function unchanged(old: Entry, new: Entry, before: {[string]: Entry}, after: {[string]: Entry}): (boolean?, string?)
    local old_bytes, old_problem = encoded_entry(old)
    if not old_bytes then return nil, old_problem end
    local new_bytes, new_problem = encoded_entry(new)
    if not new_bytes then return nil, new_problem end
    if old_bytes ~= new_bytes then return false, nil end
    local source = process_of(new)
    if not source then return true, nil end
    return retained_code_unchanged(source, before, after, {entries = {}, count = 0})
end
-- dangling names what an installed service would lose: the process it runs or
-- a service it requires.
local function dangling(entry: Entry, before: {[string]: Entry}, after: {[string]: Entry}): string?
    local source = process_of(entry)
    if source and before[source] and not after[source] then return "service " .. entry.id .. " runs " .. source .. ", which this change removes" end
    local lifecycle = lifecycle_of(entry)
    for _, field in ipairs({"requires", "depends_on"}) do
        for _, raw in ipairs(bounds.array(lifecycle[field] or {}, 128) or {}) do
            local required = named(entry.id, raw)
            if required and not after[required] and (before[required] or not before[entry.id]) then
                return "service " .. entry.id .. " requires " .. required .. ", which is not installed with it"
            end
        end
    end
    return nil
end
-- capture reads the transitions a change of components makes from the entries
-- before it and the complete entries after it.
function M.capture(entries: {Entry}, changes: {Change}, candidates: {Entry}): (Work?, string?)
    local changed: {[string]: boolean} = {}
    for _, item in ipairs(changes) do if item.change ~= "keep" then changed[item.component] = true end end
    local before, after = M.index(entries), M.index(candidates)
    local services: {Service} = {}
    local seen: {[string]: boolean} = {}
    local function select(entry: Entry): string?
        if not KINDS[entry.kind] or seen[entry.id] then return nil end
        seen[entry.id] = true
        local old, new = before[entry.id], after[entry.id]
        local lost = new and dangling(new, before, after)
        if lost then return lost end
        local source = process_of(entry)
        local owner = source and (before[source] or after[source] or entry).owner or entry.owner
        if not changed[owner] and not changed[entry.owner] then return nil end
        if old and new then
            local same, problem = unchanged(old, new, before, after)
            if same == nil then return problem or ("cannot compare service " .. entry.id) end
            if same then return nil end
        end
        if #services >= 128 then return "component services exceed lifecycle bound" end
        local previous, previous_problem = M.measure(before, entry.id)
        if not previous then return previous_problem end
        local candidate, candidate_problem = M.measure(after, entry.id)
        if not candidate then return candidate_problem end
        services[#services + 1] = {id = entry.id, change = not old and "install" or not new and "remove" or "update",
            before = previous, candidate = candidate, starts = new ~= nil and lifecycle_of(new).auto_start == true}
        return nil
    end
    for _, list in ipairs({entries, candidates}) do
        for _, entry in ipairs(list) do
            local problem = select(entry)
            if problem then return nil, problem end
        end
    end
    table.sort(services, function(a: Service, b: Service): boolean return a.id < b.id end)
    return {version = 1, phase = "prepared", services = services, resume = {}}, nil
end
return M

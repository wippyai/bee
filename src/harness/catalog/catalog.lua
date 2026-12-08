-- MIT. The harness catalog: one immutable registry snapshot, every driver
-- binding with its profiles and methods read from that same snapshot,
-- classified as compatible or not, and marked activated only when the
-- host's activation entry in the same snapshot names it. Discovery proves
-- neither activation nor launch permission.
local classify_types = require("classify_types")
local registry = require("registry")
local bounds = require("bounds")
local classify = require("classify")
local resolver = require("resolver")
local observers = require("observers")
local M = {}
M.ACTIVATION_ENTRY = "bee.harness.launch:harness_activation"
M.BINDING_TYPE = resolver.BINDING_TYPE
M.MAX_BINDINGS = 64
type Entry = {[string]: unknown}
type Snapshot = {generation: integer, complete: boolean, bindings: {classify_types.Binding}, diagnostics: {string}}
type Pinned = registry.Snapshot
local function generation(pinned: Pinned): (integer?, string?)
    local version = pinned:version()
    if not version then return nil, "read snapshot version" end
    local number: unknown = version:id()
    if type(number) ~= "number" then return nil, "registry version is not numeric" end
    return math.floor(number), nil
end
local function entry(pinned: Pinned, id: string): Entry?
    local found, err = pinned:get(id)
    if err or not found then return nil end
    return bounds.object(found)
end
-- The host's activation declaration. A missing declaration activates nothing;
-- a malformed one is visible in diagnostics and likewise activates nothing.
local function active_bindings(pinned: Pinned, diagnostics: {string}): {[string]: boolean}
    local active, decode_error = resolver.active(pinned)
    if not active then
        diagnostics[#diagnostics + 1] = tostring(decode_error)
        return {}
    end
    return active
end
-- The permission adapters the declaration's profiles pin, read from the
-- same pinned snapshot so a profile cannot enable an unmeasured adapter.
local function adapter_entries(pinned: Pinned, declaration: Entry?): {[string]: Entry?}
    local adapters: {[string]: Entry?} = {}
    if not declaration then return adapters end
    local data = bounds.object(declaration.data) or {}
    local driver = bounds.object(data.driver) or {}
    local profiles = driver.profiles
    if type(profiles) ~= "table" then return adapters end
    for _, raw in ipairs(profiles) do
        local item = bounds.object(raw) or {}
        local exchange = bounds.object(item.permission_exchange) or {}
        local adapter_ref = bounds.id(exchange.adapter_ref)
        if adapter_ref and adapters[adapter_ref] == nil then adapters[adapter_ref] = entry(pinned, adapter_ref) end
    end
    return adapters
end
local function method_targets(pinned: Pinned, candidate: Entry): {[string]: Entry?}
    local methods: {[string]: Entry?} = {}
    local data = bounds.object(candidate.data) or {}
    local contracts: unknown = data.contracts
    if type(contracts) ~= "table" then return methods end
    for _, item in ipairs(contracts) do
        local declared = bounds.object(item)
        if declared then
            local mapping = bounds.object(declared.methods) or {}
            for _, target in pairs(mapping) do
                local target_id = bounds.id(target)
                if target_id then methods[target_id] = entry(pinned, target_id) end
            end
        end
    end
    return methods
end
-- Reads the catalog from one pinned registry snapshot. A limit below the
-- number of bindings leaves the catalog incomplete: an unseen binding could
-- share a driver_id with a visible one, so uniqueness is not certified.
type BindingSortKey = {binding_id: string}
local function binding_order(left: BindingSortKey, right: BindingSortKey): boolean
    return left.binding_id < right.binding_id
end

-- Launch readers classify the selected driver and its competitors; the global
-- count still detects truncation before certifying uniqueness.
local function read_pinned(pinned: Pinned, limit: integer?, selected_binding: string?): (Snapshot?, string?)
    local current, generation_error = generation(pinned)
    if not current then return nil, generation_error end
    local cap = limit or M.MAX_BINDINGS
    local snapshot: Snapshot = {generation = current, complete = true, bindings = {}, diagnostics = {}}
    local active = active_bindings(pinned, snapshot.diagnostics)
    local found, find_error = resolver.drivers(pinned)
    if not found then return nil, find_error end
    local selected = selected_binding and resolver.binding(pinned, selected_binding)
    local selected_meta = selected and bounds.object(selected.meta)
    local selected_driver = selected_meta and bounds.id(selected_meta.driver_id)
    local count = 0
    for _, raw in ipairs(found) do
        local candidate = bounds.object(raw)
        if candidate and candidate.kind == "contract.binding" then
            local meta = bounds.object(candidate.meta)
            if meta and meta.type == M.BINDING_TYPE then
                count = count + 1
                if count > cap then
                    snapshot.complete = false
                    snapshot.diagnostics[#snapshot.diagnostics + 1] = "more than " .. tostring(cap) .. " driver bindings; the catalog is incomplete"
                    break
                end
                local binding_id = bounds.id(candidate.id) or ""
                if not selected_binding or binding_id == selected_binding or (selected_driver and bounds.id(meta.driver_id) == selected_driver) then
                    local declaration = resolver.declaration(pinned, candidate)
                    local measurements = declaration and observers.collect(pinned, binding_id, bounds.object(declaration.data) or {}) or nil
                    snapshot.bindings[#snapshot.bindings + 1] = classify.binding({binding = candidate, declaration = declaration,
                        methods = method_targets(pinned, candidate), adapters = adapter_entries(pinned, declaration), observers = measurements, activated = active[binding_id] == true})
                end
            end
        end
    end
    table.sort(snapshot.bindings, binding_order)
    classify.disambiguate(snapshot.bindings)
    return snapshot, nil
end
-- A pinned registry is immutable, so one read per selection and limit serves
-- every caller of that pin; the entry lives as long as the pin.
local reads: {[Pinned]: {[string]: Snapshot}} = setmetatable({}, {__mode = "k"})
function M.read(pinned: Pinned, limit: integer?, selected_binding: string?): (Snapshot?, string?)
    local key = tostring(limit) .. "\n" .. (selected_binding or "")
    local pinned_reads = reads[pinned]
    if pinned_reads and pinned_reads[key] then return pinned_reads[key], nil end
    local snapshot, read_error = read_pinned(pinned, limit, selected_binding)
    if not snapshot then return nil, read_error end
    if not pinned_reads then
        pinned_reads = {}
        reads[pinned] = pinned_reads
    end
    pinned_reads[key] = snapshot
    return snapshot, nil
end
-- Pins the current registry and reads it.
function M.snapshot(): (Snapshot?, string?)
    local pinned, pin_error = registry.snapshot()
    if pin_error or not pinned then return nil, "pin the registry" end
    return M.read(pinned, nil)
end
-- pin: the immutable registry a caller reads everything from, so a plan
-- measures its policy, adapter and acceptance at one generation.
function M.pin(): (Pinned?, string?)
    local pinned, pin_error = registry.snapshot()
    if pin_error or not pinned then return nil, "pin the registry" end
    return pinned, nil
end
function M.entry(pinned: Pinned, id: string): Entry?
    return entry(pinned, id)
end
-- binding: the driver binding a reference names, declared or implied by a
-- descriptor that is its own driver.
function M.binding(pinned: Pinned, id: string): Entry?
    local found = resolver.binding(pinned, id)
    return found
end
-- Compatible and activated bindings only: what a launch may resolve. An
-- incomplete catalog resolves nothing.
function M.usable(snapshot: Snapshot): ({classify_types.Binding}?, string?)
    if not snapshot.complete then return nil, "the catalog is incomplete; uniqueness is not certified" end
    local result: {classify_types.Binding} = {}
    for _, item in ipairs(snapshot.bindings) do
        if item.state == "compatible" and item.activated then result[#result + 1] = item end
    end
    return result, nil
end
return M

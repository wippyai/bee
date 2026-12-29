-- MIT. The harness catalog: one registry snapshot with every driver binding,
-- classified and activated only when the host's activation entry names it.
-- Discovery proves neither activation nor permission.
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
-- A missing or malformed declaration activates nothing; malformed is diagnosed.
local function active_bindings(pinned: Pinned, diagnostics: {string}): {[string]: boolean}
    local active, decode_error = resolver.active(pinned)
    if not active then
        diagnostics[#diagnostics + 1] = tostring(decode_error)
        return {}
    end
    return active
end
-- Adapters come from the same snapshot.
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
-- A limit below the binding count leaves the catalog incomplete: uniqueness of
-- driver_id is uncertified.
type BindingSortKey = {binding_id: string}
local function binding_order(left: BindingSortKey, right: BindingSortKey): boolean
    return left.binding_id < right.binding_id
end

-- Readers classify the selected driver and competitors; the global count detects truncation.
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
-- Only the latest pin's read is cached, since Lua tables hold keys strongly.
local read_pin: Pinned? = nil
local reads: {[string]: Snapshot} = {}
function M.read(pinned: Pinned, limit: integer?, selected_binding: string?): (Snapshot?, string?)
    local key = tostring(limit) .. "\n" .. (selected_binding or "")
    if read_pin ~= pinned then
        reads = {}
        read_pin = pinned
    end
    if reads[key] then return reads[key], nil end
    local snapshot, read_error = read_pinned(pinned, limit, selected_binding)
    if not snapshot then return nil, read_error end
    reads[key] = snapshot
    return snapshot, nil
end
function M.snapshot(): (Snapshot?, string?)
    local pinned, pin_error = registry.snapshot()
    if pin_error or not pinned then return nil, "pin the registry" end
    return M.read(pinned, nil)
end
-- Plan reads policy, adapter and acceptance from one generation.
function M.pin(): (Pinned?, string?)
    local pinned, pin_error = registry.snapshot()
    if pin_error or not pinned then return nil, "pin the registry" end
    return pinned, nil
end
function M.entry(pinned: Pinned, id: string): Entry?
    return entry(pinned, id)
end
-- The named binding, declared or implied by a self-driving descriptor.
function M.binding(pinned: Pinned, id: string): Entry?
    local found = resolver.binding(pinned, id)
    return found
end
-- An incomplete catalog resolves nothing.
function M.usable(snapshot: Snapshot): ({classify_types.Binding}?, string?)
    if not snapshot.complete then return nil, "the catalog is incomplete; uniqueness is not certified" end
    local result: {classify_types.Binding} = {}
    for _, item in ipairs(snapshot.bindings) do
        if item.state == "compatible" and item.activated then result[#result + 1] = item end
    end
    return result, nil
end
return M

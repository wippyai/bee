-- MIT. Typed views of fixture lists a suite asserts over: each helper fails
-- the case when the value is not the list it expects.
local bounds = require("bounds")
local registry = require("registry")
local sql = require("sql")
local M = {}
function M.items(raw: unknown): {unknown}
    if type(raw) ~= "table" then error("fixture list must be a table") end
    return assert(bounds.array(raw, #raw))
end
function M.objects(raw: unknown, maximum: integer?): {{[string]: unknown}}
    if type(raw) ~= "table" then error("fixture list must be a table") end
    local rows = assert(bounds.array(raw, maximum or #raw))
    local objects: {{[string]: unknown}} = {}
    for index, row in ipairs(rows) do objects[index] = assert(bounds.object(row)) end
    return objects
end
function M.strings(raw: unknown, maximum: integer?): {string}
    if type(raw) ~= "table" then error("fixture list must be a table") end
    local rows = assert(bounds.array(raw, maximum or #raw))
    local strings: {string} = {}
    for index, row in ipairs(rows) do
        if type(row) ~= "string" then error("fixture list item must be text") end
        strings[index] = row
    end
    return strings
end
type GovSlot = {workspace: string, slot: string}
type GovDatabase = {workspace: string, slot: string, name: string}
type GovSnapshot = {
    installs: {[string]: boolean},
    databases: {[string]: boolean},
    locks: {[string]: boolean},
}

local function table_exists(db: sql.DB, name: string): boolean
    local present = assert(db:query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?", {name}))
    return #present > 0
end

local function governed_owner(ws: string, slot: string): string
    if slot:sub(1, 4) == "hub:" then
        return "bee.packages:" .. ws .. "." .. slot:sub(5):gsub("/", ".")
    elseif slot:sub(1, 7) == "driver." then
        return "bee.gov.drivers:" .. ws .. "." .. slot:sub(8)
    end
    return "bee.gov.apps:" .. ws .. "." .. slot
end

local function slot_key(ws: string, slot: string): string
    return ws .. "\0" .. slot
end

local function database_key(ws: string, slot: string, name: string): string
    return ws .. "\0" .. slot .. "\0" .. name
end

local function snapshot_gov(): GovSnapshot
    local snap: GovSnapshot = {installs = {}, databases = {}, locks = {}}
    local db = assert(sql.get("bee:db"))
    if table_exists(db, "gov_install") then
        for _, row in ipairs(assert(db:query("SELECT workspace, slot FROM gov_install"))) do
            local ws, slot = bounds.id(row.workspace), bounds.id(row.slot)
            if ws and slot then snap.installs[slot_key(ws, slot)] = true end
        end
    end
    if table_exists(db, "gov_database") then
        for _, row in ipairs(assert(db:query("SELECT workspace, slot, name FROM gov_database"))) do
            local ws, slot, name = bounds.id(row.workspace), bounds.id(row.slot), bounds.id(row.name)
            if ws and slot and name then snap.databases[database_key(ws, slot, name)] = true end
        end
    end
    if table_exists(db, "gov_slot_lock") then
        for _, row in ipairs(assert(db:query("SELECT workspace, slot FROM gov_slot_lock"))) do
            local ws, slot = bounds.id(row.workspace), bounds.id(row.slot)
            if ws and slot then snap.locks[slot_key(ws, slot)] = true end
        end
    end
    db:release()
    return snap
end

local function cleanup_gov_rows(before: GovSnapshot)
    local db = assert(sql.get("bee:db"))
    local installs: {GovSlot} = {}
    local databases: {GovDatabase} = {}
    local locks: {GovSlot} = {}
    if table_exists(db, "gov_install") then
        for _, row in ipairs(assert(db:query("SELECT workspace, slot FROM gov_install"))) do
            local ws, slot = bounds.id(row.workspace), bounds.id(row.slot)
            if ws and slot and not before.installs[slot_key(ws, slot)] then
                installs[#installs + 1] = {workspace = ws, slot = slot}
            end
        end
    end
    if table_exists(db, "gov_database") then
        for _, row in ipairs(assert(db:query("SELECT workspace, slot, name FROM gov_database"))) do
            local ws, slot, name = bounds.id(row.workspace), bounds.id(row.slot), bounds.id(row.name)
            if ws and slot and name and not before.databases[database_key(ws, slot, name)] then
                databases[#databases + 1] = {workspace = ws, slot = slot, name = name}
            end
        end
    end
    if table_exists(db, "gov_slot_lock") then
        for _, row in ipairs(assert(db:query("SELECT workspace, slot FROM gov_slot_lock"))) do
            local ws, slot = bounds.id(row.workspace), bounds.id(row.slot)
            if ws and slot and not before.locks[slot_key(ws, slot)] then
                locks[#locks + 1] = {workspace = ws, slot = slot}
            end
        end
    end
    if #installs > 0 or #databases > 0 or #locks > 0 then
        local tx = assert(db:begin())
        for _, row in ipairs(installs) do
            assert(tx:execute("DELETE FROM gov_install WHERE workspace = ? AND slot = ?", {row.workspace, row.slot}))
        end
        for _, row in ipairs(databases) do
            assert(tx:execute("DELETE FROM gov_database WHERE workspace = ? AND slot = ? AND name = ?", {row.workspace, row.slot, row.name}))
            assert(tx:execute("DELETE FROM gov_applied_migration WHERE workspace = ? AND slot = ?", {row.workspace, row.slot}))
        end
        for _, row in ipairs(locks) do
            assert(tx:execute("DELETE FROM gov_slot_lock WHERE workspace = ? AND slot = ?", {row.workspace, row.slot}))
        end
        assert(tx:commit())
    end
    db:release()
end

function M.gov_cleanup(): () -> ()
    local before = snapshot_gov()
    return function()
        cleanup_gov_rows(before)
    end
end

function M.registry_cleanup(governed: boolean?): () -> ()
    local before: {[string]: boolean} = {}
    for _, entry in ipairs(assert(registry.snapshot():state()).entries) do before[entry.id] = true end
    local before_gov = governed and snapshot_gov() or nil
    return function()
        local owners: {[string]: boolean} = {}
        local state = assert(registry.snapshot():state())
        for _, entry in ipairs(state.entries) do
            local data = bounds.object(entry.data)
            local owner = data and data.overlay_owner
            if type(owner) == "string" then owners[owner] = true end
        end
        if governed then
            local db = assert(sql.get("bee:db"))
            for _, table_name in ipairs({"gov_install", "gov_database"}) do
                if table_exists(db, table_name) then
                    for _, row in ipairs(assert(db:query("SELECT workspace, slot FROM " .. table_name))) do
                        local ws, slot = bounds.id(row.workspace), bounds.id(row.slot)
                        if ws and slot then
                            local owner = governed_owner(ws, slot)
                            owners[owner] = true
                            owners[owner .. ".migrations"] = true
                        end
                    end
                end
            end
            db:release()
        end
        for owner in pairs(owners) do
            local overlay = assert(registry.overlay(owner))
            local changes = overlay:changes()
            local changed = false
            for _, entry in ipairs(assert(overlay:entries())) do
                if not before[entry.id] then changes:delete(entry.id); changed = true end
            end
            if changed then assert(changes:apply()) end
        end
        local durable: {string} = {}
        for _, entry in ipairs(assert(registry.snapshot():state()).entries) do
            if not before[entry.id] then durable[#durable + 1] = entry.id end
        end
        if #durable > 0 then
            local changes = registry.snapshot():changes()
            for _, id in ipairs(durable) do changes:delete(id) end
            assert(changes:apply())
        end
        if before_gov then cleanup_gov_rows(before_gov) end
    end
end
type RegistryInput = {id: string, kind: string, meta: {[string]: unknown}, data: unknown, dependency_root: boolean}
function M.registry_input(value: {[string]: unknown}): RegistryInput
    local id, kind, meta, dependency_root = value.id, value.kind, value.meta, value.dependency_root
    assert(type(id) == "string" and type(kind) == "string", "fixture registry entry identity")
    local metadata: {[string]: unknown} = {}
    if meta ~= nil then
        assert(type(meta) == "table", "fixture registry metadata")
        for key, item in pairs(meta) do metadata[key] = item end
    end
    assert(dependency_root == nil or type(dependency_root) == "boolean", "fixture registry dependency root")
    return {id = id, kind = kind, meta = metadata, data = value.data, dependency_root = dependency_root == true}
end

function M.contains(list: {string}, wanted: string): boolean
    for _, item in ipairs(list) do
        if item == wanted then return true end
    end
    return false
end
function M.count(list: {string}, wanted: string): integer
    local total = 0
    for _, item in ipairs(list) do
        if item == wanted then total = total + 1 end
    end
    return total
end
-- at reads the value a dotted path names in an untyped reply.
function M.at(value: unknown, path: string): unknown
    local found: unknown = value
    for name in path:gmatch("[^.]+") do found = type(found) == "table" and found[name] or nil end
    return found
end
return M

-- SPDX-License-Identifier: MIT
-- Protected kernel manifest (host trust map and bee.kernel declarations).
local bounds = require("bounds")

local M = {}

M.PROTECTED_KERNEL_ID = "bee.gov:protected_kernel"
M.PROTECTED_KERNEL_TYPE = "bee.protected_kernel"
M.KERNEL_DECLARATION = "bee.kernel"

type Object = {[string]: unknown}
type ProtectedManifest = {revision: integer, super_edit: {string}, entries: {string}}

local function namespace_of(id: string): string
    return id:match("^([^:]+):") or ""
end

local function parent_ns(ns: string): string?
    return ns:match("^(.+)%.[^.]+$")
end

local function kernel_names(raw: unknown): {string}?
    local list = bounds.dense_list(raw, 16384, "protected kernel names")
    if not list or #list == 0 then return nil end
    local res: {string} = {}
    local seen: {[string]: boolean} = {}
    for _, v in ipairs(list) do
        if type(v) ~= "string" or #v > 160 or not v:match("^[a-z][a-z0-9.]*:[A-Za-z0-9_.-]+$")
            or v:find("..", 1, true) or seen[v] then return nil end
        seen[v] = true
        res[#res + 1] = v
    end
    table.sort(res)
    return res
end

function M.decode(raw: unknown): (ProtectedManifest?, string?)
    local data = bounds.object(raw)
    if not data or bounds.fields(data, {"revision", "super_edit", "entries"}) then
        return nil, "protected kernel manifest is malformed"
    end
    local rev = bounds.integer(data.revision)
    local entries = kernel_names(data.entries)
    local se: {string} = {}
    if data.super_edit ~= nil and not (type(data.super_edit) == "table" and next(data.super_edit :: Object) == nil) then
        local parsed = kernel_names(data.super_edit)
        if not parsed then return nil, "protected kernel manifest is malformed" end
        se = parsed
    end
    if not rev or rev < 1 or not entries then return nil, "protected kernel manifest is malformed" end
    local protects_self = false
    for _, id in ipairs(entries) do if id == M.PROTECTED_KERNEL_ID then protects_self = true end end
    if not protects_self then return nil, "protected kernel manifest does not protect itself" end
    return {revision = rev, super_edit = se, entries = entries}, nil
end

function M.build(raw_entries: unknown): (ProtectedManifest?, {string}?, string?)
    local rows = bounds.dense_list(raw_entries, 65536, "registry state")
    if not rows then return nil, nil, "registry state is unavailable" end
    local shipped: {[string]: string} = {}
    local trust_map: Object? = nil
    local decls: {[string]: {module: string, tree: boolean}} = {}
    local sources: {string} = {}
    for _, raw in ipairs(rows) do
        local entry = bounds.object(raw)
        local id = entry and bounds.id(entry.id) or nil
        if not entry or not id then return nil, nil, "registry state contains an invalid entry" end
        if id == M.PROTECTED_KERNEL_ID then trust_map = entry end
        local prov = bounds.object(entry.registry)
        local mod = prov and type(prov.owner) == "string" and prov.owner ~= "" and #(prov.owner :: string) <= 160 and (prov.owner :: string) or nil
        if mod then shipped[id] = mod end
        local meta = bounds.object(entry.meta)
        if mod and meta and meta.type == M.KERNEL_DECLARATION then
            local ns = namespace_of(id)
            local data = bounds.object(entry.data)
            if entry.kind ~= "registry.entry" or ns == "" or not data or bounds.fields(data, {"scope"})
                or (data.scope ~= "tree" and data.scope ~= "namespace") then
                return nil, nil, "protected kernel declaration is malformed: " .. id
            end
            if decls[ns] then return nil, nil, "protected kernel is declared twice in namespace " .. ns end
            decls[ns] = {module = mod, tree = data.scope == "tree"}
            sources[#sources + 1] = id
        end
    end
    local mmeta = trust_map and bounds.object(trust_map.meta) or nil
    local mdata = trust_map and bounds.object(trust_map.data) or nil
    if not trust_map or trust_map.kind ~= "registry.entry" or not mmeta or mmeta.type ~= M.PROTECTED_KERNEL_TYPE
        or not mdata or bounds.fields(mdata, {"revision", "super_edit"}) then
        return nil, nil, "protected kernel trust map is unavailable or malformed"
    end
    sources[#sources + 1] = M.PROTECTED_KERNEL_ID
    table.sort(sources)
    local function covered(id: string, mod: string): boolean
        local ns = namespace_of(id)
        if ns == "" then return false end
        if decls[ns] and decls[ns].module == mod then return true end
        local anc = parent_ns(ns)
        while anc do
            if decls[anc] and decls[anc].tree and decls[anc].module == mod then return true end
            anc = parent_ns(anc)
        end
        return false
    end
    local protected: {string} = {}
    for id, mod in pairs(shipped) do
        if covered(id, mod) then protected[#protected + 1] = id end
    end
    local manifest, err = M.decode({revision = mdata.revision, super_edit = mdata.super_edit, entries = protected})
    if not manifest then return nil, nil, err end
    return manifest, sources, nil
end

function M.follows(kind: string): boolean
    return kind:match("%.lua$") ~= nil or kind == "process.service" or kind == "contract.binding"
        or kind == "contract.definition" or kind == "ns.dependency" or kind == "ns.requirement"
end

-- The fields a definition names the entries it runs with in.
local REFERENCE_FIELDS: {[string]: boolean} = {parent = true, config = true, fs = true, func = true, env = true, set = true, store = true,
    storage = true, bucket = true, host = true, process = true, driver = true, queue = true, client = true, server = true, router = true,
    network = true, token_store = true, contract = true}
local REFERENCE_COLLECTIONS: {[string]: boolean} = {depends_on = true, requires = true, imports = true, middleware = true,
    post_middleware = true, policies = true, methods = true}

-- references lists the entries a definition runs with: the code and wiring it
-- names, and the policies that `members` places in the groups it selects.
function M.references(entry: Object, members: {[string]: {string}}): {string}
    local found: {[string]: boolean} = {}
    local function add(raw: unknown)
        if type(raw) == "string" and #raw <= 160 and raw:match("^[A-Za-z0-9][A-Za-z0-9_.-]*:[A-Za-z0-9][A-Za-z0-9_.-]*$") then found[raw] = true end
    end
    local function scan(value: unknown, key: string, collected: boolean)
        if type(value) ~= "table" then
            if collected or REFERENCE_FIELDS[key] or (key ~= "operation_ref" and (key:match("_ref$") or key:match("_env$"))) then add(value) end
            return
        end
        for child_key, child in pairs(value :: {[unknown]: unknown}) do
            local name = type(child_key) == "string" and child_key or key
            if name == "groups" and type(child) == "string" then
                local group = child:find(":", 1, true) and child or namespace_of(tostring(entry.id)) .. ":" .. child
                for _, policy in ipairs(members[group] or {}) do found[policy] = true end
            end
            scan(child, name, collected or REFERENCE_COLLECTIONS[name] == true)
        end
    end
    scan(entry.meta, "meta", false)
    scan(entry.data, "data", false)
    local out: {string} = {}
    for id in pairs(found) do out[#out + 1] = id end
    return out
end

function M.names(manifest: ProtectedManifest, id: string): boolean
    for _, v in ipairs(manifest.entries) do if v == id then return true end end
    return false
end

function M.opened(manifest: ProtectedManifest, id: string): boolean
    for _, v in ipairs(manifest.super_edit) do if v == id then return true end end
    return false
end

function M.area(manifest: ProtectedManifest, ns: string): string?
    for _, id in ipairs(manifest.entries) do if namespace_of(id) == ns then return "protected" end end
    for _, id in ipairs(manifest.super_edit) do if namespace_of(id) == ns then return "opened" end end
    return nil
end

function M.opened_areas(manifest: ProtectedManifest): {string}
    local seen: {[string]: boolean} = {}
    local res: {string} = {}
    for _, id in ipairs(manifest.super_edit) do
        local ns = namespace_of(id)
        if not seen[ns] then seen[ns] = true; res[#res + 1] = ns end
    end
    table.sort(res)
    return res
end

return M

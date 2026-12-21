-- SPDX-License-Identifier: MIT
-- Hub package expansion helper (shared by Hub backend and gov Hub installs).
local registry = require("registry")
local hash = require("hash")
local json = require("json")
local bounds = require("bounds")
local canonical = require("canonical")
local artifact = require("artifact")
local graph = require("graph")
local inventory = require("inventory")
local inspection = require("inspection")
local requirements_pkg = require("requirements_pkg")
local artifact_source = require("artifact_source")

local M = {}

type Object = {[string]: unknown}
type HubConfig = {route: string, component: string, version: string, digest: string, requirements: requirements_pkg.Result}
type HubExpanded = {digest: string, changes: {{entry: Object, op: string}}, resolution: Object, retained: {[string]: boolean}, artifact: artifact.Artifact, governed: boolean}

function M.configuration(root: graph.Edge, resolved: graph.Result): HubConfig?
    if #resolved.missing == 0 then return nil end
    local declared: {requirements_pkg.Requirement} = {}
    local dig = ""
    for _, pkg in ipairs(resolved.packages) do
        if pkg.component == root.component then dig = pkg.digest end
        for _, hole in ipairs(pkg.requirements.requirements) do declared[#declared + 1] = hole end
    end
    return {route = "requirements", component = root.component, version = root.version, digest = dig,
        requirements = {requirements = declared, missing = resolved.missing}}
end

function M.expand(state: unknown, revision: integer, root: graph.Edge, local_node: string?): (HubExpanded?, string?, HubConfig?)
    local installed, problem = inventory.decode(state, revision)
    if not installed then return nil, problem end
    local versions: {[string]: string}, resident: {[string]: boolean} = {}, {}
    for _, item in ipairs(installed.modules) do
        versions[item.component] = item.version
        if item.entries > 0 then resident[item.component] = true end
    end
    local source = artifact_source.new(state, installed, root.component)
    local root_meta: Object? = nil
    local orig_art = source.artifact
    source.artifact = function(comp: string, ver: string): (inspection.Inspection?, string?)
        local sel, inv = orig_art(comp, ver)
        if sel and comp == root.component then root_meta = sel.metadata end
        return sel, inv
    end
    local resolved, rerr = graph.resolve({root}, source, versions)
    if not resolved then return nil, rerr end
    local config = M.configuration(root, resolved)
    if config then return nil, "package has missing dependency parameters: " .. table.concat(resolved.missing, ", "), config end
    local captured = bounds.object(state)
    local existing: {[string]: Object} = {}
    for _, raw in ipairs(bounds.array(captured and captured.entries, 16384) or {}) do
        local e = bounds.object(raw)
        if e and type(e.id) == "string" then existing[e.id :: string] = e end
    end
    local changes: {{entry: Object, op: string}}, entries: {artifact.Entry}, modules: {Object} = {}, {}, {}
    local retained: {[string]: boolean} = {}
    local governed = false
    local param_values: {[string]: unknown} = {}
    for _, p in ipairs(root.parameters or {}) do
        if type(p) == "table" and type((p :: Object).name) == "string" then
            param_values[(p :: Object).name :: string] = (p :: Object).value
        end
    end
    local function apply_path(target_entry: Object, path: string, val: unknown)
        local segs: {string} = {}
        for seg in path:gsub("^%.", ""):gmatch("[^%.]+") do segs[#segs + 1] = seg end
        if #segs == 0 then return end
        local cur: Object = target_entry
        for i = 1, #segs - 1 do
            local next_t = bounds.object(cur[segs[i]])
            if not next_t then next_t = {}; cur[segs[i]] = next_t end
            cur = next_t
        end
        cur[segs[#segs]] = val
    end
    local entry_by_id: {[string]: Object} = {}
    for _, pkg in ipairs(resolved.packages) do
        modules[#modules + 1] = {name = pkg.component, version = pkg.version, digest = pkg.digest}
        if pkg.component ~= root.component and resident[pkg.component] and versions[pkg.component] == pkg.version then
            retained[pkg.component] = true
        else
            for _, raw in ipairs(pkg.entries) do
                local cloned_meta = bounds.object(json.decode(assert(json.encode(raw.meta or {})))) or {}
                local cloned_data = bounds.object(json.decode(assert(json.encode(raw.data or {})))) or {}
                local entry_obj: Object = {id = raw.id, kind = raw.kind, meta = cloned_meta, data = cloned_data}
                entry_by_id[raw.id] = entry_obj
                changes[#changes + 1] = {
                    entry = {id = raw.id, kind = raw.kind, meta = cloned_meta, data = cloned_data, registry = {owner = pkg.component}},
                    op = existing[raw.id] and "update" or "create",
                }
                if raw.kind ~= "ns.dependency" then
                    entries[#entries + 1] = entry_obj :: artifact.Entry
                end
                if raw.meta.type == "bee.application" then governed = true end
            end
            for _, hole in ipairs(pkg.requirements.requirements or {}) do
                local val: unknown = param_values[hole.id]
                if val == nil then val = hole.default end
                if val ~= nil then
                    for _, target in ipairs(hole.targets or {}) do
                        local dest = target.entry
                        if not dest:find(":", 1, true) then
                            local ns = hole.id:match("^([^:]+):") or ""
                            dest = ns .. ":" .. dest
                        end
                        if entry_by_id[dest] and type(target.path) == "string" then
                            apply_path(entry_by_id[dest], target.path, val)
                        end
                    end
                end
            end
        end
    end
    if root_meta and root_meta.type == "application" then governed = true end
    local origin: artifact.Origin = {node = local_node or "hub", component = root.component, version = root.version, maker = "Hub"}
    local made, aerr = artifact.create(entries, origin)
    if not made then return nil, aerr and aerr.message or "invalid package artifact" end
    local bytes = canonical.encode({changes = changes, modules = modules})
    local dig = bytes and hash.sha256(bytes) or nil
    if not dig then return nil, "cannot measure package closure" end
    return {digest = dig, changes = changes, resolution = {modules = modules}, retained = retained, artifact = made, governed = governed}, nil
end

function M.read(root: graph.Edge, local_node: string?): (HubExpanded?, string?, HubConfig?)
    local checked, invalid = inspection.decode({component = root.component, version = root.version, parameters = root.parameters})
    if not checked then return nil, invalid end
    local snap, problem = registry.snapshot()
    if not snap then return nil, tostring(problem) end
    local state, serr = snap:state()
    if not state then return nil, tostring(serr) end
    return M.expand(state, math.floor(snap:version():id()), root, local_node)
end

return M

-- SPDX-License-Identifier: MIT
-- Hub package expansion helper (shared by Hub backend and gov Hub installs).
local registry = require("registry")
local bounds = require("bounds")
local artifact = require("artifact")
local graph = require("graph")
local inventory = require("inventory")
local inspection = require("inspection")
local requirements_pkg = require("requirements_pkg")
local artifact_source = require("artifact_source")

local M = {}

type Object = {[string]: unknown}
type HubConfig = {route: string, component: string, version: string, digest: string, requirements: requirements_pkg.Result}
-- artifact is present for a package that carries an application.
type HubExpanded = {artifact: artifact.Artifact?, governed: boolean}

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

function M.read(root: graph.Edge, local_node: string?): (HubExpanded?, string?, HubConfig?)
    local checked, invalid = inspection.decode({component = root.component, version = root.version, parameters = root.parameters})
    if not checked then return nil, invalid end
    local snap, snap_err = registry.snapshot()
    local state, serr = nil, snap_err
    if snap then state, serr = snap:state() end
    if not snap or not state then return nil, tostring(serr) end
    local installed, problem = inventory.decode(state, math.floor(snap:version():id()))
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
    local entries: {artifact.Entry} = {}
    local governed = false
    for _, pkg in ipairs(resolved.packages) do
        if pkg.component == root.component or not resident[pkg.component] or versions[pkg.component] ~= pkg.version then
            for _, raw in ipairs(pkg.entries) do
                if raw.kind ~= "ns.dependency" then
                    entries[#entries + 1] = {id = raw.id, kind = raw.kind, meta = raw.meta, data = raw.data} :: artifact.Entry
                end
                if raw.meta.type == "bee.application" then governed = true end
            end
        end
    end
    if root_meta and root_meta.type == "application" then governed = true end
    if not governed then return {governed = false}, nil end
    local origin: artifact.Origin = {node = local_node or "hub", component = root.component, version = root.version, maker = "Hub"}
    local made, aerr = artifact.create(entries, origin)
    if not made then return nil, aerr and aerr.message or "invalid package artifact" end
    return {artifact = made, governed = governed}, nil
end

return M

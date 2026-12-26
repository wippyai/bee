-- SPDX-License-Identifier: MIT
local bounds = require("bounds")
local access = require("profile_access")
local surface = require("surface")
local M = {}
type Object = {[string]: unknown}
local function inside(parent: string, child: unknown): boolean
    return type(child) == "string" and (parent == "" or child == parent or child:sub(1, #parent + 1) == parent .. "/")
end
-- Delegate answers for a destination the profile does not name: the bee that
-- hosts it, its workspace and the operation. It returns whether the person
-- allowed it and the reason to show when not.
type Delegate = (string, string, string) -> (boolean, string?)
function M.check(profile: access.Bee?, tool: string, operation: string, workspace: string?, arguments: Object, application: {definition: string, trait: string}?, delegate: Delegate?): string?
    if not profile then return nil end
    local spec = bounds.object(arguments.spec) or arguments
    if application then
        local copied: Object = {}
        for key, value in pairs(arguments) do copied[key] = value end
        copied.definition, copied.trait, copied.operation = application.definition, application.trait, "call"
        spec = copied
    end
    local supplied = spec.workspace_id or spec.workspace or arguments.workspace_id
    local requested = supplied or workspace
    local destinations: {unknown} = {}
    local hosts: {[string]: string} = {}
    local function destination(raw: unknown)
        if type(raw) ~= "string" or #raw > 256 then return end
        local prefix, node, home, _id = raw:match("^([a-z]+):([^:]+):([^:]+):([^:]+)$")
        if prefix == "bs" or prefix == "bw" or prefix == "bo" then destinations[#destinations + 1] = home; hosts[home] = node end
    end
    for _, name in ipairs({"session", "work", "operation"}) do destination(arguments[name]) end
    for _, item in ipairs(bounds.array(arguments.works, 64) or {}) do destination(item) end
    if supplied ~= nil or #destinations == 0 then destinations[#destinations + 1] = requested
    else requested = destinations[1] end
    local named = spec.node or arguments.node
    if type(named) == "string" and type(requested) == "string" and hosts[requested] == nil then hosts[requested] = named end
    for _, destination in ipairs(destinations) do
        if tool ~= "workspace" and destination ~= workspace then
            local granted = false
            for _, grant in ipairs(profile.workspaces or {}) do
                if grant.workspace_id == destination and bounds.member(operation, grant.operations) then granted = true end
            end
            local host = hosts[destination]
            local reason = "this agent has no access to sessions in that workspace"
            if not granted and delegate and host then
                local allowed, why = delegate(host, destination, operation)
                granted = allowed
                reason = why or reason
            end
            if not granted then return reason end
        end
    end
    local selected: access.Scope? = nil
    if profile.mcp ~= nil then
        for _, item in ipairs(profile.mcp) do if item.tool == tool or (application and item.tool == "app_tools") then selected = item.scope end end
        if not selected and not application then return "tool is outside the saved MCP selection" end
    end
    if selected then
        for key, ceiling in pairs(selected) do
            local actual: unknown = arguments[key]
            if key == "workspace_id" then
                for _, destination in ipairs(destinations) do if destination ~= ceiling then return "tool call exceeds profile workspace_id" end end
                actual = requested
            end
            if key == "subpath" or key == "path_prefix" then
                if type(ceiling) ~= "string" or not inside(ceiling, arguments.subpath or arguments.path) then return "tool call exceeds profile " .. key end
            elseif type(ceiling) == "table" then
                local choices = bounds.ids(ceiling, true)
                local members = {methods = "method", definitions = "definition", operations = "operation", traits = "trait", audiences = "audience"}
                local field = members[key]
                local member = key == "methods" and operation or (field and (spec[field] or arguments[field]))
                if not choices or not bounds.member(member, choices) then return "tool call exceeds profile " .. key end
            elseif ceiling == "write" and key == "access" then
                if actual ~= "read" and actual ~= "write" then return "tool call has no bounded file access" end
            elseif actual ~= ceiling then return "tool call exceeds profile " .. key end
        end
    end
    if arguments.resource ~= nil and profile.files ~= nil then
        local granted = false
        for _, file in ipairs(profile.files or {}) do
            if file.workspace_id == requested and file.resource == arguments.resource
                and inside(file.subpath, arguments.subpath)
                and (arguments.access == "read" or (arguments.access == "write" and file.access == "write")) then granted = true end
        end
        if not granted then return "tool call exceeds profile file grants" end
    end
    return nil
end
-- Check answers with one folder an attempt holds, as it stands now.
type Check = (string) -> ({workspace_id: string, name: string, subpath: string, access: string}?, string?)
function M.revalidate(grants: {surface.Grant}?, check: Check): string?
    for _, grant in ipairs(grants or {}) do
        local held, refused = check(grant.grant_ref)
        if not held or held.workspace_id ~= grant.workspace_id or held.name ~= grant.name or held.subpath ~= grant.subpath
            or (grant.access == "write" and held.access ~= "write") then return "this agent no longer holds folder " .. grant.name .. (refused and ": " .. refused or "") end
    end
    return nil
end

return M

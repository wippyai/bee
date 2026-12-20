local registry = require("registry")
local bounds = require("bounds")
local agent_trait = require("agent_trait")
local descriptor = require("descriptor")
local canonical = require("canonical")
local funcs = require("funcs")
local hook_capabilities = require("hook_capabilities")
local app_traits = require("app_traits")
local M = {}
type Declaration = agent_trait.Declaration
type Loader = (string) -> (Declaration?, string?)
type Resolver = {load: Loader, review: (Declaration) -> (Declaration?, string?)}
function M.session(binding: {subject: string, action_id: string}): string
    return binding.subject:match("^bs:") and binding.subject or binding.action_id
end
local function load_from_snapshot(pinned: registry.Snapshot, ref: string, workspace: string?, app_scanned: boolean): (Declaration?, string?)
    local entry = pinned:get(ref)
    if not entry then
        if app_scanned then return nil, "trait unavailable: " .. ref end
        return app_traits.load(ref, workspace)
    end
    local trait, trait_error = agent_trait.registry(ref, entry)
    if not trait then return nil, trait_error end
    local app = trait.application_ref
    if not app then return nil, "trait has no application_ref: " .. ref end
    local application, app_error = pinned:get(app)
    local meta = application and bounds.object(application.meta)
    local declared = meta and descriptor.decode(app, meta.application)
    if not application or application.kind ~= "process.lua" or not meta or meta.type ~= descriptor.TYPE or not declared then
        return nil, "installed application unavailable: " .. app .. ": " .. tostring(app_error)
    end
    return {id = ref, title = trait.title, prompt = trait.prompt, tools = trait.tool_refs, listens = trait.listens, hooks = trait.hooks,
        application_ref = app, application_revision = declared.definition_revision, digest = trait.digest}, nil
end
-- load returns an installed application's trait: an agent.trait entry naming
-- its application, or a trait an admitted application declares.
function M.load(ref: string): (Declaration?, string?)
    local pinned, err = registry.snapshot()
    if not pinned then return nil, tostring(err) end
    return load_from_snapshot(pinned, ref, nil, false)
end
-- The host surfaces are Bee's own MCP surfaces, read by exact registry ID.
M.HOST_SURFACE_TYPE = "bee.gateway.host_surface"
M.HOST_SURFACES = {"bee.gateway:window", "bee.gateway:batch", "bee.gateway:external"}
type HostSurface = {approver: string?, active: {string}, requestable: {string}, tools: {string}?}
function M.host_surface(pinned: registry.Snapshot, ref: string): (HostSurface?, string?)
    local entry = pinned:get(ref)
    local meta = entry and bounds.object(entry.meta)
    local data = entry and bounds.object(entry.data)
    if not entry or entry.kind ~= "registry.entry" or not meta or meta.type ~= M.HOST_SURFACE_TYPE or not data then
        return nil, "host surface unavailable: " .. ref
    end
    local extra = bounds.fields(data, {"approver", "active", "requestable", "tools"})
    if extra then return nil, ref .. ": " .. extra end
    local active, active_error = bounds.ids(data.active or {}, true)
    local requestable, requestable_error = bounds.ids(data.requestable or {}, true)
    if not active or not requestable then return nil, ref .. ": " .. tostring(active_error or requestable_error) end
    local approver: string? = nil
    if data.approver ~= nil then
        approver = bounds.id(data.approver)
        if not approver then return nil, ref .. ": approver is not an identifier" end
    end
    if #requestable > 0 and not approver then return nil, ref .. ": requestable traits need an approver" end
    local tools: {string}? = nil
    if data.tools ~= nil then
        local listed, tools_error = bounds.ids(data.tools, true)
        if not listed then return nil, ref .. ": tools: " .. tostring(tools_error) end
        tools = listed
    end
    return {approver = approver, active = active, requestable = requestable, tools = tools}, nil
end
-- hosts returns the host traits, every trait a host surface names, read from
-- one registry snapshot. A host trait names no application, listens to no
-- events and hooks nothing.
function M.hosts(pinned: registry.Snapshot): ({[string]: Declaration}?, string?)
    local found: {[string]: Declaration} = {}
    for _, ref in ipairs(M.HOST_SURFACES) do
        local host, host_error = M.host_surface(pinned, ref)
        if not host then return nil, host_error end
        for _, list in ipairs({host.active, host.requestable}) do
            for _, id in ipairs(list) do
                if not found[id] then
                    local entry = pinned:get(id)
                    if not entry then return nil, "host trait unavailable: " .. id end
                    local trait, trait_error = agent_trait.registry(id, entry)
                    if not trait then return nil, trait_error end
                    if trait.application_ref or #(trait.listens or {}) > 0 or #(trait.hooks or {}) > 0 then
                        return nil, id .. " names an application, events or hooks and is no host trait"
                    end
                    found[id] = {id = id, title = trait.title, prompt = trait.prompt, tools = trait.tool_refs}
                end
            end
        end
    end
    return found, nil
end
-- expands reports whether id names the host trait that stands for the
-- workspace's installed application traits: the host trait carrying app_tools.
function M.expands(hosts: {[string]: Declaration}, id: string): boolean
    local trait = hosts[id]
    return trait ~= nil and bounds.member("app_tools", trait.tools) ~= nil
end
function M.review(declared: Declaration, loader: Loader?): (Declaration?, string?)
    local live, err = (loader or M.load)(declared.id)
    if not live then return nil, err end
    if live.application_ref ~= declared.application_ref or live.application_revision ~= declared.application_revision
        or live.digest ~= declared.digest or canonical.encode(live.listens) ~= canonical.encode(declared.listens)
        or canonical.encode(live.hooks) ~= canonical.encode(declared.hooks) then
        return nil, "application or trait declarations changed; person re-approval required: " .. declared.id
    end
    for _, name in ipairs(declared.tools) do
        if not bounds.member(name, live.tools) then return nil, "trait tool is no longer offered: " .. name end
    end
    return live, nil
end
-- resolver memoizes trait lookups against one registry snapshot and an optional
-- workspace app catalog for the duration of one request.
function M.resolver(workspace: string?, app_catalog: app_traits.Catalog?): Resolver
    local cached: {[string]: {trait: Declaration?, err: string?}} = {}
    local scanned = app_catalog ~= nil
    if app_catalog then
        for _, trait in ipairs(app_catalog.traits) do cached[trait.id] = {trait = trait} end
    end
    local pinned: registry.Snapshot? = nil
    local pin_error: string? = nil
    local function load(ref: string): (Declaration?, string?)
        local hit = cached[ref]
        if hit then return hit.trait, hit.err end
        if not pinned and not pin_error then
            local snap, err = registry.snapshot()
            if snap then pinned = snap else pin_error = tostring(err) end
        end
        if not pinned then return nil, pin_error end
        local live, err = load_from_snapshot(pinned, ref, workspace, scanned)
        cached[ref] = {trait = live, err = err}
        return live, err
    end
    local function review(declared: Declaration): (Declaration?, string?)
        return M.review(declared, load)
    end
    return {load = load, review = review}
end
function M.supported(declared: Declaration, session: string, workspace: string, admitted_hooks: {string}?): string?
    if #(declared.hooks or {}) == 0 then return nil end
    local reply, err = funcs.new():call("bee.threads.binding:route_capability", {session = session, workspace_id = workspace})
    local result = bounds.object(reply)
    local value = result and result.ok == true and bounds.object(result.value) or nil
    local driver = value and bounds.id(value.provider)
    if err or not driver then return "extension session is unavailable" end
    for _, point in ipairs(declared.hooks or {}) do
        local capability = hook_capabilities.at(driver, point)
        if not capability or not capability.supported then return point .. ": " .. (capability and capability.reason or "unknown hook point") end
        if hook_capabilities.declaration(driver).response ~= "host" then
            local delivered = false
            for _, event in ipairs(admitted_hooks or {}) do
                if hook_capabilities.EVENTS[event] == point then delivered = true end
            end
            if not delivered then return point .. ": the hook response transport is not admitted by this binding" end
        end
    end
    return nil
end

return M

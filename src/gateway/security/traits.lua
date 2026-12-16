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
function M.session(binding: {subject: string, action_id: string}): string
    return binding.subject:match("^bs:") and binding.subject or binding.action_id
end
-- load returns a trait's declaration: an agent.trait entry, or an installed
-- application's trait. An entry naming no application is a host trait whose
-- tools are gateway tool names.
function M.load(ref: string): (Declaration?, string?)
    local pinned, err = registry.snapshot()
    if not pinned then return nil, tostring(err) end
    local entry, entry_error = pinned:get(ref)
    if not entry then return app_traits.load(ref) end
    local trait, trait_error = agent_trait.registry(ref, entry)
    if not trait then return nil, trait_error end
    local app = trait.application_ref
    if not app then return {id = ref, title = trait.title, prompt = trait.prompt, tools = trait.tool_refs, digest = trait.digest}, nil end
    local application, app_error = pinned:get(app)
    local meta = application and bounds.object(application.meta)
    local declared = meta and descriptor.decode(app, meta.application)
    if not application or application.kind ~= "process.lua" or not meta or meta.type ~= descriptor.TYPE or not declared then
        return nil, "installed application unavailable: " .. app .. ": " .. tostring(app_error)
    end
    return {id = ref, title = trait.title, prompt = trait.prompt, tools = trait.tool_refs, listens = trait.listens, hooks = trait.hooks,
        application_ref = app, application_revision = declared.definition_revision, digest = trait.digest}, nil
end
-- host returns the registry's host trait for an ID a surface names without
-- carrying it. A declaration the surface carries is the snapshot the person
-- approved and is read as such; the registry is the source of every other.
function M.host(id: string): Declaration?
    local trait = M.load(id)
    if trait and trait.application_ref == nil then return trait end
    return nil
end
-- carrier returns the host trait that carries a gateway tool.
function M.carrier(tool: string): string?
    local entries = registry.find({[".kind"] = "registry.entry", ["meta.type"] = "agent.trait"})
    local ids: {string} = {}
    for _, entry in ipairs(entries or {}) do
        local meta, data = bounds.object(entry.meta), bounds.object(entry.data)
        if meta and meta.application_ref == nil and data and bounds.member(tool, bounds.ids(data.tools, true) or {}) then ids[#ids + 1] = entry.id end
    end
    table.sort(ids)
    return ids[1]
end
-- marker reports whether id names the host trait that stands for the
-- workspace's installed application traits: the one carrying app_tools.
function M.marker(id: string): boolean
    local trait = M.host(id)
    return trait ~= nil and bounds.member("app_tools", trait.tools) ~= nil
end
function M.review(declared: Declaration): (Declaration?, string?)
    local live, err = M.load(declared.id)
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

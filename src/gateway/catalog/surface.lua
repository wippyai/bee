-- MIT. The host's MCP configuration and one binding's current selection.
local registry = require("registry")
local bounds = require("bounds")
local catalog = require("catalog")
local agent_trait = require("agent_trait")
local context = require("context")
local mcp = require("mcp")
local capability_model = require("capability_model")
local profile_access = require("profile_access")
local app_traits = require("app_traits")
local trait_access = require("trait_access")
local M = {}
-- The approval workspace is the binding's; a declaration names only policy and traits.
type Access = {policy: string, traits: {string}}
type Grant = context.ResourceGrant
type AppTool = mcp.AppTool
type Tool = catalog.Tool
type Surface = {authority_grant_id: string?, resource_grants: {Grant}?, profile: profile_access.Bee?, catalog: catalog.Catalog, ceiling: {string}, base_tools: {string},
    allowed_traits: {string}, fixed_context: context.Values, dynamic_keys: {string}, access: Access?, app_tools: {[string]: AppTool}?}
type Selection = {active: {string}, context: context.Values}
type Trait = catalog.Trait

-- A surface stored before surfaces carried their host traits names these: the
-- built-in traits the gateway then supplied to every surface.
local STORED_HOSTS: {Trait} = {
    {id = "bee.app:runtime", title = "Open apps on your desktop",
        prompt = "Open an installed app on the person's desktop with application_open. Only apps applied and admitted in this workspace open, in a window the person sees like any app they start.",
        tools = {"application_open"}},
    {id = "bee.app:tools", title = "Application tools",
        prompt = "Inspect application tool metadata. Application tool execution requires selection and consent of the application's own trait.",
        tools = {"app_tools"}},
    {id = "bee.app:share", title = "Share with your hive",
        prompt = "Share the installed version of an application made on this bee with the hive, so the bees of the hive see it in Shared.",
        tools = {"publish"}},
    {id = "bee.hub:library", title = "Hub and Library",
        prompt = "Browse Hub packages and request installation or removal in this workspace. Each change waits for your separate approval in Needs you; application packages use the Library governed review.",
        tools = {"components", "hub_install"}},
}

-- hosts returns the host traits a surface carries: the declarations resolved
-- when it was admitted, or the stored built-in traits for a surface admitted
-- before surfaces carried them.
function M.hosts(value: {[string]: unknown}): ({Trait}?, string?)
    if value.host_traits == nil then return STORED_HOSTS, nil end
    local listed, list_error = bounds.array(value.host_traits, 64)
    if not listed then return nil, "host_traits: " .. tostring(list_error) end
    local found: {Trait} = {}
    for _, raw in ipairs(listed) do
        local trait = bounds.object(raw)
        local id = trait and bounds.id(trait.id)
        local title = trait and bounds.line(trait.title, 256)
        local prompt = trait and bounds.text(trait.prompt, 16384)
        local tools = trait and bounds.ids(trait.tools, true)
        if not trait or bounds.fields(trait, {"id", "title", "prompt", "tools"}) or not id or not title or not prompt or not tools then
            return nil, "host_traits: a host trait carries exactly an id, title, prompt and tools"
        end
        found[#found + 1] = {id = id, title = title, prompt = prompt, tools = tools}
    end
    return found, nil
end

local function named(value: {[string]: unknown}): {string}
    local ids: {string} = {}
    local function add(list: unknown)
        for _, id in ipairs(bounds.ids(list, true) or {}) do
            if not bounds.member(id, ids) then ids[#ids + 1] = id end
        end
    end
    local access = bounds.object(value.access)
    add(access and access.traits)
    add(value.selectable_traits)
    add(value.active_traits)
    return ids
end

-- resolve returns a copy of a surface carrying the declarations of the host
-- traits it names, read from the caller's registry snapshot or a new one. A
-- surface is resolved once, when it is admitted; the declarations it carries
-- are the approved snapshot.
function M.resolve(raw: unknown, snapshot: registry.Snapshot?): ({[string]: unknown}?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "MCP surface must be an object" end
    local pinned, pin_error = snapshot, nil
    if not pinned then pinned, pin_error = registry.snapshot() end
    if not pinned then return nil, tostring(pin_error) end
    local hosts, hosts_error = trait_access.hosts(pinned)
    if not hosts then return nil, hosts_error end
    local carried: {unknown} = {}
    local ids = named(value)
    table.sort(ids)
    for _, id in ipairs(ids) do
        if hosts[id] then carried[#carried + 1] = hosts[id] end
    end
    local resolved: {[string]: unknown} = {}
    for key, item in pairs(value) do resolved[key] = item end
    resolved.host_traits = carried
    return resolved, nil
end

-- gated names, for each tool a requestable host trait carries, the trait that
-- gates it.
function M.gated(hosts: {[string]: Trait}, requestable: {string}): {[string]: string}
    local consent: {[string]: string} = {}
    for _, id in ipairs(requestable) do
        for _, name in ipairs(hosts[id] and hosts[id].tools or {}) do consent[name] = id end
    end
    return consent
end

-- A host surface as a launch derives it: base_tools are the tools its active
-- traits carry, narrowed to the surface's own tool list when it names one;
-- access offers its requestable traits under its approver; consent names the
-- requestable trait behind each tool it gates; tools is every tool either offers.
type Host = {tools: {string}, base_tools: {string}, access: Access?, consent: {[string]: string}, traits: {[string]: Trait}}
function M.host(pinned: registry.Snapshot, ref: string): (Host?, string?)
    local declared, declared_error = trait_access.host_surface(pinned, ref)
    if not declared then return nil, declared_error end
    local hosts, hosts_error = trait_access.hosts(pinned)
    if not hosts then return nil, hosts_error end
    local base: {string} = {}
    for _, id in ipairs(declared.active) do
        for _, name in ipairs(hosts[id].tools) do
            if not bounds.member(name, base) then base[#base + 1] = name end
        end
    end
    if declared.tools then
        for _, name in ipairs(declared.tools) do
            if not bounds.member(name, base) then return nil, ref .. ": " .. name .. " is outside its active traits" end
        end
        base = declared.tools
    end
    local consent = M.gated(hosts, declared.requestable)
    local tools: {string} = {}
    for _, name in ipairs(base) do tools[#tools + 1] = name end
    for name in pairs(consent) do
        if bounds.member(name, base) then return nil, ref .. ": " .. name .. " is both a base and a requestable tool" end
        tools[#tools + 1] = name
    end
    table.sort(tools)
    local access: Access? = nil
    if #declared.requestable > 0 then access = {policy = assert(declared.approver), traits = declared.requestable} end
    return {tools = tools, base_tools = base, access = access, consent = consent, traits = hosts}, nil
end

-- expand returns a launch policy's data with the gateway_tools it offers. A
-- policy naming a host surface offers that surface's tools, narrowed to the
-- gateway_tools it states. A policy declaring its own surface offers its
-- gateway_tools, and a tool that needs the person only where a host trait it
-- offers as requestable access carries that tool or the person chose it.
function M.expand(pinned: registry.Snapshot, data: {[string]: unknown}, chosen: boolean): ({[string]: unknown}?, Host?, string?)
    local expanded: {[string]: unknown} = {}
    for key, item in pairs(data) do expanded[key] = item end
    local declared, declared_error = bounds.ids(data.gateway_tools or {}, true)
    if not declared then return nil, nil, "gateway_tools: " .. tostring(declared_error) end
    if type(data.gateway_surface) ~= "string" then
        if chosen or data.gateway_tools == nil then return expanded, nil, nil end
        local object = bounds.object(data.gateway_surface)
        local access = object and bounds.object(object.access)
        local requestable = access and bounds.ids(access.traits, true) or {}
        local hosts, hosts_error = trait_access.hosts(pinned)
        if not hosts then return nil, nil, hosts_error end
        local gated = M.gated(hosts, requestable)
        local offered: {string} = {}
        for _, name in ipairs(declared) do
            local tool = mcp.tool(name)
            if not (tool and tool.consent) or gated[name] then offered[#offered + 1] = name end
        end
        expanded.gateway_tools = offered
        return expanded, nil, nil
    end
    local ref = bounds.id(data.gateway_surface)
    if not ref then return nil, nil, "gateway_surface is not a host surface reference" end
    local host, host_error = M.host(pinned, ref)
    if not host then return nil, nil, host_error end
    if data.gateway_tools ~= nil then
        for _, name in ipairs(declared) do
            if not bounds.member(name, host.tools) then return nil, nil, "gateway_tools names " .. name .. ", which " .. ref .. " does not offer" end
        end
    end
    expanded.gateway_tools = data.gateway_tools ~= nil and declared or host.tools
    return expanded, host, nil
end

-- unbacked refuses a profile holding a trait that gates tools while none of
-- those tools is chosen: the launch surface knows such a trait only through
-- its tools. consent names the trait gating each tool.
function M.unbacked(consent: {[string]: string}, held: {string}, tools: {string}): string?
    local names: {string} = {}
    for name in pairs(consent) do names[#names + 1] = name end
    table.sort(names)
    for _, trait in ipairs(held) do
        local behind: {string} = {}
        local backed = false
        for _, name in ipairs(names) do
            if consent[name] == trait then
                behind[#behind + 1] = name
                if bounds.member(name, tools) then backed = true end
            end
        end
        if #behind > 0 and not backed then
            return trait .. " comes only with " .. table.concat(behind, " or ") .. "; choose the tool or clear the trait"
        end
    end
    return nil
end

local function carrier(hosts: {Trait}, tool: string): string?
    local ids: {string} = {}
    for _, trait in ipairs(hosts) do
        if bounds.member(tool, trait.tools) then ids[#ids + 1] = trait.id end
    end
    table.sort(ids)
    return ids[1]
end

local function decode_access(raw: unknown): (Access?, string?)
    if raw == nil then return nil, nil end
    local value = bounds.object(raw)
    if not value then return nil, "surface access must be an object" end
    local extra = bounds.fields(value, {"policy", "traits"})
    if extra then return nil, extra end
    local policy = bounds.id(value.policy)
    local traits, traits_error = bounds.ids(value.traits, true)
    if not policy or not traits then
        return nil, traits_error or "invalid surface access"
    end
    return {policy = policy, traits = traits}, nil
end

-- Built-in descriptions and component descriptions share one validated
-- catalog. A component cannot shadow a built-in name.
function M.prepare(raw: unknown, builtins: {catalog.Tool}, ceiling: {string}, workspace: string?, prefetched_app_catalog: app_traits.Catalog?): (Surface?, Selection?, string?)
    local value = bounds.object(raw)
    if not value then return nil, nil, "MCP surface must be an object" end
    local extra = bounds.fields(value, {"tools", "traits", "base_tools", "active_traits", "fixed_context", "dynamic_keys", "access", "profile", "resource_grants", "authority_grant_id", "selectable_traits", "host_traits"})
    if extra then return nil, nil, extra end
    local profile: profile_access.Bee? = nil
    if value.profile ~= nil then
        local decoded, err = profile_access.decode(value.profile)
        if not decoded then return nil, nil, err end
        profile = decoded
    end
    local grants, grant_error = context.resource_grants(value.resource_grants)
    if grant_error then return nil, nil, grant_error end
    local access, access_error = decode_access(value.access)
    if access_error then return nil, nil, access_error end
    local configured_tools, config_error = catalog.decode_tools(value.tools)
    if not configured_tools then return nil, nil, config_error end
    for _, tool in ipairs(configured_tools) do
        if mcp.is_retired_tool(tool.name) then return nil, nil, tool.name .. " is retired and cannot be redeclared" end
        if tool.application then return nil, nil, tool.name .. ": application tools come from admitted applications" end
    end
    local valid_builtins = builtins
    if builtins ~= mcp.TOOLS and #builtins > 0 then
        local checked, builtins_error = catalog.decode_tools(builtins)
        if not checked then return nil, nil, builtins_error end
        valid_builtins = checked
    end
    local combined: {catalog.Tool} = {}
    local names: {[string]: boolean} = {}
    for _, tool in ipairs(valid_builtins) do
        if names[tool.name] then return nil, nil, "invalid or duplicate tool declaration" end
        names[tool.name] = true
        combined[#combined + 1] = tool
    end
    for _, tool in ipairs(configured_tools) do
        if names[tool.name] then return nil, nil, "invalid or duplicate tool declaration" end
        names[tool.name] = true
        combined[#combined + 1] = tool
    end
    local hosts, hosts_error = M.hosts(value)
    if not hosts then return nil, nil, hosts_error end
    local declared_traits = value.traits
    if type(declared_traits) ~= "table" then return nil, nil, "expected list" end
    local app_catalog: app_traits.Catalog? = nil
    local app_descriptors: {[string]: AppTool}? = nil
    local marker = carrier(hosts, "app_tools")
    local home = workspace or app_traits.workspace()
    if not home then
        for _, id in ipairs(bounds.ids(value.selectable_traits or value.active_traits, true) or {}) do
            local trait, _, admitted_workspace = app_traits.load(id)
            if trait then home = admitted_workspace; break end
        end
    end
    if home and bounds.member("app_tools", ceiling) then
        local found: app_traits.Catalog?, err: string? = prefetched_app_catalog, nil
        if not found then found, err = app_traits.catalog(home) end
        if not found then return nil, nil, err end
        if #found.traits > 0 then app_catalog = found end
        local copied: {unknown} = {}
        for _, trait in ipairs(declared_traits :: {unknown}) do copied[#copied + 1] = trait end
        declared_traits = copied
        local expanded: {string} = {}
        for _, name in ipairs(ceiling) do expanded[#expanded + 1] = name end
        local taken: {[string]: boolean} = {session = true, call_tool = true}
        for _, tool in ipairs(combined) do taken[tool.name] = true end
        local descriptors: {[string]: AppTool} = {}
        for _, tool in ipairs(found.tools) do
            if not taken[tool.alias] then
                taken[tool.alias] = true
                names[tool.alias] = true
                descriptors[tool.alias] = tool
                combined[#combined + 1] = {name = tool.alias, operation = "bee.node.binding:app_tool_call",
                    description = tool.description, policies = {"bee.security.gateway:gateway_tool_app_tools_policy"},
                    schema = tool.input_schema, annotations = tool.annotations, application = true}
                expanded[#expanded + 1] = tool.alias
            end
        end
        if next(descriptors) ~= nil then app_descriptors = descriptors end
        ceiling = expanded
        if access and app_catalog then
            local ids: {string} = {}
            for _, id in ipairs(access.traits) do
                if id ~= marker then ids[#ids + 1] = id end
            end
            for _, trait in ipairs(found.traits) do
                local trait_names: {string} = {}
                for _, name in ipairs(trait.tools) do if descriptors[name] then trait_names[#trait_names + 1] = name end end
                local projected_trait: {[string]: unknown} = {id = trait.id, title = trait.title, prompt = trait.prompt,
                    tools = trait_names, application_ref = trait.application_ref, application_revision = trait.application_revision,
                    digest = trait.digest, listens = trait.listens, hooks = trait.hooks}
                local existing = false
                for index, raw_trait in ipairs(copied) do
                    local declared = bounds.object(raw_trait)
                    if declared and declared.id == trait.id then copied[index] = projected_trait; existing = true end
                end
                if not existing then copied[#copied + 1] = projected_trait end
                if not bounds.member(trait.id, ids) then ids[#ids + 1] = trait.id end
            end
            local expanded_access: Access = {policy = access.policy, traits = ids}
            access = expanded_access
        end
    end
    if #combined > 128 then return nil, nil, "list exceeds bound" end
    -- A tool that needs the person belongs only to the host traits carrying it.
    local consent: {[string]: boolean} = {}
    for _, tool in ipairs(valid_builtins) do if tool.consent then consent[tool.name] = true end end
    local traits: {unknown} = {}
    for _, raw in ipairs(declared_traits) do
        traits[#traits + 1] = raw
        local trait = bounds.object(raw)
        for _, name in ipairs(trait and bounds.ids(trait.tools, true) or {}) do
            if consent[name] then return nil, nil, name .. " belongs only to " .. (carrier(hosts, name) or "a host trait") end
        end
    end
    local admitted_tools: {[string]: boolean} = {}
    for _, name in ipairs(ceiling) do admitted_tools[name] = true end
    for _, trait in ipairs(hosts) do
        if not (app_catalog and trait.id == marker) then
            local tools: {string} = {}
            for _, name in ipairs(trait.tools) do if admitted_tools[name] then tools[#tools + 1] = name end end
            if #tools > 0 then traits[#traits + 1] = {id = trait.id, title = trait.title, prompt = trait.prompt, tools = tools} end
        end
    end
    local validated_traits, traits_error = catalog.validate_traits(traits, names)
    if not validated_traits then return nil, nil, traits_error end
    local complete: catalog.Catalog = {tools = combined, traits = validated_traits}
    local base, base_error = bounds.ids(value.base_tools, true)
    local active, active_error = bounds.ids(value.active_traits, true)
    local keys, keys_error = bounds.ids(value.dynamic_keys, true)
    if not base then return nil, nil, base_error end
    if not active then return nil, nil, active_error end
    if not keys then return nil, nil, keys_error end
    local fixed, fixed_error = context.decode(value.fixed_context)
    if not fixed then return nil, nil, fixed_error end
    local allowed: {string} = {}
    local requestable: {[string]: boolean} = {}
    if access then
        for _, id in ipairs(access.traits) do requestable[id] = true end
    end
    -- Opening an app is admitted per call through an approved access receipt,
    -- so a surface offers application_open only through requestable access.
    if admitted_tools.application_open then
        local offered = false
        for _, trait in ipairs(complete.traits) do
            if requestable[trait.id] and bounds.member("application_open", trait.tools) then offered = true end
        end
        if not offered then
            local host = carrier(hosts, "application_open")
            return nil, nil, "application_open requires " .. (host and host .. " access" or "requestable access")
        end
    end
    for _, tool in ipairs(complete.tools) do
        if tool.consent and admitted_tools[tool.name] and not bounds.member(tool.name, base) and not (app_catalog and tool.name == "app_tools") then
            local offered = false
            for _, trait in ipairs(complete.traits) do
                if requestable[trait.id] and bounds.member(tool.name, trait.tools) then offered = true end
            end
            if not offered then
                return nil, nil, tool.name .. " needs a person: enable it in the profile or offer " .. (carrier(hosts, tool.name) or "its trait") .. " as requestable access"
            end
        end
    end
    local gated_tools: {[string]: boolean} = {}
    local known_traits: {[string]: catalog.Trait} = {}
    for _, trait in ipairs(complete.traits) do known_traits[trait.id] = trait end
    if access then
        for _, id in ipairs(access.traits) do
            local trait = known_traits[id]
            if not trait then return nil, nil, "access references unknown trait" end
            for _, name in ipairs(trait.tools) do gated_tools[name] = true end
        end
        for _, name in ipairs(base) do
            if gated_tools[name] then return nil, nil, "requestable trait tool is in base tools" end
        end
        for _, trait in ipairs(complete.traits) do
            if not requestable[trait.id] then
                for _, name in ipairs(trait.tools) do
                    if gated_tools[name] then return nil, nil, "requestable trait tool is in freely selectable trait" end
                end
            end
        end
    end
    for _, trait in ipairs(complete.traits) do
        if agent_trait.extension(trait) and not requestable[trait.id] then
            return nil, nil, trait.id .. " requires person approval of its listens and hooks"
        end
        if not requestable[trait.id] then allowed[#allowed + 1] = trait.id end
    end
    if value.selectable_traits ~= nil then
        local selected, err = bounds.ids(value.selectable_traits, true)
        if not selected then return nil, nil, err end
        for _, id in ipairs(selected) do
            if not known_traits[id] and (not app_catalog or id ~= marker) then
                return nil, nil, "trait outside launch ceiling: " .. id
            end
        end
        local narrowed: {string} = {}
        for _, id in ipairs(allowed) do if bounds.member(id, selected) then narrowed[#narrowed + 1] = id end end
        allowed = narrowed
        if access then
            local offered: {string} = {}
            for _, id in ipairs(access.traits) do if bounds.member(id, selected) then offered[#offered + 1] = id end end
            local narrowed_access: Access = {policy = access.policy, traits = offered}
            access = narrowed_access
        end
    end
    local initial: {string} = {}
    for _, id in ipairs(active) do
        local declared = known_traits[id]
        if not (app_catalog and id == marker)
            and (not declared or not requestable[id] or (declared.application_ref == nil and value.selectable_traits == nil)) then
            initial[#initial + 1] = id
        end
    end
    active = initial
    local selected, selection_error = catalog.select(complete, ceiling, base, allowed, active)
    if not selected then return nil, nil, selection_error end
    local checked, context_error = context.compose(fixed, {}, keys)
    if not checked then return nil, nil, context_error end
    local admitted, admitted_error = bounds.ids(ceiling, true)
    if not admitted then return nil, nil, admitted_error end
    return {authority_grant_id = bounds.id(value.authority_grant_id),resource_grants = grants, profile = profile, catalog = complete, ceiling = admitted, base_tools = base, allowed_traits = allowed,
        fixed_context = fixed, dynamic_keys = keys, access = access, app_tools = app_descriptors}, {active = active, context = {}}, nil
end

-- A request can make only explicitly host-marked traits selectable. Return a
-- new surface so a pending request never mutates the existing selection gate.
function M.grant(surface: Surface, trait_ids: unknown): (Surface?, string?)
    local requested, request_error = bounds.ids(trait_ids, true)
    if not requested then return nil, request_error end
    if not surface.access then return nil, "surface has no requestable traits" end
    local admitted = capability_model.traits("mcp.surface", surface.access.traits)
    local requested_scope = capability_model.traits("mcp.surface", requested)
    if not admitted or not requested_scope or not capability_model.contains(admitted, requested_scope) then
        return nil, "trait is not requestable"
    end
    local allowed: {string} = {}
    local selectable: {[string]: boolean} = {}
    for _, id in ipairs(surface.allowed_traits) do
        allowed[#allowed + 1] = id
        selectable[id] = true
    end
    for _, id in ipairs(requested) do
        if not selectable[id] then
            allowed[#allowed + 1] = id
            selectable[id] = true
        end
    end
    local _, select_error = catalog.select(surface.catalog, surface.ceiling, surface.base_tools, allowed, requested)
    if select_error then return nil, select_error end
    local copied_access: Access = {policy = surface.access.policy, traits = {}}
    for _, id in ipairs(surface.access.traits) do copied_access.traits[#copied_access.traits + 1] = id end
    return {authority_grant_id = surface.authority_grant_id,resource_grants = surface.resource_grants, profile = surface.profile, catalog = surface.catalog, ceiling = surface.ceiling, base_tools = surface.base_tools,
        allowed_traits = allowed, fixed_context = surface.fixed_context, dynamic_keys = surface.dynamic_keys,
        access = copied_access, app_tools = surface.app_tools}, nil
end

-- unlisted returns the declarations of application traits the catalog
-- carries but the profile does not offer. A trait that listens or hooks needs
-- its own approval of those events and is never unlisted.
function M.unlisted(surface: Surface, trait_ids: unknown): ({catalog.Trait}?, string?)
    local requested, request_error = bounds.ids(trait_ids, true)
    if not requested then return nil, request_error end
    if not surface.access then return nil, "surface has no requestable traits" end
    local found: {catalog.Trait} = {}
    for _, id in ipairs(requested) do
        if bounds.member(id, surface.access.traits) then return nil, "trait is already requestable: " .. id end
        local declared: catalog.Trait? = nil
        for _, trait in ipairs(surface.catalog.traits) do
            if trait.id == id then declared = trait end
        end
        if not declared or declared.application_ref == nil then return nil, "trait is not requestable" end
        if agent_trait.extension(declared) then return nil, "trait listens or hooks and needs its own approval: " .. id end
        found[#found + 1] = declared
    end
    return found, nil
end

-- admit returns a copied surface that offers the unlisted application traits
-- as requestable and grants them. Only a person's decision on a request
-- for these exact traits may call it.
function M.admit(surface: Surface, trait_ids: unknown): (Surface?, string?)
    local requested, request_error = bounds.ids(trait_ids, true)
    if not requested then return nil, request_error end
    local access = surface.access
    if not access then return nil, "surface has no requestable traits" end
    local missing: {string} = {}
    for _, id in ipairs(requested) do
        if not bounds.member(id, access.traits) then missing[#missing + 1] = id end
    end
    local widened_traits: {string} = {}
    for _, id in ipairs(access.traits) do widened_traits[#widened_traits + 1] = id end
    if #missing > 0 then
        local _, unlisted_error = M.unlisted(surface, missing)
        if unlisted_error then return nil, unlisted_error end
        for _, id in ipairs(missing) do widened_traits[#widened_traits + 1] = id end
    end
    local widened: Surface = {authority_grant_id = surface.authority_grant_id, resource_grants = surface.resource_grants, profile = surface.profile,
        catalog = surface.catalog, ceiling = surface.ceiling, base_tools = surface.base_tools, allowed_traits = surface.allowed_traits,
        fixed_context = surface.fixed_context, dynamic_keys = surface.dynamic_keys, access = {policy = access.policy, traits = widened_traits},
        app_tools = surface.app_tools}
    return M.grant(widened, requested)
end

function M.select(surface: Surface, active_value: unknown, dynamic: unknown): (Selection?, string?, {catalog.Tool}?, context.Values?)
    local active, active_error = bounds.ids(active_value, true)
    if not active then return nil, active_error, nil, nil end
    local tools, tools_error = catalog.select(surface.catalog, surface.ceiling, surface.base_tools, surface.allowed_traits, active)
    if not tools then return nil, tools_error, nil, nil end
    local values, value_error = context.decode(dynamic)
    if not values then return nil, value_error, nil, nil end
    local merged, merge_error = context.compose(surface.fixed_context, values, surface.dynamic_keys)
    if not merged then return nil, merge_error, nil, nil end
    return {active = active, context = values}, nil, tools, merged
end
return M

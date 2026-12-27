-- SPDX-License-Identifier: MIT
-- Single installation authority: reads host ceilings from src/gov/_index.yaml,
-- enforces every rule over typed EntryFacts, and produces a Review or Refusal.
local registry = require("registry")
local hash = require("hash")
local json = require("json")
local time = require("time")
local bounds = require("bounds")
local canonical = require("canonical")
local artifact = require("artifact")
local kernel = require("kernel_manifest")
local hub_expand = require("hub_expand")
local capabilities = require("capabilities")
local capability_model = require("capability_model")
local policy_groups = require("policy_groups")
local incoming = require("incoming")
local driver_resolver = require("driver_resolver")
local cred_format = require("cred_format")
local agent_tool = require("agent_tool")
local requirements = require("requirements")
local entry_facts = require("entry_facts")
local store = require("store")
local hive_operations = require("hive_operations")
local broad_authority = require("broad")

local namespace_of, identity_claims = entry_facts.namespace_of, entry_facts.identity_claims

local M = {}

M.ACTIVATION_PROFILES_ID = "bee.gov:activation_profiles"
M.PROTECTED_KERNEL_ID = kernel.PROTECTED_KERNEL_ID
M.PROTECTED_KERNEL_TYPE = kernel.PROTECTED_KERNEL_TYPE
M.KERNEL_DECLARATION = kernel.KERNEL_DECLARATION
M.DRIVER_OWNER_PREFIX = "bee.gov.drivers:"
M.APP_OWNER_PREFIX = "bee.gov.apps:"
M.HUB_OWNER_PREFIX = "bee.packages:"
M.REVIEW_VERSION = 1
-- Libraries belong to the node, so their install slots name no workspace.
M.LIBRARY_WORKSPACE = "hub"

M.CONFIG_OBJECTS = {
    ["function.lua"] = {imports = true, security = true, pool = true},
    ["library.lua"] = {imports = true},
    ["process.lua"] = {imports = true, security = true},
    ["workflow.lua"] = {imports = true},
} :: {[string]: {[string]: boolean}}

type Object = {[string]: unknown}
type Refusal = entry_facts.Refusal
type Slot = {workspace: string, name: string}
type Database = {name: string, id: string, path: string}
type Policy = entry_facts.Policy
type Binding = entry_facts.Binding
type Requirement = {id: string, entry: string, path: string, value: unknown, kind: string?, configuration: boolean?}
type Migration = entry_facts.Migration
type Dependency = {component: string, version: string, digest: string}
type Folder = {id: string, root: string, subpath: string, access: "read" | "write" | "watch"}
type CapabilitySummary = {
    capability: string, parameters: {[string]: string | {string}}, reason: string,
    text: string, confirm: string, catalog_revision: integer, template_revision: integer,
}
type Profile = {
    id: string, slot: Slot, owner: string, component: string,
    kinds: {string}, modules: {string}, types: {string}, names: {string},
    policies: {Policy}, databases: {Database}, folders: {Folder},
    approval_policy: string, super_edit: boolean?, hive: boolean?,
    expires_at: string?, auto_start: boolean?, subject: "app" | "driver" | "self_edit" | "library",
    workspace_folder: Object?, launch_fields: Object?, broad: Object?, reserved: {[string]: boolean}?,
}
type Follow = boolean
type EntryFacts = entry_facts.EntryFacts
type Review = {
    version: integer, slot: Slot, owner: string, artifact: string,
    title: string, origin: artifact.Origin, profile: string,
    policies: {Policy}, bindings: {Binding}, requirements: {Requirement},
    databases: {Database}, folders: {Folder}, migrations: {Migration},
    dependencies: {Dependency}, capabilities: {CapabilitySummary},
    applications: {string}, drivers: {string}, roles: {string},
    commands: {string}, replaces: {string}?, executables: {string}?,
    tools: {[string]: string}?, capability_lines: {string}?, follow: Follow?,
    starts: {string}?, broad: {broad_authority.Item}?, reads: {string}?,
}
type LinkedPackage = {component: string, version: string, digest: string, entries: {artifact.Entry},
    dependencies: {{component: string, parameters: {requirements.Parameter}}}?, requirements: requirements.Result?}
type ProtectedManifest = kernel.ProtectedManifest
type DriverLogin = {provider: string, format: string, path: string}

M.refusal = entry_facts.refusal

local function set_of(list: {string}?): {[string]: boolean}
    local s: {[string]: boolean} = {}
    for _, v in ipairs(list or {}) do s[v] = true end
    return s
end

local function owner_name(package: string): string
    return package == "" and "Bee" or package
end

M.protected_kernel_decode = kernel.decode
M.protected_kernel_build = kernel.build
M.protected_kernel_names = kernel.names
M.protected_kernel_opened = kernel.opened
M.protected_kernel_area = kernel.area
M.protected_kernel_opened_areas = kernel.opened_areas

function M.driver_bindings(entries: {Object}): ({string}?, string?)
    local bindings = driver_resolver.driver_refs(entries)
    if #bindings > 64 then return nil, "approved driver bindings exceed their bound" end
    return bindings, nil
end

function M.driver_logins(entries: {Object}): ({DriverLogin}?, string?)
    local logins: {DriverLogin} = {}
    local seen: {[string]: boolean} = {}
    for _, e in ipairs(entries) do
        local meta = bounds.object(e.meta)
        if meta and meta.type == "bee.credential_format" then
            local id, prov = bounds.id(e.id), bounds.id(meta.provider)
            local dec = cred_format.decode(e.data)
            local path = dec and dec.file and dec.file.path or nil
            if e.kind ~= "registry.entry" or not id or not prov or not path or seen[prov] then
                return nil, "approved driver login format is invalid"
            end
            seen[prov] = true
            logins[#logins + 1] = {provider = prov, format = id, path = path}
        end
    end
    table.sort(logins, function(a: DriverLogin, b: DriverLogin): boolean return a.provider < b.provider end)
    return logins, nil
end

-- driver_reads is what a driver reads in the person's home folder: the login
-- its credential format names and the hook files its CLI writes. Both lie under
-- the provider home its CLI descriptor declares and reach no other provider's
-- login. logins are the login files the host's own formats name.
function M.driver_reads(entries: {Object}, logins: {string}): ({string}?, Refusal?)
    local homes: {[string]: {string}} = {}
    local wanted: {{id: string, provider: string, path: string, words: string}} = {}
    for _, e in ipairs(entries) do
        local meta, data = bounds.object(e.meta) or {}, bounds.object(e.data) or {}
        local id = tostring(e.id)
        if meta.type == "bee.driver.cli_descriptor" then
            local provider, home = tostring(data.provider), bounds.object(data.provider_home) or {}
            local named: {unknown} = {home.directory}
            for _, raw in ipairs(bounds.array(home.extra_variables or {}, 8) or {}) do named[#named + 1] = (bounds.object(raw) or {}).directory end
            homes[provider] = homes[provider] or {}
            for _, raw in pairs(named) do
                local directory = cred_format.path(raw)
                if not directory then return nil, M.refusal("DRIVER_INVALID", id, "provider home directory is not a folder under the person's home") end
                table.insert(homes[provider], directory)
            end
            for _, raw in ipairs(bounds.array(data.hook_files or {}, 8) or {}) do
                wanted[#wanted + 1] = {id = id, provider = provider, path = tostring(raw), words = "hook files under ~/" .. tostring(raw)}
            end
        elseif meta.type == "bee.credential_format" then
            local format = cred_format.decode(data)
            local path = format and format.file and format.file.path or nil
            if path then wanted[#wanted + 1] = {id = id, provider = tostring(meta.provider), path = path, words = "the login ~/" .. path} end
        end
    end
    local reads: {string} = {}
    for _, item in ipairs(wanted) do
        local under = false
        for _, directory in ipairs(homes[item.provider] or {}) do
            if item.path:sub(1, #directory + 1) == directory .. "/" then under = true end
        end
        if not under or cred_format.path(item.path) ~= item.path then
            return nil, M.refusal("AUTHORITY_DENIED", item.id, "driver reads " .. item.path .. ", outside the provider home its CLI descriptor declares",
                "keep it under provider_home.directory of the driver's CLI descriptor")
        end
        for _, login in ipairs(logins) do
            if login == item.path or login:sub(1, #item.path + 1) == item.path .. "/" then
                return nil, M.refusal("AUTHORITY_DENIED", item.id, "driver reads " .. login .. ", the login of another provider", "name the driver's own files")
            end
        end
        reads[#reads + 1] = item.words
    end
    table.sort(reads)
    return reads, nil
end

-- content is what an artifact installs: its entries with every requirement's
-- value written into the entries it targets. Admission judges it and
-- materialization applies it, so no value arrives after the judgement.
function M.content(art: artifact.Artifact): ({artifact.Entry}?, Refusal?)
    local entries, entries_err = artifact.entries(art)
    if not entries then return nil, entries_err end
    local selected, invalid = requirements.read(entries, {})
    if selected and #selected.missing > 0 then
        return nil, M.refusal("REQUIREMENT_VALUE", selected.missing[1], "requirement has no value", "give the requirement a default")
    end
    local linked = nil
    if selected then linked, invalid = requirements.linked(entries, selected) end
    if not linked then return nil, M.refusal("REQUIREMENT_INVALID", nil, invalid or "requirements cannot be applied", "fix the requirement") end
    return linked :: {artifact.Entry}, nil
end

-- Profile selection from host ceilings in src/gov/_index.yaml (by exact ID).
local function valid_slot_name(name: string): boolean
    return #name > 0 and #name <= 120 and not name:find("%c")
end

function M.overlay_owner(workspace: string, slot_name: string): (string?, string?)
    if slot_name:sub(1, 4) == "hub:" then
        local comp = slot_name:sub(5)
        if not comp:match("^[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_.-]*$") then return nil, "invalid Hub component slot" end
        return M.HUB_OWNER_PREFIX .. workspace .. "." .. comp:gsub("/", "."), nil
    elseif slot_name:sub(1, 7) == "driver." then
        local dname = slot_name:sub(8)
        if #dname > 40 or not dname:match("^[a-z][a-z0-9]*$") then return nil, "invalid driver slot name" end
        return M.DRIVER_OWNER_PREFIX .. workspace .. "." .. dname, nil
    else
        if #slot_name > 48 or not slot_name:match("^[a-z][a-z0-9]*$") then return nil, "invalid application slot name" end
        return M.APP_OWNER_PREFIX .. workspace .. "." .. slot_name, nil
    end
end

-- library_slot is the install slot of a library and its owner.
function M.library_slot(component: string): (Slot, string)
    return {workspace = M.LIBRARY_WORKSPACE, name = "hub:" .. component}, M.HUB_OWNER_PREFIX .. component
end

-- library_database is the database the host keeps for a library.
function M.library_database(component: string): Database
    local _, owner = M.library_slot(component)
    local entry, problem = capabilities.library_database(owner)
    if not entry then error(problem or "library database identity") end
    return {name = "library", id = tostring(entry.id), path = tostring((bounds.object(entry.data) or {}).file)}
end

function M.resolve_owner(slot: Slot, rev_a: Object?, rev_b: Object?): string?
    local owner = M.overlay_owner(slot.workspace, slot.name)
    if owner then return owner end
    if rev_a and bounds.id(rev_a.owner) then return bounds.id(rev_a.owner) end
    if rev_b and bounds.id(rev_b.owner) then return bounds.id(rev_b.owner) end
    return nil
end

type Ceiling = {rule: Object, kinds: {string}, modules: {string}, types: {string}, approval_policy: string, hive: boolean}

type Lists = {kinds: {string}, modules: {string}, types: {string}, namespaces: {string}, reserved_namespaces: {string}}

-- A host list decodes whole or the profile is refused.
local function host_lists(raw: Object, label: string): (Lists?, Refusal?)
    local lists: Lists = {kinds = {}, modules = {}, types = {}, namespaces = {}, reserved_namespaces = {}}
    for field in pairs(lists) do
        local list, err = bounds.ids(raw[field] == nil and {} or raw[field], true)
        if not list then
            return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority is malformed (" .. label .. "." .. field .. "): " .. tostring(err))
        end
        (lists :: {[string]: {string}})[field] = list
    end
    return lists, nil
end

local function ceiling_of(data: Object, name: string, target: string): (Ceiling?, Refusal?)
    if data[name] == nil then return nil, M.refusal("DENIED", target, "host admits no " .. name:gsub("_", " ")) end
    local rule = bounds.object(data[name])
    local policy = rule and bounds.id(rule.approval_policy == nil and "workspace-application-delivery" or rule.approval_policy) or nil
    if not rule or not policy or (rule.hive ~= nil and type(rule.hive) ~= "boolean") then
        return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority is malformed (" .. name .. ")")
    end
    local lists, err = host_lists(rule, name)
    if not lists then return nil, err end
    return {rule = rule, kinds = lists.kinds, modules = lists.modules, types = lists.types, approval_policy = policy, hive = rule.hive == true}, nil
end

local function make_profile(id: string, slot: Slot, owner: string, component: string, ceiling: Ceiling, names: {string},
    subject: "app" | "driver" | "self_edit" | "library", folder: Object?): Profile
    return {id = id, slot = slot, owner = owner, component = component, kinds = ceiling.kinds, modules = ceiling.modules,
        types = ceiling.types, names = names, policies = {}, databases = {}, folders = {}, approval_policy = ceiling.approval_policy,
        super_edit = false, hive = ceiling.hive, auto_start = false, subject = subject, workspace_folder = folder,
        launch_fields = bounds.object(ceiling.rule.launch_fields)}
end

function M.profile_for(workspace: string, slot_name: string, source_node: string, opts: {workspace_folder: Object?, local_node: string?}?): (Profile?, Refusal?)
    if not bounds.id(workspace) or not valid_slot_name(slot_name) or not bounds.id(source_node) then
        return nil, M.refusal("INVALID", slot_name, "workspace, slot name, and source node must be valid identifiers")
    end
    local entry = registry.get(M.ACTIVATION_PROFILES_ID)
    local data = entry and bounds.object(entry.data) or nil
    if not data then return nil, M.refusal("UNAVAILABLE", M.ACTIVATION_PROFILES_ID, "host activation profiles are unavailable") end
    local cfg = opts or {}
    local slot: Slot = {workspace = workspace, name = slot_name}
    local local_node = source_node
    if cfg.local_node ~= nil then
        local checked = bounds.id(cfg.local_node)
        if not checked then return nil, M.refusal("INVALID", slot_name, "local node identity is malformed") end
        local_node = checked
    end

    -- Check explicit profiles (including time-bounded super-edit profiles).
    local explicit: {unknown} = {}
    if data.profiles ~= nil then
        local parsed, perr = bounds.array(data.profiles, 64)
        if not parsed then return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles list is malformed: " .. tostring(perr)) end
        explicit = parsed
    end
    for _, raw_p in ipairs(explicit) do
        local p = bounds.object(raw_p)
        if not p then return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "explicit activation profile entry is malformed") end
        if p.workspace_id == workspace and p.source_workspace == slot_name and p.source_node == source_node then
            if p.expires_at ~= nil then
                if type(p.expires_at) ~= "string" then return nil, M.refusal("INVALID", slot_name, "explicit activation profile expiry is malformed") end
                local parsed = time.parse("2006-01-02T15:04:05.000Z07:00", p.expires_at :: string)
                if not parsed or not parsed:after(time.now()) then
                    return nil, M.refusal("EXPIRED", slot_name, "edit mode profile for " .. slot_name .. " has expired", "re-enable Edit mode in Settings")
                end
            end
            local allow = bounds.object(p.allow)
            if not allow then return nil, M.refusal("INVALID", slot_name, "explicit activation profile allow section is malformed") end
            local lists, invalid = host_lists(allow, "profile")
            if not lists then return nil, invalid end
            local owner, comp, apol = bounds.id(p.overlay_owner), bounds.text(p.component, 160), bounds.id(p.approval_policy)
            if not owner or not comp or not apol then return nil, M.refusal("INVALID", slot_name, "explicit activation profile is malformed") end
            local expires = p.expires_at :: string?
            local profile = make_profile("profile:" .. owner, slot, owner, comp, {rule = {}, kinds = lists.kinds, modules = lists.modules,
                types = lists.types, approval_policy = apol, hive = false}, lists.namespaces, expires and "self_edit" or "app", cfg.workspace_folder)
            profile.super_edit, profile.expires_at, profile.auto_start = expires ~= nil, expires, allow.auto_start == true
            return profile, nil
        end
    end

    -- Driver slot: driver.<name>
    if slot_name:sub(1, 7) == "driver." then
        local ceiling, denied = ceiling_of(data, "workspace_drivers", slot_name)
        if not ceiling then return nil, denied end
        if source_node ~= local_node and not ceiling.hive then return nil, M.refusal("DENIED", slot_name, "remote drivers are not admitted on this host") end
        local owner, oerr = M.overlay_owner(workspace, slot_name)
        if not owner then return nil, M.refusal("INVALID", slot_name, oerr or "invalid driver name") end
        local base_ns = "bee." .. slot_name
        local names: {string} = {base_ns}
        for _, part in ipairs({"binding", "descriptor", "profiles", "security", "types", "credentials"}) do names[#names + 1] = base_ns .. "." .. part end
        return make_profile("workspace_drivers:" .. slot_name:sub(8), slot, owner, base_ns, ceiling, names, "driver", cfg.workspace_folder), nil
    end

    -- Application slot (local, hive-shared, or Hub governed app hub:<owner>/<name>).
    local ceiling, denied = ceiling_of(data, "workspace_applications", slot_name)
    if not ceiling then return nil, denied end
    if slot_name:sub(1, 4) == "hub:" then
        if source_node ~= local_node then return nil, M.refusal("DENIED", slot_name, "Hub applications install from this node's Hub catalog") end
        local comp = slot_name:sub(5)
        local owner, oerr = M.overlay_owner(workspace, slot_name)
        if not owner then return nil, M.refusal("INVALID", slot_name, oerr or "invalid Hub component") end
        local profile = make_profile("hub_application:" .. comp, slot, owner, comp, ceiling, {"app." .. (comp:match("/(.+)$") or comp)}, "app", cfg.workspace_folder)
        profile.hive = false
        return profile, nil
    end

    if source_node ~= local_node and not ceiling.hive then return nil, M.refusal("DENIED", slot_name, "remote applications are not admitted on this host") end
    local owner, oerr = M.overlay_owner(workspace, slot_name)
    if not owner then
        if slot_name:find(".", 1, true) and slot_name:match("^[a-z][a-z0-9_.]*$") then
            local snap = registry.snapshot()
            local state = snap and snap:state() or nil
            local manifest = state and kernel.build(state.entries) or nil
            if manifest then
                local area = kernel.area(manifest, slot_name)
                if area == "protected" then
                    return nil, M.refusal("PROTECTED_KERNEL", slot_name,
                        slot_name .. " is part of Bee's protected kernel; no overlay or edit grant can change it",
                        "only a Bee update changes it; Edit mode in Bee Settings opens only " .. table.concat(kernel.opened_areas(manifest), ", "))
                elseif area == "opened" then
                    return nil, M.refusal("BLOCKED", slot_name,
                        slot_name .. " has no active edit grant in this workspace",
                        "the person enables Edit mode for it in Bee Settings, then deliver this overlay again")
                end
            end
        end
        return nil, M.refusal("INVALID", slot_name, oerr or "invalid application slot")
    end
    local root_ns = "app." .. slot_name
    return make_profile("workspace_applications:" .. slot_name, slot, owner, root_ns, ceiling, {root_ns}, "app", cfg.workspace_folder), nil
end

local OWN_DATABASE = "name the database with a requirement and give it no value; Bee binds it to a database of this library alone"

local MODULE_REMEDIES: {[string]: string} = {
    registry = "No app capability grants this change. Next step: remove registry from data.modules. For installed components, use the agent's components tool with operation installed (its host policy grants bee.hub.read). Apps can request hub.manage for Hub reads and changes; no read-only app capability exists",
    env = "No app capability grants this change. Next step: remove env from data.modules; request workspace.files.read for a bounded workspace folder or app.database for an isolated app database",
    security = "No app capability grants this change. Next step: remove security from data.modules; list the needed capability in the application's meta.application.capabilities and let the host assign the app's identity and policies",
}

local function namespace_admitted(ns: string, allowed_names: {string}, super_edit: boolean): boolean
    for _, allowed in ipairs(allowed_names) do
        if ns == allowed then return true end
        if not super_edit and ns:sub(1, #allowed + 1) == allowed .. "." then return true end
    end
    return false
end

-- THE SINGLE ADMISSION AUTHORITY: admission(artifact, profile) -> Review | Refusal.
function M.admission(art: artifact.Artifact, profile: Profile, opts: {
    check_source: boolean?, snapshot: registry.Snapshot?, dependencies: {Dependency}?,
    workspace_folder: Object?, check_folder: ((string, string) -> boolean)?, resident: {unknown}?, entries: {artifact.Entry}?,
}?): (Review?, Refusal?)
    local cfg = opts or {}
    local entries, entries_err = cfg.entries, nil
    if not entries then entries, entries_err = M.content(art) end
    if not entries then return nil, entries_err end

    -- Read live host registry state for protected kernel & collision checks.
    local snap = cfg.snapshot or registry.snapshot()
    local state = cfg.resident and {entries = cfg.resident} or (snap and snap:state()) or nil
    local base_entries: {[string]: {id: string, kind: string, package: string}} = {}
    local ns_owner: {[string]: string}, contested: {[string]: string} = {}, {}
    local raw_by_id: {[string]: Object} = {}
    local installed: {[string]: boolean} = {}
    local members: {[string]: {string}} = {}
    local host_claims: {[string]: string} = {}
    local host_logins: {string} = {}
    local installed_overlay_ids: {[string]: boolean} = {}
    if snap and not cfg.resident then
        local ov = registry.overlay(profile.owner)
        local ov_rows = ov and ov:entries() or {}
        for _, r in ipairs(ov_rows or {}) do
            local o = bounds.object(r)
            if o and type(o.id) == "string" then installed_overlay_ids[o.id :: string] = true end
        end
    end
    if state and type(state.entries) == "table" then
        for _, raw in ipairs(state.entries :: {unknown}) do
            local e = bounds.object(raw)
            local id = e and bounds.id(e.id) or nil
            if e and id then
                if not installed_overlay_ids[id] then
                    local prov = bounds.object(e.registry)
                    local pkg = prov and type(prov.owner) == "string" and (prov.owner :: string) or ""
                    base_entries[id] = {id = id, kind = tostring(e.kind), package = pkg}
                    local ns, held = namespace_of(id), ns_owner[namespace_of(id)]
                    if held and held ~= pkg then contested[ns] = owner_name(held) .. " and " .. owner_name(pkg) end
                    ns_owner[ns] = pkg
                    raw_by_id[id], installed[pkg] = e, true
                    local data = bounds.object(e.data) or {}
                    for _, claim in ipairs(identity_claims(bounds.object(e.meta) or {}, data)) do host_claims[claim] = pkg end
                    local format = (bounds.object(e.meta) or {}).type == "bee.credential_format" and cred_format.decode(data) or nil
                    if format and format.file then host_logins[#host_logins + 1] = format.file.path end
                    if policy_groups.KINDS[tostring(e.kind)] then
                        for _, group in ipairs(policy_groups.groups(id, data)) do
                            members[group] = members[group] or {}
                            table.insert(members[group], id)
                        end
                    end
                end
            end
        end
    end

    -- Build protected kernel & transitive dependency closure.
    local manifest, _, manifest_err = kernel.build(state and state.entries or {})
    if not manifest then return nil, M.refusal("UNAVAILABLE", M.PROTECTED_KERNEL_ID, manifest_err or "protected kernel is unavailable") end
    local kernel_names = set_of(manifest.entries)
    local kernel_set: {[string]: boolean} = {}
    local pending: {string} = {}
    local allowed_ns_set = set_of(profile.names)
    local function protect(id: string)
        if kernel_set[id] then return end
        local ns = namespace_of(id)
        if profile.super_edit == true and allowed_ns_set[ns] and kernel.opened(manifest, id)
            and not kernel_names[id] then return end
        kernel_set[id] = true
        pending[#pending + 1] = id
    end
    for _, id in ipairs(manifest.entries) do protect(id) end
    while #pending > 0 do
        local id = pending[#pending]; pending[#pending] = nil
        local item = raw_by_id[id]
        if item and kernel.follows(tostring(item.kind)) then
            for _, ref in ipairs(kernel.references(item, members)) do protect(ref) end
        end
    end

    -- Decode capability catalog and extract application capability requests.
    local raw_cat = snap and snap:get("bee.capability:catalog") or registry.get("bee.capability:catalog")
    local vocabulary, voc_err = capability_model.decode(raw_cat)
    if not vocabulary then return nil, M.refusal("UNAVAILABLE", "bee.capability:catalog", voc_err or "capability catalog unavailable") end

    local cap_reqs, cap_err, unlocked_mods = capabilities.extract_requests(vocabulary, entries, profile.component, function(id: string): Object?
        local found = snap and snap:get(id) or registry.get(id)
        return bounds.object(found)
    end)
    if not cap_reqs then
        return nil, M.refusal("CAPABILITY_REQUEST_DENIED", profile.slot.name, cap_err or "invalid capability request",
            "fix meta.application.capabilities; read docs/app_capabilities")
    end

    local kind_set = set_of(profile.kinds)
    local type_set = set_of(profile.types)
    local mod_set = set_of(profile.modules)
    for _, m in ipairs(unlocked_mods or {}) do mod_set[m] = true end
    local pol_ceiling: {[string]: boolean} = {}
    for _, p in ipairs(profile.policies) do pol_ceiling[p.id] = true end

    -- Decode every entry ONCE into EntryFacts.
    local facts_list: {EntryFacts} = {}
    local by_id: {[string]: EntryFacts} = {}
    local own_namespaces: {[string]: boolean} = {}
    local applications: {string} = {}
    local replaces: {string} = {}
    local tool_aliases: {[string]: string} = {}

    for _, entry in ipairs(entries) do
        local facts, ferr = entry_facts.read(entry, profile.component, cfg.check_source)
        if not facts then return nil, ferr end
        facts_list[#facts_list + 1] = facts
        by_id[facts.id] = facts
        local ns = namespace_of(facts.id)
        own_namespaces[ns] = true
        if facts.meta_type == "bee.application" then
            if facts.kind ~= "process.lua" then
                return nil, M.refusal("APPLICATION_COUNT", facts.id, "application has kind " .. facts.kind .. "; an application is a process.lua entry",
                    "declare the application as one process.lua entry")
            end
            applications[#applications + 1] = facts.id
        end
        if facts.kind == "function.lua" and facts.meta_type == agent_tool.TYPE then
            local tool = agent_tool.application(facts.id, entry)
            if tool then tool_aliases[facts.id] = tool.alias end
        end
    end

    -- Protected kernel check runs before namespace collision so kernel edits always report PROTECTED_KERNEL.
    for _, f in ipairs(facts_list) do
        if kernel_set[f.id] then
            return nil, M.refusal("PROTECTED_KERNEL", f.id, "entry is a protected kernel definition or dependency",
                "put the app in its own app.<overlay> namespace")
        end
    end

    -- Check namespace collisions with existing host entries.
    local shared_ns: {[string]: boolean} = {}
    for id, existing in pairs(base_entries) do
        local ns = namespace_of(id)
        if own_namespaces[ns] and existing.package ~= profile.component then
            shared_ns[ns] = true
            if not (profile.super_edit == true and allowed_ns_set[ns]) then
                return nil, M.refusal("NAMESPACE_COLLISION", id, "namespace " .. ns .. " belongs to another package",
                    "choose a namespace not owned by another package")
            end
        end
    end

    -- The person installs one application: its capabilities, policies and
    -- database belong to that one identity.
    if profile.subject == "app" and #applications ~= 1 then
        local found = #applications == 0 and "declares no application" or "declares several applications: " .. table.concat(applications, ", ")
        return nil, M.refusal("APPLICATION_COUNT", profile.slot.name, "content " .. found,
            "declare exactly one process.lua entry with meta.type bee.application")
    end

    local function own_namespace(ns: string): boolean
        return own_namespaces[ns] == true and not shared_ns[ns]
    end
    -- holds reports whether an owner of the namespaces answers to the identity.
    local function holds(namespaces: {[string]: any}, identity: string): boolean
        for ns in pairs(namespaces) do
            if identity == ns or identity:sub(1, #ns + 1) == ns .. ":" or identity:sub(1, #ns + 1) == ns .. "." then return true end
        end
        return false
    end
    -- Broad authority is not refused to a library: the Review names each power
    -- of each entry and the person approves the list.
    local broad: {broad_authority.Item} = {}
    local stated: {[string]: boolean} = {}
    local function widen(f: EntryFacts, power: string, of: string?)
        local item: broad_authority.Item = {entry = f.id, kind = f.kind, power = power, of = of}
        local statement = broad_authority.statement(item)
        if not stated[statement] then stated[statement] = true; broad[#broad + 1] = item end
    end
    local powers = {modules = bounds.object(profile.broad and profile.broad.modules) or {}, kinds = bounds.object(profile.broad and profile.broad.kinds) or {}}
    local depends: {[string]: boolean} = {}

    local library = profile.subject == "library"
    -- A library keeps its data in the one database the host provides for it.
    local own_database = library and M.library_database(profile.component).id or nil
    -- foreign_database is the database of someone else a library's policy names.
    -- One that allows opening databases names its own or the package's; one that
    -- allows every action is broad authority, yet names no other database.
    local function foreign_database(policy: Policy): string?
        if policy.effect == "deny" then return nil end
        local opens, all = false, #policy.actions == 0
        for _, action in ipairs(policy.actions) do
            local prefix = action:match("^(.-)%*") or nil
            if action == "*" then all = true
            elseif action == "db.get" or (prefix and ("db.get"):sub(1, #prefix) == prefix) then opens = true end
        end
        if opens and #policy.resources == 0 then return "of anyone" end
        for _, resource in ipairs(policy.resources) do
            local held = base_entries[resource]
            local owned = resource == own_database or (not resource:find("*", 1, true) and holds(own_namespaces, resource))
            if not owned and (opens or (all and held ~= nil and held.kind:match("^db%.sql%.") ~= nil)) then return resource end
        end
        return nil
    end
    local own_logins: {[string]: boolean} = {}
    for _, entry in ipairs(library and entries or {}) do
        local component = entry.kind == "ns.dependency" and bounds.id((bounds.object(entry.data) or {}).component) or nil
        if component then depends[component] = installed[component] end
    end
    for _, f in ipairs(facts_list) do
        for _, claim in ipairs(f.claims) do
            local provider = claim:match("^login (.+)$")
            if provider then own_logins[provider .. "_login"] = true end
        end
    end

    -- Enforce all security rules over EntryFacts.
    local all_bindings: {Binding} = {}
    local all_requirements: {Requirement} = {}
    local all_migrations: {Migration} = {}

    for _, f in ipairs(facts_list) do
        local ns = namespace_of(f.id)
        if not namespace_admitted(ns, profile.names, profile.super_edit == true) then
            return nil, M.refusal("NAMESPACE_DENIED", f.id, "entry namespace " .. ns .. " is outside host profile",
                "use the admitted namespace for this slot")
        end
        if not kind_set[f.kind] and powers.kinds[f.kind] then
            if #f.reach == 0 then widen(f, tostring(powers.kinds[f.kind])) end
        elseif not kind_set[f.kind] then
            return nil, M.refusal("KIND_DENIED", f.id, "entry kind " .. f.kind .. " is outside host ceiling",
                "remove this entry or use admitted entry kinds")
        end
        if f.load_error then
            return nil, M.refusal("SOURCE_SYNTAX", f.id, f.load_error, "fix the Lua syntax error and freeze again")
        end
        if f.application_problem then
            return nil, M.refusal("APPLICATION_DESCRIPTOR", f.id, "the desktop cannot open this application: " .. f.application_problem,
                "fix meta.application and freeze again")
        end
        if f.application_unplaced and profile.subject == "app" then
            return nil, M.refusal("APPLICATION_MENU", f.id, "application names no menu",
                "list a bee.menu entry such as bee.shell:apps_menu in meta.application.menus")
        end
        -- Content names no identity of the host's or another owner's. A library
        -- runs as itself, and may join a group of a package it depends on.
        for _, actor in ipairs(f.actors) do
            local own = holds(own_namespaces, actor)
            if not library or actor == "" or (not own and (holds(ns_owner, actor) or holds(profile.reserved or {}, actor))) then
                return nil, M.refusal("SECURITY_DENIED", f.id, "content selects security.actor " .. actor, library
                    and "name an actor in the package's own namespace" or "remove security.actor; the host selects identity")
            end
            if not own then widen(f, "identity", actor) end
        end
        for _, group in ipairs(f.security_groups) do
            local owner = ns_owner[namespace_of(group)]
            if library and contested[namespace_of(group)] then
                return nil, M.refusal("NAMESPACE_COLLISION", f.id, "the group " .. group .. " has two owners, " .. contested[namespace_of(group)],
                    "remove one of the two packages")
            end
            local own = own_namespace(namespace_of(group))
            if not library or (not own and (not owner or not depends[owner] or holds(profile.reserved or {}, group))) then
                return nil, M.refusal("SECURITY_DENIED", f.id, "content selects security.groups " .. group, library
                    and "select only groups of the package or of a package it depends on" or "remove security.groups; the host selects identity")
            end
            if not own then widen(f, "group", group .. " of " .. owner) end
        end
        for _, pol in ipairs(f.policies) do
            local owned = by_id[pol]
            if not pol_ceiling[pol] and not (library and owned and policy_groups.KINDS[owned.kind]) then
                return nil, M.refusal("GRANT_DENIED", f.id, "unadmitted security policy " .. pol,
                    "remove direct policy reference and list a capability in meta.application.capabilities")
            end
        end
        for _, mod in ipairs(f.modules) do
            if not mod_set[mod] and powers.modules[mod] then widen(f, tostring(powers.modules[mod]))
            elseif not mod_set[mod] then
                local remedy = MODULE_REMEDIES[mod]
                    or ("No app capability grants this change. Next step: remove " .. mod .. " from data.modules and use the app SDK or an owner operation through an approved capability; read docs/app_capabilities")
                return nil, M.refusal("MODULE_DENIED", f.id, "unadmitted runtime module " .. mod, remedy)
            end
        end
        if f.auto_start and library then widen(f, "starts")
        elseif f.auto_start and profile.auto_start ~= true then
            return nil, M.refusal("AUTO_START_DENIED", f.id, "entry declares lifecycle.auto_start",
                "remove lifecycle.auto_start; view applications start when opened")
        end
        local wants_obj = M.CONFIG_OBJECTS[f.kind]
        if wants_obj then
            for _, field in ipairs(f.config_lists) do
                if wants_obj[field] then return nil, M.refusal("CONFIG_SHAPE", f.id, "field " .. field .. " must be an object, not a list") end
            end
            for _, field in ipairs(library and {} or f.config_empty) do
                if wants_obj[field] then return nil, M.refusal("CONFIG_SHAPE", f.id, "configuration field " .. field .. " is empty; omit it") end
            end
        end
        local allowed_fields = set_of(#f.launch_fields > 0 and bounds.ids((profile.launch_fields or {})[f.meta_type or ""], true) or nil)
        for _, field in ipairs(f.launch_fields) do
            if type_set[f.meta_type or ""] and not allowed_fields[field] then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "launch declaration sets " .. field .. ", which only the host decides", "remove " .. field)
            end
        end
        for _, ref in ipairs(f.launch_refs) do
            if not by_id[ref] then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "launch definition runs under foreign " .. ref, "name the package's own binding and launch policy")
            end
        end
        for _, login in ipairs(f.logins) do
            if not own_logins[login] then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "launch definition asks for login " .. login .. " of another provider",
                    "name <provider>_login of a credential format this package declares")
            end
        end
        -- A policy is narrow when each action is nobody else's and each
        -- resource is the package's own.
        if library and f.policy then
            local wide = #f.policy.actions == 0 or #f.policy.resources == 0
            for _, action in ipairs(f.policy.actions) do
                wide = wide or action:find("*", 1, true) ~= nil or (not holds(own_namespaces, action) and (holds(ns_owner, action) or holds(profile.reserved or {}, action)))
            end
            for _, resource in ipairs(f.policy.resources) do
                wide = wide or resource:find("*", 1, true) ~= nil or (resource ~= own_database and not holds(own_namespaces, resource))
            end
            local opened = foreign_database(f.policy)
            if opened then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "policy opens the database " .. opened .. ", not the library's own", OWN_DATABASE)
            end
            local actions, resources = table.concat(f.policy.actions, ", "), table.concat(f.policy.resources, ", ")
            if wide then
                local any, everything = actions == "" or actions == "*", resources == "" or resources == "*"
                local denies = f.policy.effect == "deny"
                if any and everything and not denies then widen(f, "anything")
                else widen(f, denies and "denies" or "allows", (any and "anything" or actions) .. " on " .. (everything and "everything" or resources)) end
            end
        end
        for _, item in ipairs(f.databases) do
            if not by_id[item.ref or ""] and (not library or item.ref ~= own_database) then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "entry keeps data in the database " .. item.of .. ", outside this package", OWN_DATABASE)
            end
        end
        for _, item in ipairs(f.reach) do
            if library and not by_id[item.ref or ""] then widen(f, item.power, item.of)
            elseif not by_id[item.ref or ""] then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "entry " .. broad_authority.phrase(item.power, item.of) .. ", outside this package", "name only entries of this package")
            end
        end
        for _, claim in ipairs(f.claims) do
            local holder = host_claims[claim]
            if holder and holder ~= profile.component then
                return nil, M.refusal("IDENTITY_DENIED", f.id, "takes " .. claim .. " held by " .. owner_name(holder),
                    "choose an identity of your own")
            end
        end
        local grp_refusal = policy_groups.refusal(f.id, f.groups, own_namespace)
        if grp_refusal then
            return nil, M.refusal("GROUP_DENIED", f.id, grp_refusal, "join only groups in the package's own namespaces")
        end
        -- A library may offer itself as the default of a contract its declared
        -- dependency owns; every other default is refused.
        local claimed = false
        for _, contract in ipairs(f.binding_defaults) do
            local held = base_entries[contract]
            if library and held and held.kind == "contract.definition" and depends[held.package] and not holds(profile.reserved or {}, contract) then
                widen(f, "provider", contract .. " from " .. held.package)
            else claimed = true end
        end
        local inc_problems = incoming.problems({
            meta_type = f.meta_type, command = f.command, application_ref = f.application_ref,
            role = f.role, binding_default = claimed,
        }, type_set, function(ref: string): boolean return by_id[ref] ~= nil end)
        if #inc_problems > 0 then
            return nil, M.refusal(inc_problems[1].code, f.id, inc_problems[1].message,
                "remove the disallowed declaration; read the authoring guide")
        end
        for _, b in ipairs(f.binding_methods) do
            local contract_entry = base_entries[b.contract]
            local is_driver_contract = profile.subject == "driver"
                and (b.contract == "bee.drivers:driver" or b.contract == "bee.drivers:locate_facet")
                and contract_entry ~= nil and contract_entry.kind == "contract.definition"
            local answers = by_id[b.contract] ~= nil or is_driver_contract
            if library and not answers and not set_of(f.binding_defaults)[b.contract] then widen(f, "contract", b.contract)
            elseif not library and not answers then
                return nil, M.refusal("BINDING_DENIED", f.id, "binding answers the foreign contract " .. b.contract, "bind only contracts owned by this package")
            end
            for _, target in ipairs(b.methods) do
                local target_entry = base_entries[target]
                local shared_driver_fn = is_driver_contract and target_entry ~= nil
                    and target_entry.kind == "function.lua" and contract_entry.package ~= ""
                    and target_entry.package == contract_entry.package
                if not by_id[target] and not shared_driver_fn then
                    return nil, M.refusal("BINDING_DENIED", f.id, "binding routes " .. b.contract .. " to foreign function " .. target,
                        "bind only functions owned by this package")
                end
            end
            all_bindings[#all_bindings + 1] = b
        end
        for _, target in ipairs(f.runs) do
            if not by_id[target] then
                return nil, M.refusal("BINDING_DENIED", f.id, f.kind .. " runs foreign entry " .. target, "run only entries owned by this package")
            end
        end
        for _, t in ipairs(f.targets) do
            if not by_id[t.entry] then
                return nil, M.refusal("REQUIREMENT_TARGET_DENIED", f.id, "requirement targets " .. t.entry .. ", outside this package",
                    "target only this package's own entries")
            end
            all_requirements[#all_requirements + 1] = {id = f.id, entry = t.entry, path = t.path, value = nil}
        end
        local existing = base_entries[f.id]
        if existing then
            if existing.kind ~= f.kind or (existing.package ~= profile.component and not (profile.super_edit == true and allowed_ns_set[ns])) then
                return nil, M.refusal("ENTRY_COLLISION", f.id, "entry collides with existing entry of another owner or kind",
                    "choose a non-conflicting entry id")
            end
            if profile.super_edit == true then replaces[#replaces + 1] = f.id end
        end
        for _, m in ipairs(f.migrations) do all_migrations[#all_migrations + 1] = m end
    end

    -- Realize capabilities into dedicated SQLite databases, folders, policies.
    local gen_policies: {Policy} = {}
    local databases: {Database} = {}
    local folders: {Folder} = {}
    local cap_summaries: {CapabilitySummary} = {}
    local cap_lines: {string} = {}
    local db_by_name: {[string]: Database} = {}

    if #cap_reqs > 0 then
        local app_id = applications[1]
        if not app_id then
            return nil, M.refusal("CAPABILITY_REQUEST_DENIED", profile.slot.name, "capabilities declared without a bee.application entry")
        end
        for _, req in ipairs(cap_reqs) do
            local folder = capabilities.folder_id(app_id, req.parameters.subpath)
            if folder and by_id[folder] then
                return nil, M.refusal("ENTRY_COLLISION", folder, "entry has the name of the folder a file capability approves", "rename that entry")
            end
        end
        local ws_folder = cfg.workspace_folder or profile.workspace_folder
        if capabilities.rooted(cap_reqs :: {unknown}) and not ws_folder then
            return nil, M.refusal("MISSING_FOLDER", profile.slot.name, "workspace folder is unavailable for file or process capability",
                "ensure the workspace folder exists")
        end
        local prop, perr = capabilities.propose(vocabulary, profile.owner, app_id, cap_reqs, ws_folder)
        if not prop then
            return nil, M.refusal("CAPABILITY_DENIED", app_id, perr or "capability proposal is invalid",
                "check capability parameters against docs/app_capabilities")
        end
        if #prop.volumes > 0 and ws_folder then
            local req_folders, rferr = capabilities.required_folders(ws_folder, prop.volumes)
            if not req_folders then return nil, M.refusal("CAPABILITY_DENIED", app_id, rferr or "invalid folder") end
            if cfg.check_folder then
                for _, rf in ipairs(req_folders) do
                    if not cfg.check_folder(rf.root_ref, rf.path) then
                        return nil, M.refusal("MISSING_FOLDER", rf.subpath, "folder " .. rf.subpath .. "/ is missing; restore it or remove the grant",
                            "restore folder " .. rf.subpath .. " in the workspace")
                    end
                end
            end
        end
        for _, p in ipairs(prop.policies) do gen_policies[#gen_policies + 1] = entry_facts.policy(p) end
        for _, db_entry in ipairs(prop.databases) do
            local ddata = bounds.object(db_entry.data) or {}
            local path = tostring(ddata.file or "")
            local name = ""
            for _, g in ipairs(prop.capabilities) do
                if g.capability == "app.database" and type(g.scope.name) == "string" then
                    local cid = capabilities.database_id(profile.owner, g.scope.name)
                    if cid == db_entry.id then name = g.scope.name :: string end
                end
            end
            local db_rec: Database = {name = name, id = tostring(db_entry.id), path = path}
            databases[#databases + 1] = db_rec
            db_by_name[name] = db_rec
        end
        for _, g in ipairs(prop.capabilities) do
            if g.capability:sub(1, 16) == "workspace.files." and type(g.scope.subpath) == "string" then
                local fid = assert(capabilities.folder_id(app_id, g.scope.subpath))
                local access: "read" | "write" | "watch" = g.capability == "workspace.files.write" and "write"
                    or (g.capability == "workspace.files.watch" and "watch" or "read")
                folders[#folders + 1] = {
                    id = fid,
                    root = ws_folder and tostring((ws_folder :: Object).root_ref or "") or "",
                    subpath = g.scope.subpath :: string,
                    access = access,
                }
            end
        end
        local rendered = capability_model.render(vocabulary, prop.capabilities) or {}
        for _, line in ipairs(rendered) do cap_lines[#cap_lines + 1] = line end
        for _, req in ipairs(cap_reqs) do
            local tmpl = assert(capability_model.template(vocabulary, req.capability))
            cap_summaries[#cap_summaries + 1] = {
                capability = req.capability, parameters = req.parameters, reason = req.reason,
                text = tmpl.text, confirm = tmpl.confirm,
                catalog_revision = req.catalog_revision, template_revision = req.template_revision,
            }
        end
    end

    -- Check migrations: strictly scoped to the app's own dedicated SQLite database(s).
    table.sort(all_migrations, function(a: Migration, b: Migration): boolean
        local ao = a.ordinal > 0 and a.ordinal or math.huge
        local bo = b.ordinal > 0 and b.ordinal or math.huge
        if ao ~= bo then return ao < bo end
        return a.id < b.id
    end)
    for idx, mig in ipairs(all_migrations) do mig.ordinal = idx end
    for _, mig in ipairs(all_migrations) do
        local db_rec = db_by_name[mig.database]
        if library then
            if mig.database ~= own_database then
                return nil, M.refusal("MIGRATION_TARGET_DENIED", mig.id, mig.database == "" and "migration names no database"
                    or "migration changes the database " .. mig.database .. "; a library changes only its own", OWN_DATABASE)
            end
        elseif not db_rec then
            return nil, M.refusal("MIGRATION_TARGET_DENIED", mig.id,
                "migration targets database '" .. mig.database .. "', which is not an admitted dedicated app.database",
                "declare capability app.database with parameters {name: " .. mig.database .. "} on the application")
        else
            mig.database = db_rec.name
            mig.database_id = db_rec.id
        end
    end
    if not library then
        -- A migration that ran keeps its body, and later versions keep it.
        local ran, ran_err = store.applied_migrations(profile.slot)
        if not ran then return nil, ran_err end
        local shipped: {[string]: string} = {}
        for _, mig in ipairs(all_migrations) do shipped[mig.id] = mig.checksum end
        for id, checksum in pairs(ran) do
            if not shipped[id] then
                return nil, M.refusal("APPLIED_MIGRATION_REMOVED", id, "content omits a migration that already ran on the application's database",
                    "keep every migration that ran and append new ones")
            elseif shipped[id] ~= checksum then
                return nil, M.refusal("APPLIED_MIGRATION_CHANGED", id, "content changes a migration that already ran on the application's database",
                    "restore the migration and append a new one")
            end
        end
    end

    -- Driver-specific admission rules.
    local drivers_list: {string}, reads: {string} = {}, {}
    if profile.subject == "driver" then
        local dbs, derr = M.driver_bindings(entries :: {Object})
        if not dbs then return nil, M.refusal("DRIVER_INVALID", profile.slot.name, derr or "driver definitions are invalid") end
        local logins, lerr = M.driver_logins(entries :: {Object})
        if not logins then return nil, M.refusal("DRIVER_INVALID", profile.slot.name, lerr or "driver credential format is invalid") end
        local listed, reads_refusal = M.driver_reads(entries :: {Object}, host_logins)
        if not listed then return nil, reads_refusal end
        drivers_list, reads = dbs, listed
    end

    -- The Review names every policy the content ships and every entry it starts.
    local starts: {string}, executables: {string}, listed: {[string]: boolean} = {}, {}, {}
    for _, f in ipairs(facts_list) do
        for _, path in ipairs(f.executables) do
            if not listed[path] then listed[path] = true; executables[#executables + 1] = path end
        end
        if f.policy then gen_policies[#gen_policies + 1] = f.policy end
        if f.auto_start then starts[#starts + 1] = f.id end
    end
    table.sort(starts); table.sort(executables)

    table.sort(applications); table.sort(drivers_list); table.sort(replaces)
    table.sort(databases, function(a: Database, b: Database): boolean return a.name < b.name end)
    table.sort(folders, function(a, b): boolean return a.id < b.id end)
    table.sort(gen_policies, function(a: Policy, b: Policy): boolean return a.id < b.id end)

    local review: Review = {
        version = M.REVIEW_VERSION,
        slot = {workspace = profile.slot.workspace, name = profile.slot.name},
        owner = profile.owner,
        artifact = art.digest,
        title = art.title,
        origin = {node = art.origin.node, component = art.origin.component, version = art.origin.version, maker = art.origin.maker},
        profile = profile.id,
        policies = gen_policies,
        bindings = all_bindings,
        requirements = all_requirements,
        databases = databases,
        folders = folders,
        migrations = all_migrations,
        dependencies = cfg.dependencies or {},
        capabilities = cap_summaries,
        applications = applications,
        drivers = drivers_list,
        roles = {},
        commands = {},
        replaces = #replaces > 0 and replaces or nil,
        executables = #executables > 0 and executables or nil,
        tools = next(tool_aliases) ~= nil and tool_aliases or nil,
        capability_lines = #cap_lines > 0 and cap_lines or nil,
        starts = #starts > 0 and starts or nil,
        broad = #broad > 0 and broad or nil,
        reads = #reads > 0 and reads or nil,
    }
    return review, nil
end

-- libraries admits every package of a Hub plan that changes, each as its own
-- owner beside the resident entries and the other packages, and returns the
-- broad authority the person approves. changes names what the plan does to
-- each component: content is judged beside what stays, and an installed
-- package is judged again when the request for root or an arriving package
-- gives it parameters, since the linker then rewrites it. A Bee release replaces the host itself:
-- it answers only for entries another owner holds.
function M.libraries(resident: {unknown}, packages: {LinkedPackage}, planned: {[string]: string}, root: string): ({broad_authority.Item}?, Refusal?)
    local host: Object = {}
    local owners: {[string]: string} = {}
    for _, raw in ipairs(resident) do
        local entry = bounds.object(raw)
        if not entry then return nil, M.refusal("INVALID", nil, "the registry holds an entry that is no object") end
        owners[tostring(entry.id)] = tostring((bounds.object(entry.registry) or {}).owner or "")
        if entry.id == M.ACTIVATION_PROFILES_ID then host = bounds.object(entry.data) or {} end
    end
    if root == "bee/bee" then
        for _, pkg in ipairs(packages) do
            for _, entry in ipairs(pkg.entries) do
                if owners[entry.id] and owners[entry.id] ~= pkg.component then
                    return nil, M.refusal("ENTRY_COLLISION", entry.id, "package would replace another owner's entry", "remove or rename the entry")
                end
            end
        end
        return {}, nil
    end
    local ceiling, denied = ceiling_of(host, "libraries", M.ACTIVATION_PROFILES_ID)
    if not ceiling then return nil, denied end
    local lists, invalid = host_lists(ceiling.rule, "libraries")
    if not lists then return nil, invalid end
    local reserved, broad: {broad_authority.Item} = set_of(lists.reserved_namespaces), {}
    local changes: {[string]: string}, given: {[string]: boolean} = {}, {}
    for component, change in pairs(planned) do changes[component] = component == root and change == "keep" and "update" or change end
    local function arrives(component: string): boolean return changes[component] == "install" or changes[component] == "update" end
    for _, pkg in ipairs(packages) do
        for _, edge in ipairs(arrives(pkg.component) and pkg.dependencies or {}) do
            for _, parameter in ipairs(edge.parameters) do
                given[parameter.name:find(":", 1, true) and parameter.name or edge.component .. ":" .. parameter.name] = true
            end
        end
    end
    for _, pkg in ipairs(packages) do
        for _, hole in ipairs(pkg.requirements and pkg.requirements.requirements or {}) do
            if given[hole.id] or given[pkg.component .. ":" .. (hole.id:match(":(.+)$") or "")] then changes[pkg.component] = "update" end
        end
    end
    for _, pkg in ipairs(packages) do
        if arrives(pkg.component) then
            local names: {string}, beside: {unknown} = {}, {}
            for _, entry in ipairs(pkg.entries) do
                local ns = namespace_of(entry.id)
                if not reserved[ns:match("^[^.]*") or ""] then names[#names + 1] = ns end
            end
            for _, raw in ipairs(resident) do
                local owner = owners[tostring((raw :: Object).id)] or ""
                if not arrives(owner) and changes[owner] ~= "remove" then beside[#beside + 1] = raw end
            end
            for _, other in ipairs(packages) do
                for _, entry in ipairs(other.component ~= pkg.component and arrives(other.component) and other.entries or {}) do
                    beside[#beside + 1] = {id = entry.id, kind = entry.kind, meta = entry.meta, data = entry.data, registry = {owner = other.component}}
                end
            end
            local exposure = hive_operations.validate(pkg.entries)
            if exposure then return nil, M.refusal("INVALID", pkg.component, exposure) end
            local slot, owner = M.library_slot(pkg.component)
            local profile = make_profile("libraries:" .. pkg.component, slot, owner,
                pkg.component, ceiling, names, "library", nil)
            profile.broad, profile.reserved = bounds.object(ceiling.rule.broad), reserved
            local review, refusal = M.admission({digest = pkg.digest, bytes = "", title = pkg.component,
                origin = {node = "hub", component = pkg.component, version = pkg.version, maker = "Hub"}}, profile, {resident = beside, entries = pkg.entries})
            if not review then return nil, refusal end
            for _, item in ipairs(review.broad or {}) do broad[#broad + 1] = item end
        end
    end
    table.sort(broad, function(a: broad_authority.Item, b: broad_authority.Item): boolean return broad_authority.statement(a) < broad_authority.statement(b) end)
    return broad, nil
end

-- Canonical encoding + digest for Review (ONLY artifact and approved Review get canonical bytes).
function M.encode_review(review: Review): (string?, string?, Refusal?)
    local bytes, enc_err = canonical.encode(review, 262144)
    if not bytes then return nil, nil, M.refusal("INVALID", nil, tostring(enc_err or "cannot encode review")) end
    local dig, dig_err = hash.sha256(bytes)
    if not dig then return nil, nil, M.refusal("INVALID", nil, tostring(dig_err or "cannot hash review")) end
    return bytes, dig, nil
end

local REVIEW_LISTS = {
    "policies", "bindings", "requirements", "databases", "folders",
    "migrations", "dependencies", "capabilities", "applications",
    "drivers", "roles", "commands",
}

function M.decode_review(raw: unknown): (Review?, Refusal?)
    local decoded: unknown = raw
    if type(raw) == "string" then
        local ok, parsed = pcall(json.decode, raw :: string)
        if not ok then return nil, M.refusal("INVALID", nil, "review record JSON is malformed") end
        decoded = parsed
    end
    local obj = bounds.object(decoded)
    local slot = obj and bounds.object(obj.slot) or nil
    if not obj or obj.version ~= M.REVIEW_VERSION or not bounds.digest_hex(obj.artifact)
        or not slot or not bounds.id(slot.workspace) or not bounds.id(slot.name)
        or not bounds.id(obj.owner) or not bounds.id(obj.profile) or not bounds.line(obj.title, 160) then
        return nil, M.refusal("INVALID", nil, "review record is malformed")
    end
    local valid_origin, oerr = artifact.decode_origin(obj.origin)
    if not valid_origin then return nil, oerr or M.refusal("INVALID", nil, "review origin is malformed") end
    for _, key in ipairs(REVIEW_LISTS) do
        if type(obj[key]) ~= "table" then
            return nil, M.refusal("INVALID", nil, "review field " .. key .. " is malformed")
        end
    end
    local db_ids_by_name: {[string]: string} = {}
    for _, raw_db in ipairs(obj.databases :: {unknown}) do
        local db = bounds.object(raw_db)
        if not db or not bounds.id(db.name) or not bounds.id(db.id) or type(db.path) ~= "string" then
            return nil, M.refusal("INVALID", nil, "review database entry is malformed")
        end
        db_ids_by_name[db.name :: string] = db.id :: string
    end
    for _, raw_mig in ipairs(obj.migrations :: {unknown}) do
        local mig = bounds.object(raw_mig)
        local ord = mig and bounds.integer(mig.ordinal) or nil
        if not mig or not bounds.id(mig.id) or not bounds.id(mig.database) or not ord or ord < 1 or type(mig.checksum) ~= "string" then
            return nil, M.refusal("INVALID", nil, "review migration entry is malformed")
        end
        if mig.database_id ~= nil then
            local resolved_id = bounds.id(mig.database_id)
            if not resolved_id or db_ids_by_name[mig.database :: string] ~= resolved_id then
                return nil, M.refusal("INVALID", nil, "review migration database identity does not match admitted database")
            end
        end
    end
    return obj :: Review, nil
end

function M.review_matches_slot(review: Review, slot: Slot, digest: string, owner: string?): boolean
    if review.slot.workspace ~= slot.workspace or review.slot.name ~= slot.name then return false end
    if review.artifact ~= digest then return false end
    if owner ~= nil and review.owner ~= owner then return false end
    return true
end

function M.review_equal(a: Review, b: Review): boolean
    local ab = canonical.encode(a, 262144)
    local bb = canonical.encode(b, 262144)
    return ab ~= nil and bb ~= nil and ab == bb
end

-- widens reports whether a version may do anything the installed one may not.
function M.widens(installed: Review, other: Review): boolean
    for _, field in ipairs({"policies", "bindings", "executables", "starts", "reads"}) do
        local held: {[string]: boolean} = {}
        for _, item in ipairs(((installed :: Object)[field] or {}) :: {unknown}) do held[canonical.encode(item) or ""] = true end
        for _, item in ipairs(((other :: Object)[field] or {}) :: {unknown}) do
            if not held[canonical.encode(item) or ""] then return true end
        end
    end
    return false
end

M.hub_configuration = hub_expand.configuration
-- read_hub reads a package as this node would install it.
function M.read_hub(root: hub_expand.Edge, local_node: string?): (hub_expand.HubExpanded?, string?, hub_expand.HubConfig?)
    return hub_expand.read(root, local_node, function(component: string): string return M.library_database(component).id end)
end

return M

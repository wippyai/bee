-- SPDX-License-Identifier: MIT
-- Single installation authority: decodes runtime entry data once into typed
-- EntryFacts, reads host ceilings from src/gov/_index.yaml, enforces all
-- security and structural rules, and produces a normalized Review or Refusal.
local registry = require("registry")
local hash = require("hash")
local json = require("json")
local funcs = require("funcs")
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
local store = require("store")

local M = {}

M.ACTIVATION_PROFILES_ID = "bee.gov:activation_profiles"
M.PUBLICATION_PROFILES_ID = "bee.gov:publication_profiles"
M.PROTECTED_KERNEL_ID = kernel.PROTECTED_KERNEL_ID
M.PROTECTED_KERNEL_TYPE = kernel.PROTECTED_KERNEL_TYPE
M.KERNEL_DECLARATION = kernel.KERNEL_DECLARATION
M.DRIVER_OWNER_PREFIX = "bee.gov.drivers:"
M.APP_OWNER_PREFIX = "bee.gov.apps:"
M.HUB_OWNER_PREFIX = "bee.packages:"
M.REVIEW_VERSION = 1

M.CONFIG_OBJECTS = {
    ["function.lua"] = {imports = true, security = true, pool = true},
    ["library.lua"] = {imports = true},
    ["process.lua"] = {imports = true, security = true},
    ["workflow.lua"] = {imports = true},
} :: {[string]: {[string]: boolean}}

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Slot = {workspace: string, name: string}
type Database = {name: string, id: string, path: string}
type Policy = {id: string, actions: {string}, resources: {string}, effect: string, expression: string?, groups: {string}}
type Binding = {entry: string, contract: string, methods: {string}, policies: {string}}
type Requirement = {id: string, entry: string, path: string, value: unknown, kind: string?, configuration: boolean?}
type Migration = {id: string, database: string, database_id: string?, ordinal: integer, checksum: string, source: string, dependencies: {string}}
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
    workspace_folder: Object?, launch_fields: Object?,
}
type Follow = boolean
type EntryFacts = {
    id: string, kind: string, package: string,
    modules: {string}, policies: {string}, groups: {string},
    actors: {string}, security_groups: {string}, meta_type: string?,
    command: boolean, role: boolean, application_ref: string?,
    binding_default: boolean, binding_methods: {Binding}, runs: {string},
    targets: {{entry: string, path: string}},
    auto_start: boolean, migrations: {Migration},
    config_lists: {string}, config_empty: {string},
    application_problem: string?, application_unplaced: boolean,
    load_error: string?, launch_fields: {string}, launch_refs: {string}, logins: {string}, claims: {string},
    policy: Policy?,
}
type Review = {
    version: integer, slot: Slot, owner: string, artifact: string,
    title: string, origin: artifact.Origin, profile: string,
    policies: {Policy}, bindings: {Binding}, requirements: {Requirement},
    databases: {Database}, folders: {Folder}, migrations: {Migration},
    dependencies: {Dependency}, capabilities: {CapabilitySummary},
    applications: {string}, drivers: {string}, roles: {string},
    commands: {string}, replaces: {string}?, executables: {string}?,
    tools: {[string]: string}?, capability_lines: {string}?, follow: Follow?,
    starts: {string}?,
}
type ProtectedManifest = kernel.ProtectedManifest
type DriverLogin = {provider: string, format: string, path: string}

function M.refusal(code: string, target: string?, message: string, remedy: string?): Refusal
    return {
        code = code,
        target = target,
        message = message,
        remedy = remedy or "fix the reported issue and submit a new artifact",
    }
end

local function set_of(list: {string}?): {[string]: boolean}
    local s: {[string]: boolean} = {}
    for _, v in ipairs(list or {}) do s[v] = true end
    return s
end

local function namespace_of(id: string): string
    return id:match("^([^:]+):") or ""
end

M.protected_kernel_decode = kernel.decode
M.protected_kernel_build = kernel.build
M.protected_kernel_follows = kernel.follows
M.protected_kernel_names = kernel.names
M.protected_kernel_opened = kernel.opened
M.protected_kernel_area = kernel.area
M.protected_kernel_opened_areas = kernel.opened_areas

-- Driver helpers.
function M.driver_bindings(entries: {Object}): ({string}?, string?)
    local seen: {[string]: boolean} = {}
    for _, e in ipairs(entries) do
        local id = bounds.id(e.id)
        if not id or seen[id] then return nil, "approved driver definitions are ambiguous" end
        seen[id] = true
    end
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

function M.driver_executables(entries: {Object}): {string}
    local seen: {[string]: boolean} = {}
    local out: {string} = {}
    for _, e in ipairs(entries) do
        local meta = bounds.object(e.meta)
        local data = bounds.object(e.data)
        if meta and meta.type == "bee.launch_policy" and data then
            local execs = bounds.object(data.executables)
            if execs then
                for _, path in pairs(execs) do
                    if type(path) == "string" and not seen[path] then seen[path] = true; out[#out + 1] = path end
                end
            end
        end
    end
    table.sort(out)
    return out
end

-- Optional Lua syntax check via bee.gov:source_load (eval_runner).
function M.check_lua_source(source: string): string?
    local raw, err = funcs.call("bee.gov:source_load", {source = source})
    if err then return nil end
    local res = bounds.object(raw)
    if res and res.ok == false and type(res.error) == "string" then return res.error :: string end
    return nil
end

local function format_syntax_error(id: string, source: string, err: string): string
    local message = err:gsub("eval:(%d+):(%d+):", function(line: string, column: string): string
        return id .. ":" .. line .. ":" .. column .. ":"
    end)
    if message:find("eval at EOF:", 1, true) then
        local line = 1
        for _ in source:gmatch("\n") do line = line + 1 end
        local tail = source:match("[^\n]*$") or ""
        local location = id .. ":" .. tostring(line) .. ":" .. tostring(#tail + 1) .. ":"
        message = message:gsub("eval at EOF:", function(): string return location end)
    end
    return message
end

local function sorted_strings(raw: unknown): {string}
    local out: {string} = {}
    if type(raw) == "table" then
        for _, v in ipairs(raw :: {unknown}) do
            if type(v) == "string" then out[#out + 1] = v end
        end
    end
    table.sort(out)
    return out
end

-- An authority field is a list of names; any other shape reads as no
-- authority, so it is refused instead of skipped.
local function authority_names(id: string, field: string, raw: unknown): ({string}?, Refusal?)
    if raw == nil then return {}, nil end
    local rows = bounds.array(raw, 64)
    local names: {string} = {}
    for _, name in ipairs(rows or {}) do
        if type(name) == "string" then names[#names + 1] = name end
    end
    if not rows or #names ~= #rows then
        return nil, M.refusal("CONFIG_SHAPE", id, "field " .. field .. " must be a list of names", "declare " .. field .. " as a list, or omit it")
    end
    if field == "modules" and #rows == 0 then
        return nil, M.refusal("CONFIG_SHAPE", id, "configuration field modules is empty; omit it")
    end
    table.sort(names)
    return names, nil
end

-- The identities Bee looks a driver up by, which an entry takes.
local function identity_claims(meta: Object, data: Object): {string}
    local claims: {string} = {}
    local function claim(label: string, value: unknown)
        local id = bounds.id(value)
        if id then claims[#claims + 1] = label .. " " .. id end
    end
    if meta.type == "bee.driver.cli_descriptor" then claim("driver", data.provider)
    elseif meta.type == "harness.driver" then claim("driver", meta.driver_id); claim("descriptor", meta.descriptor_ref)
    elseif meta.type == "bee.driver.codec" then claim("codec", meta.codec)
    elseif meta.type == "bee.driver_hooks" then claim("hooks", meta.driver_id)
    elseif meta.type == "bee.credential_format" then claim("login", meta.provider)
    end
    return claims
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

local function policy_from_generated(raw: Object): Policy
    local data = bounds.object(raw.data) or {}
    local pol = bounds.object(data.policy) or {}
    local actions = policy_groups.names(pol.actions)
    local resources = policy_groups.names(pol.resources)
    local groups = policy_groups.groups(tostring(raw.id), data)
    table.sort(actions); table.sort(resources); table.sort(groups)
    return {
        id = tostring(raw.id), actions = actions, resources = resources,
        effect = type(pol.effect) == "string" and (pol.effect :: string) or "allow",
        expression = type(pol.expression) == "string" and (pol.expression :: string) or nil,
        groups = groups,
    }
end

local LAUNCH_TYPES: {[string]: boolean} = {["bee.launch_definition"] = true, ["bee.launch_policy"] = true}
local RUNS: {[string]: string} = {["http.endpoint"] = "func", ["process.service"] = "process"}

-- Single-decode boundary: decode runtime entry data ONCE into typed EntryFacts.
function M.extract_facts(entry: artifact.Entry, pkg: string, check_source: boolean?): (EntryFacts?, Refusal?)
    local data = bounds.object(entry.data) or {}
    local meta = bounds.object(entry.meta) or {}
    local inc = incoming.facts(entry)
    local mods, mods_err = authority_names(entry.id, "modules", data.modules)
    if not mods then return nil, mods_err end

    local sec, lc = bounds.object(data.security), bounds.object(data.lifecycle)
    local lc_sec = lc and bounds.object(lc.security) or nil
    local pol_refs: {string}, sec_groups: {string}, actors: {string} = {}, {}, {}
    for _, scope in ipairs({sec or {}, lc_sec or {}}) do
        local named, named_err = authority_names(entry.id, "security.policies", scope.policies)
        if not named then return nil, named_err end
        for _, p in ipairs(named) do pol_refs[#pol_refs + 1] = p end
        local joined, joined_err = authority_names(entry.id, "security.groups", scope.groups)
        if not joined then return nil, joined_err end
        for _, group in ipairs(policy_groups.groups(entry.id, {groups = joined})) do sec_groups[#sec_groups + 1] = group end
        local selected = bounds.object(scope.actor)
        if scope.actor ~= nil then actors[#actors + 1] = selected and bounds.id(selected.id) or "" end
    end
    table.sort(pol_refs)

    local groups = policy_groups.KINDS[entry.kind] and policy_groups.groups(entry.id, data) or {}
    table.sort(groups)

    local binding_methods: {Binding} = {}
    if entry.kind == "contract.binding" and type(data.contracts) == "table" then
        for _, raw_c in ipairs(data.contracts :: {unknown}) do
            local c = bounds.object(raw_c)
            local cid = c and bounds.id(c.contract) or nil
            local methods = c and bounds.object(c.methods) or nil
            if cid and methods then
                local mlist: {string} = {}
                for _, target in pairs(methods) do
                    if type(target) == "string" then mlist[#mlist + 1] = target end
                end
                table.sort(mlist)
                binding_methods[#binding_methods + 1] = {entry = entry.id, contract = cid, methods = mlist, policies = pol_refs}
            end
        end
    end

    -- An endpoint or a service runs the function it names.
    local runs: {string} = {}
    local run_field = RUNS[entry.kind]
    local run = run_field and data[run_field] or nil
    if run_field and run ~= nil then
        local id = type(run) == "string" and run or ""
        runs[1] = id:find(":", 1, true) and id or namespace_of(entry.id) .. ":" .. id
    end

    local targets: {{entry: string, path: string}} = {}
    if entry.kind == "ns.requirement" and type(data.targets) == "table" then
        local ns = namespace_of(entry.id)
        for _, raw_t in ipairs(data.targets :: {unknown}) do
            local t = bounds.object(raw_t)
            if t and type(t.entry) == "string" then
                local dest = t.entry :: string
                if not dest:find(":", 1, true) then dest = ns .. ":" .. dest end
                targets[#targets + 1] = {entry = dest, path = type(t.path) == "string" and (t.path :: string) or ""}
            end
        end
    end

    local migrations: {Migration} = {}
    if inc.meta_type == "migration" then
        if entry.kind ~= "function.lua" then
            return nil, M.refusal("MIGRATION_INVALID", entry.id, "migration has kind " .. entry.kind .. "; a migration is a function.lua entry",
                "define the migration as a function.lua entry")
        end
        local src = type(data.source) == "string" and (data.source :: string) or ""
        local ord = meta.ordinal ~= nil and bounds.integer(meta.ordinal) or nil
        if meta.ordinal ~= nil and (not ord or ord < 1) then
            return nil, M.refusal("INVALID", entry.id, "migration ordinal must be a positive integer")
        end
        migrations[1] = {id = entry.id, database = bounds.id(meta.target_db) or "", ordinal = ord or 0,
            checksum = canonical.digest({data = data, target_db = meta.target_db}) or "", source = src, dependencies = sorted_strings(meta.depends_on)}
    end

    local cfg_obj, cfg_lst, cfg_emp, cfg_err = artifact.config_shapes(data)
    if not cfg_obj or not cfg_lst or not cfg_emp then
        return nil, M.refusal("INVALID", entry.id, cfg_err or "entry configuration shape is invalid")
    end

    -- What a launch declares: the fields it sets, the entries it runs under
    -- and the logins it asks for.
    local launch_fields: {string}, launch_refs: {string}, logins: {string} = {}, {}, {}
    if LAUNCH_TYPES[inc.meta_type or ""] then
        for field, value in pairs(data) do
            if value ~= false then launch_fields[#launch_fields + 1] = field end
        end
        table.sort(launch_fields)
        for _, field in ipairs({"binding_ref", "policy_ref"}) do
            if data[field] ~= nil then launch_refs[#launch_refs + 1] = tostring(data[field]) end
        end
        for _, field in ipairs({"credentials", "private_credentials", "docker_credentials"}) do
            local named, named_err = authority_names(entry.id, field, data[field])
            if not named then return nil, named_err end
            for _, name in ipairs(named) do logins[#logins + 1] = name end
        end
    end

    local load_err: string? = nil
    if check_source == true and entry.kind:match("%.lua$") and type(data.source) == "string" then
        local raw_err = M.check_lua_source(data.source :: string)
        if raw_err then load_err = format_syntax_error(entry.id, data.source :: string, raw_err) end
    end

    return {
        id = entry.id, kind = entry.kind, package = pkg,
        modules = mods, policies = pol_refs, groups = groups,
        actors = actors, security_groups = sec_groups, meta_type = inc.meta_type,
        command = inc.command, role = inc.role, application_ref = inc.application_ref,
        binding_default = inc.binding_default, binding_methods = binding_methods, runs = runs,
        targets = targets,
        auto_start = (lc ~= nil and lc.auto_start == true), migrations = migrations,
        config_lists = cfg_lst, config_empty = cfg_emp,
        application_problem = artifact.application_problem(entry),
        application_unplaced = artifact.application_unplaced(entry),
        load_error = load_err, launch_fields = launch_fields, launch_refs = launch_refs, logins = logins, claims = identity_claims(meta, data),
        policy = policy_groups.KINDS[entry.kind] and policy_from_generated(entry) or nil,
    }, nil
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

function M.resolve_owner(slot: Slot, rev_a: Object?, rev_b: Object?): string?
    local owner = M.overlay_owner(slot.workspace, slot.name)
    if owner then return owner end
    if rev_a and bounds.id(rev_a.owner) then return bounds.id(rev_a.owner) end
    if rev_b and bounds.id(rev_b.owner) then return bounds.id(rev_b.owner) end
    return nil
end

local function strict_ids(raw: unknown, label: string): ({string}?, Refusal?)
    if raw == nil then return {}, nil end
    local list, err = bounds.ids(raw, true)
    if not list then
        return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority is malformed (" .. label .. "): " .. tostring(err))
    end
    return list, nil
end

local function decode_ceiling(raw: unknown, label: string): (Object?, {string}?, {string}?, {string}?, string?, boolean?, Refusal?)
    if raw == nil then return nil, nil, nil, nil, nil, nil, nil end
    local obj = bounds.object(raw)
    if not obj then return nil, nil, nil, nil, nil, nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority is malformed (" .. label .. ")") end
    local kinds, kerr = strict_ids(obj.kinds, label .. ".kinds")
    local mods, merr = kinds and strict_ids(obj.modules, label .. ".modules") or nil, nil
    local types, terr = mods and strict_ids(obj.types, label .. ".types") or nil, nil
    if not kinds or not mods or not types then return nil, nil, nil, nil, nil, nil, kerr or merr or terr end
    local apol = "workspace-application-delivery"
    if obj.approval_policy ~= nil then
        local valid = bounds.id(obj.approval_policy)
        if not valid then return nil, nil, nil, nil, nil, nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority has invalid approval_policy") end
        apol = valid
    end
    if obj.hive ~= nil and type(obj.hive) ~= "boolean" then
        return nil, nil, nil, nil, nil, nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority has invalid hive flag")
    end
    return obj, kinds, mods, types, apol, obj.hive == true, nil
end

local function make_profile(id: string, workspace: string, slot_name: string, owner: string, comp: string,
    kinds: {string}, mods: {string}, types: {string}, names: {string}, apol: string,
    hive: boolean, subject: "app" | "driver" | "self_edit" | "library", ws_folder: Object?,
    super_edit: boolean?, expires_at: string?, auto_start: boolean?): Profile
    return {
        id = id, slot = {workspace = workspace, name = slot_name}, owner = owner, component = comp,
        kinds = kinds, modules = mods, types = types, names = names,
        policies = {}, databases = {}, folders = {}, approval_policy = apol,
        super_edit = super_edit == true, hive = hive, expires_at = expires_at,
        auto_start = auto_start == true, subject = subject, workspace_folder = ws_folder,
    }
end

function M.profile_for(workspace: string, slot_name: string, source_node: string, opts: {workspace_folder: Object?, local_node: string?}?): (Profile?, Refusal?)
    if not bounds.id(workspace) or not valid_slot_name(slot_name) or not bounds.id(source_node) then
        return nil, M.refusal("INVALID", slot_name, "workspace, slot name, and source node must be valid identifiers")
    end
    local entry = registry.get(M.ACTIVATION_PROFILES_ID)
    local data = entry and bounds.object(entry.data) or nil
    if not data then return nil, M.refusal("UNAVAILABLE", M.ACTIVATION_PROFILES_ID, "host activation profiles are unavailable") end
    local cfg = opts or {}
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
            local kinds, kerr = strict_ids(allow.kinds, "profile.kinds")
            local modules, merr = kinds and strict_ids(allow.modules, "profile.modules") or nil, nil
            local types, terr = modules and strict_ids(allow.types, "profile.types") or nil, nil
            local names, nerr = types and strict_ids(allow.namespaces, "profile.namespaces") or nil, nil
            if not kinds or not modules or not types or not names then return nil, kerr or merr or terr or nerr end
            local owner, comp, apol = bounds.id(p.overlay_owner), bounds.text(p.component, 160), bounds.id(p.approval_policy)
            if not owner or not comp or not apol then return nil, M.refusal("INVALID", slot_name, "explicit activation profile is malformed") end
            local is_se = p.expires_at ~= nil
            return make_profile("profile:" .. owner, workspace, slot_name, owner, comp, kinds, modules, types, names, apol,
                false, is_se and "self_edit" or "app", cfg.workspace_folder, is_se,
                type(p.expires_at) == "string" and (p.expires_at :: string) or nil, allow.auto_start == true), nil
        end
    end

    -- Driver slot: driver.<name>
    if slot_name:sub(1, 7) == "driver." then
        local wd, kinds, mods, types, apol, hive, wd_err = decode_ceiling(data.workspace_drivers, "workspace_drivers")
        if wd_err then return nil, wd_err end
        if not wd then return nil, M.refusal("DENIED", slot_name, "host admits no workspace drivers") end
        if source_node ~= local_node and hive ~= true then return nil, M.refusal("DENIED", slot_name, "remote drivers are not admitted on this host") end
        local dname = slot_name:sub(8)
        local owner, oerr = M.overlay_owner(workspace, slot_name)
        if not owner then return nil, M.refusal("INVALID", slot_name, oerr or "invalid driver name") end
        local base_ns = "bee.driver." .. dname
        local profile = make_profile("workspace_drivers:" .. dname, workspace, slot_name, owner, base_ns,
            assert(kinds), assert(mods), assert(types),
            {base_ns, base_ns .. ".binding", base_ns .. ".descriptor", base_ns .. ".profiles",
                base_ns .. ".security", base_ns .. ".types", base_ns .. ".credentials"},
            assert(apol), hive == true, "driver", cfg.workspace_folder)
        profile.launch_fields = bounds.object(wd.launch_fields)
        return profile, nil
    end

    -- Application slot (local, hive-shared, or Hub governed app hub:<owner>/<name>).
    local wa, kinds, mods, types, apol, hive, wa_err = decode_ceiling(data.workspace_applications, "workspace_applications")
    if wa_err then return nil, wa_err end
    if not wa then return nil, M.refusal("DENIED", slot_name, "host admits no workspace applications") end
    if slot_name:sub(1, 4) == "hub:" then
        if source_node ~= local_node then return nil, M.refusal("DENIED", slot_name, "Hub applications install from this node's Hub catalog") end
        local comp = slot_name:sub(5)
        local owner, oerr = M.overlay_owner(workspace, slot_name)
        if not owner then return nil, M.refusal("INVALID", slot_name, oerr or "invalid Hub component") end
        local short = comp:match("/([a-z0-9][a-z0-9_.-]*)$") or comp
        return make_profile("hub_application:" .. comp, workspace, slot_name, owner, comp,
            assert(kinds), assert(mods), assert(types), {"app." .. short}, assert(apol), false, "app", cfg.workspace_folder), nil
    end

    if source_node ~= local_node and hive ~= true then return nil, M.refusal("DENIED", slot_name, "remote applications are not admitted on this host") end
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
    return make_profile("workspace_applications:" .. slot_name, workspace, slot_name, owner, root_ns,
        assert(kinds), assert(mods), assert(types), {root_ns}, assert(apol), hive == true, "app", cfg.workspace_folder), nil
end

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
    workspace_folder: Object?, check_folder: ((string, string) -> boolean)?, resident: {unknown}?,
}?): (Review?, Refusal?)
    local cfg = opts or {}
    local entries, entries_err = M.content(art)
    if not entries then return nil, entries_err end

    -- Read live host registry state for protected kernel & collision checks.
    local snap = cfg.snapshot or registry.snapshot()
    local state = cfg.resident and {entries = cfg.resident} or (snap and snap:state()) or nil
    local base_entries: {[string]: {id: string, kind: string, package: string}} = {}
    local raw_by_id: {[string]: Object} = {}
    local members: {[string]: {string}} = {}
    local raw_state_entries: {Object} = {}
    local host_claims: {[string]: string} = {}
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
                raw_state_entries[#raw_state_entries + 1] = e
                if not installed_overlay_ids[id] then
                    local prov = bounds.object(e.registry)
                    local pkg = prov and type(prov.owner) == "string" and (prov.owner :: string) or ""
                    base_entries[id] = {id = id, kind = tostring(e.kind), package = pkg}
                    raw_by_id[id] = e
                    local data = bounds.object(e.data) or {}
                    for _, claim in ipairs(identity_claims(bounds.object(e.meta) or {}, data)) do host_claims[claim] = pkg end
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
    local manifest, _, manifest_err = kernel.build(raw_state_entries)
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
        local facts, ferr = M.extract_facts(entry, profile.component, cfg.check_source)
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
    local function own_identity(actor: string): boolean
        for ns in pairs(own_namespaces) do
            if own_namespace(ns) and (actor == ns or actor:sub(1, #ns + 1) == ns .. ":" or actor:sub(1, #ns + 1) == ns .. ".") then return true end
        end
        return false
    end

    local library = profile.subject == "library"
    local own_logins: {[string]: boolean} = {}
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
        if not kind_set[f.kind] then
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
        -- A library runs as itself: its own actor, groups and policies.
        for _, actor in ipairs(f.actors) do
            if not library or not own_identity(actor) then
                return nil, M.refusal("SECURITY_DENIED", f.id, "content selects security.actor " .. actor, library
                    and "name an actor in the package's own namespace" or "remove security.actor; the host selects identity")
            end
        end
        for _, group in ipairs(f.security_groups) do
            if not library or not own_namespace(namespace_of(group)) then
                return nil, M.refusal("SECURITY_DENIED", f.id, "content selects security.groups " .. group, library
                    and "select only groups in the package's own namespaces" or "remove security.groups; the host selects identity")
            end
        end
        for _, pol in ipairs(f.policies) do
            local owned = by_id[pol]
            if not pol_ceiling[pol] and not (library and owned and policy_groups.KINDS[owned.kind]) then
                return nil, M.refusal("GRANT_DENIED", f.id, "unadmitted security policy " .. pol,
                    "remove direct policy reference and list a capability in meta.application.capabilities")
            end
        end
        for _, mod in ipairs(f.modules) do
            if not mod_set[mod] then
                local remedy = MODULE_REMEDIES[mod]
                    or ("No app capability grants this change. Next step: remove " .. mod .. " from data.modules and use the app SDK or an owner operation through an approved capability; read docs/app_capabilities")
                return nil, M.refusal("MODULE_DENIED", f.id, "unadmitted runtime module " .. mod, remedy)
            end
        end
        if f.auto_start and profile.auto_start ~= true then
            return nil, M.refusal("AUTO_START_DENIED", f.id, "entry declares lifecycle.auto_start",
                "remove lifecycle.auto_start; view applications start when opened")
        end
        local wants_obj = M.CONFIG_OBJECTS[f.kind]
        if wants_obj then
            for _, field in ipairs(f.config_lists) do
                if wants_obj[field] then return nil, M.refusal("CONFIG_SHAPE", f.id, "field " .. field .. " must be an object, not a list") end
            end
            for _, field in ipairs(f.config_empty) do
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
        if library and f.policy then
            for field, names in pairs({actions = f.policy.actions, resources = f.policy.resources}) do
                local wide = #names == 0
                for _, name in ipairs(names) do wide = wide or name:find("*", 1, true) ~= nil end
                if wide then
                    return nil, M.refusal("POLICY_DENIED", f.id, "policy " .. field .. " are not named exactly", "name each of the policy's " .. field)
                end
            end
        end
        for _, claim in ipairs(f.claims) do
            local holder = host_claims[claim]
            if holder and holder ~= profile.component then
                return nil, M.refusal("IDENTITY_DENIED", f.id, "takes " .. claim .. " held by " .. (holder == "" and "Bee" or holder),
                    "choose an identity of your own")
            end
        end
        local grp_refusal = policy_groups.refusal(f.id, f.groups, own_namespace)
        if grp_refusal then
            return nil, M.refusal("GROUP_DENIED", f.id, grp_refusal, "join only groups in the package's own namespaces")
        end
        local inc_problems = incoming.problems({
            meta_type = f.meta_type, command = f.command, application_ref = f.application_ref,
            role = f.role, binding_default = f.binding_default,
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
                and contract_entry.package ~= ""
            for _, target in ipairs(b.methods) do
                local target_entry = base_entries[target]
                local shared_driver_fn = is_driver_contract and target_entry ~= nil
                    and target_entry.kind == "function.lua"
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
        for _, p in ipairs(prop.policies) do gen_policies[#gen_policies + 1] = policy_from_generated(p) end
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
        local shipped = by_id[mig.database]
        if library then
            if not shipped or not shipped.kind:match("^db%.sql%.") then
                return nil, M.refusal("MIGRATION_TARGET_DENIED", mig.id, "migration targets database '" .. mig.database .. "', which its package does not ship",
                    "target a database entry of the package")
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
    local drivers_list: {string} = {}
    local executables: {string}? = nil
    if profile.subject == "driver" then
        local dbs, derr = M.driver_bindings(entries :: {Object})
        if not dbs then return nil, M.refusal("DRIVER_INVALID", profile.slot.name, derr or "driver definitions are invalid") end
        local logins, lerr = M.driver_logins(entries :: {Object})
        if not logins then return nil, M.refusal("DRIVER_INVALID", profile.slot.name, lerr or "driver credential format is invalid") end
        drivers_list = dbs
        executables = M.driver_executables(entries :: {Object})
    end

    -- The Review names every policy the content ships and every entry it starts.
    local starts: {string} = {}
    for _, f in ipairs(facts_list) do
        if f.policy then gen_policies[#gen_policies + 1] = f.policy end
        if f.auto_start then starts[#starts + 1] = f.id end
    end
    table.sort(starts)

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
        executables = executables and #executables > 0 and executables or nil,
        tools = next(tool_aliases) ~= nil and tool_aliases or nil,
        capability_lines = #cap_lines > 0 and cap_lines or nil,
        starts = #starts > 0 and starts or nil,
    }
    return review, nil
end

-- libraries admits every package of a Hub library plan that changes. Each is
-- judged as its own owner, beside the resident entries and the other packages.
function M.libraries(resident: {unknown}, packages: {{component: string, version: string, entries: {unknown}}}, changed: {[string]: boolean}): Refusal?
    local host: Object? = nil
    for _, raw in ipairs(resident) do
        local entry = bounds.object(raw)
        if entry and entry.id == M.ACTIVATION_PROFILES_ID then host = bounds.object(entry.data) end
    end
    local rule, kinds, mods, types, apol, _, rule_err = decode_ceiling(host and host.libraries, "libraries")
    if rule_err then return rule_err end
    local reserved_list = strict_ids(rule and rule.reserved_namespaces, "libraries.reserved_namespaces")
    local reserved = set_of(reserved_list)
    if not rule or not next(reserved) then return M.refusal("UNAVAILABLE", M.ACTIVATION_PROFILES_ID, "host admits no Hub libraries") end
    for _, pkg in ipairs(packages) do
        if changed[pkg.component] then
            local content: {Object}, names: {string}, beside: {unknown} = {}, {}, {}
            for _, raw in ipairs(pkg.entries) do
                local entry = bounds.object(raw) or {}
                content[#content + 1] = {id = entry.id, kind = entry.kind, meta = entry.meta, data = entry.data or {}}
                local ns = namespace_of(tostring(entry.id))
                if not reserved[ns:match("^[^.]*") or ""] then names[#names + 1] = ns end
            end
            for _, raw in ipairs(resident) do
                local owned = bounds.object((bounds.object(raw) or {}).registry)
                if not owned or owned.owner ~= pkg.component then beside[#beside + 1] = raw end
            end
            for _, other in ipairs(packages) do
                for _, raw in ipairs(other.component ~= pkg.component and changed[other.component] and other.entries or {}) do
                    local entry = bounds.object(raw) or {}
                    beside[#beside + 1] = {id = entry.id, kind = entry.kind, meta = entry.meta, data = entry.data, registry = {owner = other.component}}
                end
            end
            local art, art_err = artifact.create(content, {node = "hub", component = pkg.component, version = pkg.version, maker = "Hub"})
            if not art then return art_err end
            local profile = make_profile("libraries:" .. pkg.component, "hub", pkg.component, M.HUB_OWNER_PREFIX .. pkg.component, pkg.component,
                assert(kinds), assert(mods), assert(types), names, assert(apol), false, "library", nil, false, nil, rule.auto_start == true)
            local _, refusal = M.admission(art, profile, {resident = beside})
            if refusal then return refusal end
        end
    end
    return nil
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
    for _, field in ipairs({"policies", "bindings", "executables", "starts"}) do
        local held: {[string]: boolean} = {}
        for _, item in ipairs(((installed :: Object)[field] or {}) :: {unknown}) do held[canonical.encode(item) or ""] = true end
        for _, item in ipairs(((other :: Object)[field] or {}) :: {unknown}) do
            if not held[canonical.encode(item) or ""] then return true end
        end
    end
    return false
end

M.hub_configuration = hub_expand.configuration
M.expand_hub = hub_expand.expand
M.read_hub = hub_expand.read

return M

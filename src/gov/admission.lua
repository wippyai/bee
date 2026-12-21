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
local capabilities = require("capabilities")
local capability_model = require("capability_model")
local policy_groups = require("policy_groups")
local incoming = require("incoming")
local driver_resolver = require("driver_resolver")
local cred_format = require("cred_format")
local agent_tool = require("agent_tool")
local graph = require("graph")
local inventory = require("inventory")
local inspection = require("inspection")
local requirements_pkg = require("requirements_pkg")
local artifact_source = require("artifact_source")

local M = {}

M.ACTIVATION_PROFILES_ID = "bee.gov:activation_profiles"
M.PUBLICATION_PROFILES_ID = "bee.gov:publication_profiles"
M.PROTECTED_KERNEL_ID = "bee.gov:protected_kernel"
M.PROTECTED_KERNEL_TYPE = "bee.protected_kernel"
M.KERNEL_DECLARATION = "bee.kernel"
M.DRIVER_OWNER_PREFIX = "bee.gov.drivers:"
M.APP_OWNER_PREFIX = "bee.gov.apps:"
M.HUB_OWNER_PREFIX = "bee.packages:"
M.REVIEW_VERSION = 1

M.CONFIG_LISTS = {
    ["function.lua"] = {modules = true},
    ["library.lua"] = {modules = true},
    ["process.lua"] = {modules = true},
    ["workflow.lua"] = {modules = true},
} :: {[string]: {[string]: boolean}}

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
    expires_at: string?, auto_start: boolean?, subject: "app" | "driver" | "self_edit" | "package",
    workspace_folder: Object?,
}
type Follow = boolean
type EntryFacts = {
    id: string, kind: string, package: string,
    modules: {string}, policies: {string}, groups: {string},
    actor: boolean, security_groups: boolean, meta_type: string?,
    command: boolean, role: boolean, application_ref: string?,
    binding_default: boolean, binding_methods: {Binding},
    targets: {{entry: string, path: string}}, references: {string},
    auto_start: boolean, migrations: {Migration},
    config_objects: {string}, config_lists: {string}, config_empty: {string},
    application_problem: string?, application_unplaced: boolean,
    load_error: string?, launch_authority: {string}, claims: {string},
    policy_ref: string?,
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
}
type ProtectedManifest = {revision: integer, super_edit: {string}, entries: {string}}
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

local function sorted_copy(list: {string}): {string}
    local out: {string} = {}
    for idx, v in ipairs(list) do out[idx] = v end
    table.sort(out)
    return out
end

local function namespace_of(id: string): string
    return id:match("^([^:]+):") or ""
end

local function parent_ns(ns: string): string?
    return ns:match("^(.+)%.[^.]+$")
end

-- Protected kernel manifest (host trust map + bee.kernel declarations).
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

function M.protected_kernel_decode(raw: unknown): (ProtectedManifest?, string?)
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

function M.protected_kernel_build(raw_entries: unknown): (ProtectedManifest?, {string}?, string?)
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
    local manifest, err = M.protected_kernel_decode({revision = mdata.revision, super_edit = mdata.super_edit, entries = protected})
    if not manifest then return nil, nil, err end
    return manifest, sources, nil
end

function M.protected_kernel_follows(kind: string): boolean
    return kind:match("%.lua$") ~= nil or kind == "process.service" or kind == "contract.binding"
        or kind == "contract.definition" or kind == "ns.dependency" or kind == "ns.requirement"
end

function M.protected_kernel_names(manifest: ProtectedManifest, id: string): boolean
    for _, v in ipairs(manifest.entries) do if v == id then return true end end
    return false
end

function M.protected_kernel_opened(manifest: ProtectedManifest, id: string): boolean
    for _, v in ipairs(manifest.super_edit) do if v == id then return true end end
    return false
end

function M.protected_kernel_area(manifest: ProtectedManifest, ns: string): string?
    for _, id in ipairs(manifest.entries) do if namespace_of(id) == ns then return "protected" end end
    for _, id in ipairs(manifest.super_edit) do if namespace_of(id) == ns then return "opened" end end
    return nil
end

function M.protected_kernel_opened_areas(manifest: ProtectedManifest): {string}
    local seen: {[string]: boolean} = {}
    local res: {string} = {}
    for _, id in ipairs(manifest.super_edit) do
        local ns = namespace_of(id)
        if not seen[ns] then seen[ns] = true; res[#res + 1] = ns end
    end
    table.sort(res)
    return res
end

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

-- Extract code/wiring references from any registry entry.
local function entry_references(entry: Object): {string}
    local refs: {[string]: boolean} = {}
    local data = bounds.object(entry.data)
    if data then
        local imports = bounds.object(data.imports)
        if imports then
            for _, v in pairs(imports) do if type(v) == "string" and v:find(":", 1, true) then refs[v] = true end end
        end
        if type(data.process) == "string" and (data.process :: string):find(":", 1, true) then refs[data.process :: string] = true end
        if type(data.host) == "string" and (data.host :: string):find(":", 1, true) then refs[data.host :: string] = true end
        if type(data.contracts) == "table" then
            for _, raw_c in ipairs(data.contracts :: {unknown}) do
                local c = bounds.object(raw_c)
                if c and type(c.contract) == "string" then refs[c.contract :: string] = true end
                local methods = c and bounds.object(c.methods) or nil
                if methods then
                    for _, fn_id in pairs(methods) do if type(fn_id) == "string" then refs[fn_id] = true end end
                end
            end
        end
    end
    local out: {string} = {}
    for r in pairs(refs) do out[#out + 1] = r end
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

-- Single-decode boundary: decode runtime entry data ONCE into typed EntryFacts.
function M.extract_facts(entry: artifact.Entry, pkg: string, check_source: boolean?): (EntryFacts?, Refusal?)
    local data = bounds.object(entry.data) or {}
    local meta = bounds.object(entry.meta) or {}
    local inc = incoming.facts(entry)
    local mods: {string} = {}
    if type(data.modules) == "table" then
        for _, m in ipairs(data.modules :: {unknown}) do
            if type(m) == "string" then mods[#mods + 1] = m end
        end
    end
    table.sort(mods)

    local sec = bounds.object(data.security)
    local lc = bounds.object(data.lifecycle)
    local lc_sec = lc and bounds.object(lc.security) or nil
    local actor = (sec ~= nil and sec.actor ~= nil) or (lc_sec ~= nil and lc_sec.actor ~= nil)
    local sec_groups = (sec ~= nil and sec.groups ~= nil) or (lc_sec ~= nil and lc_sec.groups ~= nil)
    local pol_refs: {string} = {}
    local function collect_pols(s: Object?)
        if s and type(s.policies) == "table" then
            for _, p in ipairs(s.policies :: {unknown}) do
                if type(p) == "string" then pol_refs[#pol_refs + 1] = p end
            end
        end
    end
    collect_pols(sec)
    collect_pols(lc_sec)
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
        local tdb = bounds.id(meta.target_db) or ""
        local src = type(data.source) == "string" and (data.source :: string) or ""
        local csum = hash.sha256(src) or ""
        local deps: {string} = {}
        if type(meta.depends_on) == "table" then
            for _, d in ipairs(meta.depends_on :: {unknown}) do if type(d) == "string" then deps[#deps + 1] = d end end
        end
        table.sort(deps)
        local ord = meta.ordinal ~= nil and bounds.integer(meta.ordinal) or nil
        if meta.ordinal ~= nil and (not ord or ord < 1) then
            return nil, M.refusal("INVALID", entry.id, "migration ordinal must be a positive integer")
        end
        migrations[1] = {id = entry.id, database = tdb, ordinal = ord or 0, checksum = csum, source = src, dependencies = deps}
    end

    local cfg_obj, cfg_lst, cfg_emp, cfg_err = artifact.config_shapes(data)
    if not cfg_obj or not cfg_lst or not cfg_emp then
        return nil, M.refusal("INVALID", entry.id, cfg_err or "entry configuration shape is invalid")
    end

    local launch_auth: {string} = {}
    local claims: {string} = {}
    local policy_ref: string? = nil
    if inc.meta_type == "bee.launch_policy" then
        for _, field in ipairs({"executable_env", "host_environment_names", "mount_host_paths", "network_host", "privileged", "capabilities"}) do
            if data[field] ~= nil then launch_auth[#launch_auth + 1] = field end
        end
    elseif inc.meta_type == "bee.launch_definition" then
        if type(data.policy_ref) == "string" then policy_ref = data.policy_ref :: string end
        if type(meta.provider) == "string" then claims[#claims + 1] = "provider:" .. (meta.provider :: string) end
    elseif inc.meta_type == "bee.credential_format" then
        if type(meta.provider) == "string" then claims[#claims + 1] = "credential_format:" .. (meta.provider :: string) end
    elseif inc.meta_type == "harness.driver" or inc.meta_type == "bee.driver.cli_descriptor" then
        if type(meta.provider) == "string" then claims[#claims + 1] = "driver:" .. (meta.provider :: string) end
    end

    local load_err: string? = nil
    if check_source == true and entry.kind:match("%.lua$") and type(data.source) == "string" then
        local raw_err = M.check_lua_source(data.source :: string)
        if raw_err then load_err = format_syntax_error(entry.id, data.source :: string, raw_err) end
    end

    return {
        id = entry.id, kind = entry.kind, package = pkg,
        modules = mods, policies = pol_refs, groups = groups,
        actor = actor, security_groups = sec_groups, meta_type = inc.meta_type,
        command = inc.command, role = inc.role, application_ref = inc.application_ref,
        binding_default = inc.binding_default, binding_methods = binding_methods,
        targets = targets, references = entry_references(entry),
        auto_start = (lc ~= nil and lc.auto_start == true), migrations = migrations,
        config_objects = cfg_obj, config_lists = cfg_lst, config_empty = cfg_emp,
        application_problem = artifact.application_problem(entry),
        application_unplaced = artifact.application_unplaced(entry),
        load_error = load_err, launch_authority = launch_auth, claims = claims,
        policy_ref = policy_ref,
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
    if not obj then
        return nil, nil, nil, nil, nil, nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority is malformed (" .. label .. ")")
    end
    local kinds, kerr = strict_ids(obj.kinds, label .. ".kinds")
    if not kinds then return nil, nil, nil, nil, nil, nil, kerr end
    local mods, merr = strict_ids(obj.modules, label .. ".modules")
    if not mods then return nil, nil, nil, nil, nil, nil, merr end
    local types, terr = strict_ids(obj.types, label .. ".types")
    if not types then return nil, nil, nil, nil, nil, nil, terr end
    local apol = "workspace-application-delivery"
    if obj.approval_policy ~= nil then
        local valid = bounds.id(obj.approval_policy)
        if not valid then
            return nil, nil, nil, nil, nil, nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority has invalid approval_policy")
        end
        apol = valid
    end
    if obj.hive ~= nil and type(obj.hive) ~= "boolean" then
        return nil, nil, nil, nil, nil, nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles authority has invalid hive flag")
    end
    return obj, kinds, mods, types, apol, obj.hive == true, nil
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
        if not parsed then
            return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "activation profiles list is malformed: " .. tostring(perr))
        end
        explicit = parsed
    end
    for _, raw_p in ipairs(explicit) do
        local p = bounds.object(raw_p)
        if not p then
            return nil, M.refusal("INVALID", M.ACTIVATION_PROFILES_ID, "explicit activation profile entry is malformed")
        end
        if p.workspace_id == workspace and p.source_workspace == slot_name and p.source_node == source_node then
            if p.expires_at ~= nil then
                if type(p.expires_at) ~= "string" then
                    return nil, M.refusal("INVALID", slot_name, "explicit activation profile expiry is malformed")
                end
                local parsed = time.parse("2006-01-02T15:04:05.000Z07:00", p.expires_at :: string)
                if not parsed or not parsed:after(time.now()) then
                    return nil, M.refusal("EXPIRED", slot_name, "edit mode profile for " .. slot_name .. " has expired", "re-enable Edit mode in Settings")
                end
            end
            local allow = bounds.object(p.allow)
            if not allow then
                return nil, M.refusal("INVALID", slot_name, "explicit activation profile allow section is malformed")
            end
            local kinds, kerr = strict_ids(allow.kinds, "profile.kinds")
            if not kinds then return nil, kerr end
            local modules, merr = strict_ids(allow.modules, "profile.modules")
            if not modules then return nil, merr end
            local types, terr = strict_ids(allow.types, "profile.types")
            if not types then return nil, terr end
            local names, nerr = strict_ids(allow.namespaces, "profile.namespaces")
            if not names then return nil, nerr end
            local owner = bounds.id(p.overlay_owner)
            local comp = bounds.text(p.component, 160)
            local apol = bounds.id(p.approval_policy)
            if not owner or not comp or not apol then
                return nil, M.refusal("INVALID", slot_name, "explicit activation profile is malformed")
            end
            return {
                id = "profile:" .. owner, slot = {workspace = workspace, name = slot_name},
                owner = owner, component = comp, kinds = kinds, modules = modules,
                types = types, names = names, policies = {}, databases = {}, folders = {},
                approval_policy = apol, super_edit = p.expires_at ~= nil, hive = false,
                expires_at = type(p.expires_at) == "string" and (p.expires_at :: string) or nil,
                auto_start = allow.auto_start == true, subject = p.expires_at ~= nil and "self_edit" or "app",
                workspace_folder = cfg.workspace_folder,
            }, nil
        end
    end

    -- Driver slot: driver.<name>
    if slot_name:sub(1, 7) == "driver." then
        local wd, kinds, mods, types, apol, hive, wd_err = decode_ceiling(data.workspace_drivers, "workspace_drivers")
        if wd_err then return nil, wd_err end
        if not wd then return nil, M.refusal("DENIED", slot_name, "host admits no workspace drivers") end
        if source_node ~= local_node and hive ~= true then
            return nil, M.refusal("DENIED", slot_name, "remote drivers are not admitted on this host")
        end
        local dname = slot_name:sub(8)
        local owner, oerr = M.overlay_owner(workspace, slot_name)
        if not owner then return nil, M.refusal("INVALID", slot_name, oerr or "invalid driver name") end
        local base_ns = "bee.driver." .. dname
        return {
            id = "workspace_drivers:" .. dname, slot = {workspace = workspace, name = slot_name},
            owner = owner, component = base_ns,
            kinds = assert(kinds), modules = assert(mods), types = assert(types),
            names = {base_ns, base_ns .. ".binding", base_ns .. ".descriptor", base_ns .. ".profiles",
                base_ns .. ".security", base_ns .. ".types", base_ns .. ".credentials"},
            policies = {}, databases = {}, folders = {},
            approval_policy = assert(apol),
            super_edit = false, hive = hive == true, auto_start = false, subject = "driver",
            workspace_folder = cfg.workspace_folder,
        }, nil
    end

    -- Application slot (local, hive-shared, or Hub governed app hub:<owner>/<name>).
    local wa, kinds, mods, types, apol, hive, wa_err = decode_ceiling(data.workspace_applications, "workspace_applications")
    if wa_err then return nil, wa_err end
    if not wa then return nil, M.refusal("DENIED", slot_name, "host admits no workspace applications") end
    if slot_name:sub(1, 4) == "hub:" then
        if source_node ~= local_node then
            return nil, M.refusal("DENIED", slot_name, "Hub applications install from this node's Hub catalog")
        end
        local comp = slot_name:sub(5)
        local owner, oerr = M.overlay_owner(workspace, slot_name)
        if not owner then return nil, M.refusal("INVALID", slot_name, oerr or "invalid Hub component") end
        local short = comp:match("/([a-z0-9][a-z0-9_.-]*)$") or comp
        return {
            id = "hub_application:" .. comp, slot = {workspace = workspace, name = slot_name},
            owner = owner, component = comp,
            kinds = assert(kinds), modules = assert(mods), types = assert(types),
            names = {"app." .. short},
            policies = {}, databases = {}, folders = {},
            approval_policy = assert(apol),
            super_edit = false, hive = false, auto_start = false, subject = "app",
            workspace_folder = cfg.workspace_folder,
        }, nil
    end

    if source_node ~= local_node and hive ~= true then
        return nil, M.refusal("DENIED", slot_name, "remote applications are not admitted on this host")
    end
    local owner, oerr = M.overlay_owner(workspace, slot_name)
    if not owner then
        if slot_name:find(".", 1, true) and slot_name:match("^[a-z][a-z0-9_.]*$") then
            local snap = registry.snapshot()
            local state = snap and snap:state() or nil
            local manifest = state and M.protected_kernel_build(state.entries) or nil
            if manifest then
                local area = M.protected_kernel_area(manifest, slot_name)
                if area == "protected" then
                    return nil, M.refusal("PROTECTED_KERNEL", slot_name,
                        slot_name .. " is part of Bee's protected kernel; no overlay or edit grant can change it",
                        "only a Bee update changes it; Edit mode in Bee Settings opens only " .. table.concat(M.protected_kernel_opened_areas(manifest), ", "))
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
    return {
        id = "workspace_applications:" .. slot_name, slot = {workspace = workspace, name = slot_name},
        owner = owner, component = root_ns,
        kinds = assert(kinds), modules = assert(mods), types = assert(types),
        names = {root_ns},
        policies = {}, databases = {}, folders = {},
        approval_policy = assert(apol),
        super_edit = false, hive = hive == true, auto_start = false, subject = "app",
        workspace_folder = cfg.workspace_folder,
    }, nil
end

local function namespace_admitted(ns: string, allowed_names: {string}, super_edit: boolean): boolean
    for _, allowed in ipairs(allowed_names) do
        if ns == allowed then return true end
        if not super_edit and ns:sub(1, #allowed + 1) == allowed .. "." then return true end
    end
    return false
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

-- THE SINGLE ADMISSION AUTHORITY: admission(artifact, profile) -> Review | Refusal.
function M.admission(art: artifact.Artifact, profile: Profile, opts: {
    check_source: boolean?, snapshot: registry.Snapshot?, dependencies: {Dependency}?,
    workspace_folder: Object?, check_folder: ((string, string) -> boolean)?,
}?): (Review?, Refusal?)
    local cfg = opts or {}
    local entries, entries_err = artifact.entries(art)
    if not entries then return nil, entries_err end

    -- Read live host registry state for protected kernel & collision checks.
    local snap = cfg.snapshot or registry.snapshot()
    local state = snap and snap:state() or nil
    local base_entries: {[string]: {id: string, kind: string, package: string, references: {string}}} = {}
    local raw_state_entries: {Object} = {}
    local host_claims: {[string]: string} = {}
    local installed_overlay_ids: {[string]: boolean} = {}
    if snap then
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
                    base_entries[id] = {id = id, kind = tostring(e.kind), package = pkg, references = entry_references(e)}
                    local meta = bounds.object(e.meta)
                    if meta and type(meta.provider) == "string" then
                        if meta.type == "bee.launch_definition" then host_claims["provider:" .. (meta.provider :: string)] = pkg
                        elseif meta.type == "bee.credential_format" then host_claims["credential_format:" .. (meta.provider :: string)] = pkg
                        elseif meta.type == "harness.driver" or meta.type == "bee.driver.cli_descriptor" then host_claims["driver:" .. (meta.provider :: string)] = pkg end
                    end
                end
            end
        end
    end

    -- Build protected kernel & transitive dependency closure.
    local manifest, _, manifest_err = M.protected_kernel_build(raw_state_entries)
    if not manifest then return nil, M.refusal("UNAVAILABLE", M.PROTECTED_KERNEL_ID, manifest_err or "protected kernel is unavailable") end
    local kernel: {[string]: boolean} = {}
    local pending: {string} = {}
    local allowed_ns_set = set_of(profile.names)
    local function protect(id: string)
        if kernel[id] or not base_entries[id] then return end
        local ns = namespace_of(id)
        if profile.super_edit == true and allowed_ns_set[ns] and M.protected_kernel_opened(manifest, id)
            and not M.protected_kernel_names(manifest, id) then return end
        kernel[id] = true
        pending[#pending + 1] = id
    end
    for id in pairs(base_entries) do if M.protected_kernel_names(manifest, id) then protect(id) end end
    while #pending > 0 do
        local id = pending[#pending]; pending[#pending] = nil
        local item = base_entries[id]
        if item and M.protected_kernel_follows(item.kind) then
            for _, ref in ipairs(item.references) do protect(ref) end
        end
    end
    local function is_guarded(id: string): boolean
        return kernel[id] == true or M.protected_kernel_names(manifest, id)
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
        if facts.kind == "process.lua" and facts.meta_type == "bee.application" then
            applications[#applications + 1] = facts.id
        end
        if facts.kind == "function.lua" and facts.meta_type == agent_tool.TYPE then
            local tool = agent_tool.application(facts.id, entry)
            if tool then tool_aliases[facts.id] = tool.alias end
        end
    end

    -- Protected kernel check runs before namespace collision so kernel edits always report PROTECTED_KERNEL.
    for _, f in ipairs(facts_list) do
        if is_guarded(f.id) then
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

    -- Enforce all security rules over EntryFacts.
    local all_bindings: {Binding} = {}
    local all_requirements: {Requirement} = {}
    local all_migrations: {Migration} = {}
    local all_roles: {string} = {}
    local all_commands: {string} = {}

    for _, f in ipairs(facts_list) do
        if is_guarded(f.id) then
            return nil, M.refusal("PROTECTED_KERNEL", f.id, "entry is a protected kernel definition or dependency",
                "put the app in its own app.<overlay> namespace")
        end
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
        if f.actor or f.security_groups then
            return nil, M.refusal("SECURITY_DENIED", f.id, "content selects security.actor or security.groups",
                "remove security.actor and security.groups; the host selects identity")
        end
        for _, pol in ipairs(f.policies) do
            if not pol_ceiling[pol] then
                return nil, M.refusal("GRANT_DENIED", f.id, "unadmitted security policy " .. pol,
                    "remove direct policy reference and list a capability in meta.application.capabilities")
            end
        end
        for _, mod in ipairs(f.modules) do
            if not mod_set[mod] then
                local remedy = "No app capability grants this change. Next step: remove " .. mod .. " from data.modules and use the app SDK or an owner operation through an approved capability; read docs/app_capabilities"
                if mod == "registry" then
                    remedy = "No app capability grants this change. Next step: remove registry from data.modules. For installed components, use the agent's components tool with operation installed (its host policy grants bee.hub.read). Apps can request hub.manage for Hub reads and changes; no read-only app capability exists"
                elseif mod == "env" then
                    remedy = "No app capability grants this change. Next step: remove env from data.modules; request workspace.files.read for a bounded workspace folder or app.database for an isolated app database"
                elseif mod == "security" then
                    remedy = "No app capability grants this change. Next step: remove security from data.modules; list the needed capability in the application's meta.application.capabilities and let the host assign the app's identity and policies"
                end
                return nil, M.refusal("MODULE_DENIED", f.id, "unadmitted runtime module " .. mod, remedy)
            end
        end
        if f.auto_start and profile.auto_start ~= true then
            return nil, M.refusal("AUTO_START_DENIED", f.id, "entry declares lifecycle.auto_start",
                "remove lifecycle.auto_start; view applications start when opened")
        end
        local wants_list, wants_obj = M.CONFIG_LISTS[f.kind], M.CONFIG_OBJECTS[f.kind]
        if wants_list then
            for _, field in ipairs(f.config_objects) do
                if wants_list[field] then return nil, M.refusal("CONFIG_SHAPE", f.id, "field " .. field .. " must be a list, not an object") end
            end
        end
        if wants_obj then
            for _, field in ipairs(f.config_lists) do
                if wants_obj[field] then return nil, M.refusal("CONFIG_SHAPE", f.id, "field " .. field .. " must be an object, not a list") end
            end
        end
        if wants_list or wants_obj then
            for _, field in ipairs(f.config_empty) do
                if (wants_list and wants_list[field]) or (wants_obj and wants_obj[field]) then
                    return nil, M.refusal("CONFIG_SHAPE", f.id, "configuration field " .. field .. " is empty; omit it")
                end
            end
        end
        for _, field in ipairs(f.launch_authority) do
            return nil, M.refusal("AUTHORITY_DENIED", f.id, "launch policy sets " .. field .. " beyond the driver's own executable",
                "remove " .. field .. " from the launch policy")
        end
        for _, claim in ipairs(f.claims) do
            local holder = host_claims[claim]
            if holder and holder ~= profile.component then
                return nil, M.refusal("IDENTITY_DENIED", f.id, "takes " .. claim .. " held by " .. (holder == "" and "Bee" or holder),
                    "choose an identity of your own")
            end
        end
        if f.policy_ref then
            local target = by_id[f.policy_ref]
            if not target then
                return nil, M.refusal("AUTHORITY_DENIED", f.id, "launch definition references foreign launch policy " .. f.policy_ref,
                    "name the package's own launch policy")
            end
        end
        local grp_refusal = policy_groups.refusal(f.id, f.groups, function(gns: string): boolean
            return own_namespaces[gns] == true and not shared_ns[gns]
        end)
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
        for _, t in ipairs(f.targets) do
            if not by_id[t.entry] then
                return nil, M.refusal("REQUIREMENT_TARGET_DENIED", f.id, "requirement targets " .. t.entry .. ", outside this package",
                    "target only this package's own entries")
            end
            if is_guarded(t.entry) then
                return nil, M.refusal("PROTECTED_KERNEL", f.id, "requirement targets protected kernel entry " .. t.entry,
                    "target only this package's own entries")
            end
            local norm_path = t.path:gsub("^%.", ""):gsub("^data%.", "")
            local first_seg = norm_path:match("^([^.%s+]+)") or ""
            if norm_path:find("..", 1, true) or norm_path:find("%c")
                or first_seg == "security" or first_seg == "groups" or first_seg == "policies"
                or first_seg == "actor" or first_seg == "registry" or first_seg == "id" or first_seg == "kind"
                or norm_path:match("^lifecycle%.security") ~= nil
                or norm_path:match("^meta%.type$") ~= nil
                or norm_path:match("^meta%.command") ~= nil
                or norm_path:match("^meta%.application%.role") ~= nil
                or norm_path:match("^meta%.application%.capabilities") ~= nil then
                return nil, M.refusal("REQUIREMENT_TARGET_DENIED", f.id, "requirement targets restricted path " .. t.path .. " on " .. t.entry,
                    "target only non-security configuration fields of this package's own entries")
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
                        return nil, M.refusal("MISSING_FOLDER", rf.subpath, "granted folder " .. rf.subpath .. " is missing from workspace",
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
    for idx, mig in ipairs(all_migrations) do
        mig.ordinal = idx
        local db_rec = db_by_name[mig.database]
        if not db_rec then
            return nil, M.refusal("MIGRATION_TARGET_DENIED", mig.id,
                "migration targets database '" .. mig.database .. "', which is not an admitted dedicated app.database",
                "declare capability app.database with parameters {name: " .. mig.database .. "} on the application")
        end
        mig.database = db_rec.name
        mig.database_id = db_rec.id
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
        roles = all_roles,
        commands = all_commands,
        replaces = #replaces > 0 and replaces or nil,
        executables = executables and #executables > 0 and executables or nil,
        tools = next(tool_aliases) ~= nil and tool_aliases or nil,
        capability_lines = #cap_lines > 0 and cap_lines or nil,
    }
    return review, nil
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

-- Hub package expansion helper (shared by Hub backend & gov Hub installs).
type HubConfig = {route: string, component: string, version: string, digest: string, requirements: requirements_pkg.Result}
type HubExpanded = {digest: string, changes: {{entry: Object, op: string}}, resolution: Object, retained: {[string]: boolean}, artifact: artifact.Artifact, governed: boolean}

function M.hub_configuration(root: graph.Edge, resolved: graph.Result): HubConfig?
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

function M.expand_hub(state: unknown, revision: integer, root: graph.Edge, local_node: string?): (HubExpanded?, string?, HubConfig?)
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
    local config = M.hub_configuration(root, resolved)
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

function M.read_hub(root: graph.Edge, local_node: string?): (HubExpanded?, string?, HubConfig?)
    local checked, invalid = inspection.decode({component = root.component, version = root.version, parameters = root.parameters})
    if not checked then return nil, invalid end
    local snap, problem = registry.snapshot()
    if not snap then return nil, tostring(problem) end
    local state, serr = snap:state()
    if not state then return nil, tostring(serr) end
    return M.expand_hub(state, math.floor(snap:version():id()), root, local_node)
end

-- Shared incoming-package check for Hub libraries (uses the same admission rules).
function M.check_incoming_package(entry: Object, admitted_types: {[string]: boolean}, shipped: {[string]: boolean},
    namespace_owners: {[string]: {[string]: boolean}}, component: string): string?
    local problem = incoming.problems(incoming.facts(entry), admitted_types, function(ref: string): boolean return shipped[ref] == true end)[1]
    if problem then return "package entry " .. tostring(entry.id) .. " " .. problem.message end
    if policy_groups.KINDS[tostring(entry.kind)] then
        local refusal = policy_groups.refusal(tostring(entry.id), policy_groups.groups(tostring(entry.id), entry.data), function(ns: string): boolean
            local set = namespace_owners[ns] or {}
            local first = next(set)
            return first == component and next(set, first) == nil
        end)
        if refusal then return refusal end
    end
    return nil
end

return M

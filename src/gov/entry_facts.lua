-- SPDX-License-Identifier: MIT
-- What an entry declares, decoded once from its registry form as the runtime
-- reads it: identity, authority, startup and what it reaches. Admission alone
-- judges these facts.
local funcs = require("funcs")
local bounds = require("bounds")
local canonical = require("canonical")
local artifact = require("artifact")
local policy_groups = require("policy_groups")
local incoming = require("incoming")

local M = {}

type Object = {[string]: unknown}
type Refusal = {code: string, target: string?, message: string, remedy: string}
type Policy = {id: string, actions: {string}, resources: {string}, effect: string, expression: string?, groups: {string}}
type Binding = {entry: string, contract: string, methods: {string}, policies: {string}}
type Migration = {id: string, database: string, database_id: string?, ordinal: integer, checksum: string, source: string, dependencies: {string}}
type EntryFacts = {
    id: string, kind: string, package: string,
    modules: {string}, policies: {string}, groups: {string},
    actors: {string}, security_groups: {string}, meta_type: string?,
    command: boolean, role: boolean, application_ref: string?,
    binding_defaults: {string}, binding_methods: {Binding}, runs: {string}, reach: {{power: string, of: string, ref: string?}}, databases: {{of: string, ref: string?}},
    targets: {{entry: string, path: string}},
    auto_start: boolean, migrations: {Migration},
    config_lists: {string}, config_empty: {string},
    application_problem: string?, application_unplaced: boolean,
    load_error: string?, launch_fields: {string}, launch_refs: {string}, logins: {string}, executables: {string}, claims: {string},
    policy: Policy?,
}

function M.refusal(code: string, target: string?, message: string, remedy: string?): Refusal
    return {code = code, target = target, message = message, remedy = remedy or "fix the reported issue and submit a new artifact"}
end

function M.namespace_of(id: string): string
    return id:match("^([^:]+):") or ""
end

local namespace_of = M.namespace_of

-- Optional Lua syntax check via bee.gov:source_load (eval_runner).
local function check_lua_source(source: string): string?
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

-- An authority field is a list of names; any other shape reads as no
-- authority, so it is refused instead of skipped.
local function authority_names(id: string, field: string, raw: unknown): ({string}?, Refusal?)
    if raw == nil then return {}, nil end
    local rows = bounds.array(raw, 256)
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

-- fields reads an object that decides authority. The runtime matches field
-- names in any letter case and, when an entry starts, fills in ${env:...}
-- values and *_env fields; content that relies on either is refused, since it
-- would run with other values than the ones judged here.
local function fields(id: string, label: string, raw: unknown, fixed: boolean): (Object?, Refusal?)
    local object = raw == nil and {} or bounds.object(raw)
    local problem = not object and "must be an object" or nil
    for name, value in pairs(object or {}) do
        if not name:match("^[a-z0-9_]+$") then problem = "has the field " .. name .. "; field names are lower case"
        elseif fixed and (name:match("_env$") or (type(value) == "string" and value:find("${", 1, true))) then
            problem = "takes " .. name .. " from the environment when it starts"
        end
    end
    if not object or problem then
        return nil, M.refusal("CONFIG_SHAPE", id, "field " .. label .. " " .. tostring(problem), "declare " .. label .. " as an object of plain values, or omit it")
    end
    return object, nil
end

-- The identities Bee looks a driver up by, which an entry takes.
function M.identity_claims(meta: Object, data: Object): {string}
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

function M.policy(raw: Object): Policy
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

-- named reports whether a rule's action or resource names one of names: one of
-- them exactly, or a pattern narrower than everything that matches one.
local function named(value: string, names: {string}): boolean
    if value == "*" then return false end
    local pattern = "^" .. value:gsub("[^%w*]", "%%%0"):gsub("%*", ".*") .. "$"
    for _, name in ipairs(names) do
        if name:match(pattern) then return true end
    end
    return false
end

-- The service list reads the supervisor, which holds services' raw error text.
local DIAGNOSTIC_ACTIONS = {"bee.diagnostics.read", "bee.diagnostics.record", "bee.processes.services"}
local DIAGNOSTIC_RESOURCES = {"bee.diagnostics:recent", "bee.diagnostics:record", "bee:diagnostics_files",
    "bee.apps.processes:services"}

-- diagnostics_authority is what of the authority over raw failure causes a rule
-- names. The person's shell alone holds it, so content that names it is
-- refused. A rule over everything names none of it and is broad authority.
function M.diagnostics_authority(policy: Policy): string?
    if policy.effect == "deny" then return nil end
    for _, action in ipairs(policy.actions) do
        if action:sub(1, 16) == "bee.diagnostics." or named(action, DIAGNOSTIC_ACTIONS) then return action end
    end
    for _, resource in ipairs(policy.resources) do
        if named(resource, DIAGNOSTIC_RESOURCES) then return resource end
    end
    return nil
end

-- covers reports whether a rule's list reaches name; an empty list is
-- everything.
local function covers(list: {string}, name: string): boolean
    for _, value in ipairs(list) do
        if value == "*" or named(value, {name}) then return true end
    end
    return #list == 0
end

-- reaches_causes reports whether a rule that names no diagnostics authority
-- still lets its holder read the kept causes, so the person approving it is told.
function M.reaches_causes(policy: Policy): boolean
    if policy.effect == "deny" then return false end
    return (covers(policy.actions, "fs.get") or covers(policy.actions, "bee.diagnostics.read"))
        and covers(policy.resources, "bee:diagnostics_files")
end

local LAUNCH_TYPES: {[string]: boolean} = {["bee.launch_definition"] = true, ["bee.launch_policy"] = true}
local RUNS: {[string]: string} = {["http.endpoint"] = "func", ["process.service"] = "process"}

-- The fields that place an entry on the host or connect it to something
-- outside its package, each with the power it takes: refs name an entry, which
-- may be the package's own.
type Reach = {field: string, power: string, ref: boolean?, meta: boolean?, list: boolean?}
local MIDDLEWARE: Reach = {field = "middleware", power = "middleware", list = true}
local REACH: {[string]: {Reach}} = {
    ["process.service"] = {{field = "host", power = "host", ref = true}},
    ["http.service"] = {{field = "addr", power = "listens"}},
    ["http.router"] = {{field = "server", power = "routes", ref = true, meta = true}, MIDDLEWARE,
        {field = "post_middleware", power = "middleware", list = true}},
    ["http.endpoint"] = {{field = "router", power = "answers", ref = true, meta = true}},
    ["http.static"] = {{field = "server", power = "serves", ref = true, meta = true},
        {field = "fs", power = "serves_folder", ref = true}, MIDDLEWARE},
    ["db.sql.sqlite"] = {{field = "file", power = "database_file"}},
    ["db.sql.postgres"] = {{field = "host", power = "database_server"}},
    ["db.sql.mysql"] = {{field = "host", power = "database_server"}},
    ["env.variable"] = {{field = "storage", power = "variable", ref = true}},
    ["fs.directory"] = {{field = "directory", power = "folder"}},
}

function M.read(entry: artifact.Entry, pkg: string, check_source: boolean?): (EntryFacts?, Refusal?)
    local data, data_err = bounds.object(entry.data) or {}, nil
    if entry.kind ~= "registry.entry" and entry.kind ~= "ns.definition" then data, data_err = fields(entry.id, "data", entry.data, false) end
    if not data then return nil, data_err end
    local meta = bounds.object(entry.meta) or {}
    local inc = incoming.facts(entry)
    local mods, mods_err = authority_names(entry.id, "modules", data.modules)
    if not mods then return nil, mods_err end

    -- A registry.entry runs nothing: only an object there reads as security.
    local function scoped(raw: unknown): unknown return entry.kind == "registry.entry" and bounds.object(raw) or (entry.kind ~= "registry.entry" and raw or nil) end
    local lc, lc_err = fields(entry.id, "lifecycle", scoped(data.lifecycle), true)
    if not lc then return nil, lc_err end
    local pol_refs: {string}, sec_groups: {string}, actors: {string} = {}, {}, {}
    for label, declared in pairs({["security"] = data.security, ["lifecycle.security"] = lc.security}) do
        local scope, scope_err = fields(entry.id, label, scoped(declared), true)
        if not scope then return nil, scope_err end
        local named, named_err = authority_names(entry.id, "security.policies", scope.policies)
        if not named then return nil, named_err end
        for _, p in ipairs(named) do pol_refs[#pol_refs + 1] = p end
        local joined, joined_err = authority_names(entry.id, "security.groups", scope.groups)
        if not joined then return nil, joined_err end
        for _, group in ipairs(policy_groups.groups(entry.id, {groups = joined})) do sec_groups[#sec_groups + 1] = group end
        local selected = fields(entry.id, label .. ".actor", scope.actor, true)
        if scope.actor ~= nil then actors[#actors + 1] = selected and bounds.id(selected.id) or "" end
    end
    table.sort(pol_refs)

    local policy: Policy? = nil
    if policy_groups.KINDS[entry.kind] then
        local rules, rules_err = fields(entry.id, "policy", data.policy, true)
        if not rules then return nil, rules_err end
        for field, raw in pairs({groups = data.groups, actions = rules.actions, resources = rules.resources}) do
            local _, names_err = authority_names(entry.id, field, type(raw) == "string" and {raw} or raw)
            if names_err then return nil, names_err end
        end
        policy = M.policy(entry)
    end

    local binding_methods: {Binding}, binding_defaults: {string} = {}, {}
    if entry.kind == "contract.binding" and data.contracts ~= nil then
        for _, raw_c in ipairs(bounds.array(data.contracts, 256) or {data.contracts}) do
            local c, c_err = fields(entry.id, "contracts", raw_c, true)
            if not c then return nil, c_err end
            local cid, methods = bounds.id(c.contract), c.methods == nil and {} or bounds.object(c.methods)
            local mlist: {string} = {}
            for _, target in pairs(methods or {}) do mlist[#mlist + 1] = bounds.id(target) or "" end
            table.sort(mlist)
            if not cid or not methods or mlist[1] == "" then
                return nil, M.refusal("CONFIG_SHAPE", entry.id, "binding does not name its contract and the function of each method", "name them as text identifiers")
            end
            if c.default == true then binding_defaults[#binding_defaults + 1] = cid end
            binding_methods[#binding_methods + 1] = {entry = entry.id, contract = cid, methods = mlist, policies = pol_refs}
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

    local reach: {{power: string, of: string, ref: string?}} = {}
    for _, item in ipairs(REACH[entry.kind] or {}) do
        local holder = item.meta and (data.meta == nil and meta or bounds.object(data.meta) or {}) or data
        local variable, value = holder[item.field .. "_env"], holder[item.field]
        local names, names_err = authority_names(entry.id, item.field, item.list and value or value ~= nil and {value} or nil)
        if not names then return nil, names_err end
        if variable ~= nil then
            reach[#reach + 1] = {power = item.power, of = "that the variable " .. tostring(variable) .. " names"}
        elseif #names > 0 then
            local name = table.concat(names, ", ")
            reach[#reach + 1] = {power = item.power, of = name, ref = item.ref and (name:find(":", 1, true) and name or namespace_of(entry.id) .. ":" .. name) or nil}
        end
    end

    -- A store keeps its data in the database it names.
    local databases: {{of: string, ref: string?}} = {}
    if entry.kind == "store.sql" then
        local named, named_err = authority_names(entry.id, "database", data.database ~= nil and {data.database} or nil)
        if not named then return nil, named_err end
        if data.database_env ~= nil then databases[1] = {of = "that the variable " .. tostring(data.database_env) .. " names"}
        elseif named[1] then databases[1] = {of = named[1], ref = named[1]:find(":", 1, true) and named[1] or namespace_of(entry.id) .. ":" .. named[1]} end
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
        local after, after_err = authority_names(entry.id, "meta.depends_on", meta.depends_on)
        if not after then return nil, after_err end
        migrations[1] = {id = entry.id, database = bounds.id(meta.target_db) or "", ordinal = ord or 0,
            checksum = canonical.digest({data = data, target_db = meta.target_db}) or "", source = src, dependencies = after}
    end

    local cfg_lst, cfg_emp, cfg_err = artifact.config_shapes(data)
    if not cfg_lst or not cfg_emp then return nil, M.refusal("INVALID", entry.id, cfg_err or "entry configuration shape is invalid") end

    -- What a launch declares: the fields it sets, the entries it runs under
    -- and the logins it asks for.
    local launch_fields: {string}, launch_refs: {string}, logins: {string}, executables: {string} = {}, {}, {}, {}
    if LAUNCH_TYPES[inc.meta_type or ""] then
        for field, value in pairs(data) do
            if value ~= false then launch_fields[#launch_fields + 1] = field end
        end
        table.sort(launch_fields)
        for _, field in ipairs({"binding_ref", "policy_ref"}) do
            if data[field] ~= nil then launch_refs[#launch_refs + 1] = tostring(data[field]) end
        end
        for _, path in pairs(bounds.object(data.executables) or {}) do executables[#executables + 1] = tostring(path) end
        for _, field in ipairs({"credentials", "private_credentials", "docker_credentials"}) do
            local named, named_err = authority_names(entry.id, field, data[field])
            if not named then return nil, named_err end
            for _, name in ipairs(named) do logins[#logins + 1] = name end
        end
    end

    local load_err: string? = nil
    if check_source == true and entry.kind:match("%.lua$") and type(data.source) == "string" then
        local raw_err = check_lua_source(data.source :: string)
        if raw_err then load_err = format_syntax_error(entry.id, data.source :: string, raw_err) end
    end

    return {
        id = entry.id, kind = entry.kind, package = pkg,
        modules = mods, policies = pol_refs, groups = policy and policy.groups or {},
        actors = actors, security_groups = sec_groups, meta_type = inc.meta_type,
        command = inc.command, role = inc.role, application_ref = inc.application_ref,
        binding_defaults = binding_defaults, binding_methods = binding_methods, runs = runs, reach = reach, databases = databases,
        targets = targets,
        auto_start = lc.auto_start == true, migrations = migrations,
        config_lists = cfg_lst, config_empty = cfg_emp,
        application_problem = artifact.application_problem(entry),
        application_unplaced = artifact.application_unplaced(entry),
        load_error = load_err, launch_fields = launch_fields, launch_refs = launch_refs, logins = logins, executables = executables, claims = M.identity_claims(meta, data),
        policy = policy,
    }, nil
end

return M

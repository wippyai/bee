-- SPDX-License-Identifier: MIT
-- Every entry whose code can reach the private state check holds the action
-- the check asks for. The entries are found from the sources the registry
-- runs: a function reaches the check when it names, directly or through the
-- functions it names, a function of bee.node:private_check.
local test = require("test")
local registry = require("registry")
local security = require("security")
local bounds = require("bounds")

local CHECK = "bee.node:private_check"
local ACTION = "bee.node.private_state.ask"
local RESOURCE = "bee.node:private_state"

-- INHERITS names each reaching entry that declares no policy holding the
-- action, with the scope it runs in: a policy group its callers enter, or the
-- entry whose process spawns it without replacing actor or scope.
local INHERITS: {[string]: {group: string?, spawned_by: string?}} = {
    ["bee.node.binding:catalog"] = {group = "bee.node.security:workspace_catalog"},
    ["bee.hub.binding:backend"] = {group = "bee.hub.security:execution_scope"},
    ["bee.hub.service:worker"] = {group = "bee.hub.security:execution_scope"},
    ["bee.harness.service:presentation_executor"] = {spawned_by = "bee.harness.service:presentation_owner"},
}

-- returned is the library a module hands on whole, whose functions are then
-- its methods.
type Module = {chunks: {[string]: string}, aliases: {[string]: string}, returned: string?}
type Entry = {id: string, kind: string, meta: {[string]: unknown}, data: {[string]: unknown}}

local function namespace_of(id: string): string return id:match("^(.-):") or "" end
local function full(ref: string, namespace: string): string
    return ref:find(":", 1, true) and ref or namespace .. ":" .. ref
end

-- plain drops comments and string contents, which name nothing.
local function plain(source: string): string
    local text = source:gsub("%-%-%[%[.-%]%]", ""):gsub("%[%[.-%]%]", "''"):gsub('\\\\', ""):gsub('\\"', ""):gsub("\\'", "")
    text = text:gsub('"[^"\n]*"', "''"):gsub("'[^'\n]*'", "''"):gsub("%-%-[^\n]*", "")
    return text
end

local function defined(line: string): string?
    if line:find("^%s") then return nil end
    return line:match("^local function ([%w_]+)") or line:match("^function M%.([%w_]+)") or line:match("^function ([%w_]+)")
        or line:match("^M%.([%w_]+)%s*=") or line:match("^local ([%w_]+)%s*[:=]")
end

local function module_of(entry: Entry): Module
    local source = tostring(entry.data.source or "")
    local imports = bounds.object(entry.data.imports) or {}
    local aliases: {[string]: string} = {}
    for name, alias in source:gmatch('local ([%w_]+) = require%("([%w_]+)"%)') do
        local target = imports[alias]
        if type(target) == "string" then aliases[name] = full(target, namespace_of(entry.id)) end
    end
    local chunks: {[string]: string} = {}
    local current = ""
    for line in (plain(source) .. "\n"):gmatch("([^\n]*)\n") do
        local name = defined(line)
        if name and name ~= "M" and not aliases[name] then current = name
        elseif line:find("^return") or line:find("^local M[%s:]") then current = "" end
        if not (aliases[line:match("^local ([%w_]+)") or ""]) then chunks[current] = (chunks[current] or "") .. line .. "\n" end
    end
    local handed = plain(source):match("\nreturn ([%w_]+)%s*$")
    return {chunks = chunks, aliases = aliases, returned = handed and aliases[handed] or nil}
end

local function reaches(modules: {[string]: Module}, root: string, method: string): boolean
    local seen: {[string]: boolean} = {}
    local queue: {{id: string, name: string}} = {{id = root, name = method}}
    local function push(id: string, name: string)
        local key = id .. "#" .. name
        if not seen[key] then seen[key] = true; queue[#queue + 1] = {id = id, name = name} end
    end
    local at = 1
    seen[root .. "#" .. method] = true
    while at <= #queue do
        local item = queue[at]
        at = at + 1
        local module = modules[item.id]
        if module and module.returned and item.name ~= "*" and not module.chunks[item.name] then
            push(module.returned, item.name)
        elseif module then
            local texts: {string} = {}
            if item.name ~= "*" and module.chunks[item.name] then texts[1] = module.chunks[item.name]
            else for _, text in pairs(module.chunks) do texts[#texts + 1] = text end end
            for _, text in ipairs(texts) do
                for before, word, after in text:gmatch("()([%a_][%w_]*)()") do
                    local previous = before > 1 and text:sub(before - 1, before - 1) or ""
                    local field = text:match("^%.([%a_][%w_]*)", after)
                    local target = module.aliases[word]
                    -- A name being declared or assigned, and a table key, name no function.
                    local declares = text:match("^%s*:", after) or text:match("^%s*=[^=]", after)
                    if previous == ":" or (previous == "." and text:sub(before - 2, before - 2) ~= ".") or declares then
                    elseif target == CHECK then
                        if field then return true end
                    elseif target then
                        local imported = modules[target]
                        if not field then push(target, "*")
                        elseif imported and (imported.chunks[field] or imported.returned) then push(target, field) end
                    elseif word == "M" then
                        if field and module.chunks[field] then push(item.id, field) end
                    elseif module.chunks[word] and word ~= item.name then
                        push(item.id, word)
                    end
                end
            end
        end
    end
    return false
end

local function declared(value: unknown): ({string}, {string})
    local security_of = bounds.object(value) or {}
    local policies: {string}, groups: {string} = {}, {}
    for _, id in ipairs(bounds.array(security_of.policies, 64) or {}) do policies[#policies + 1] = tostring(id) end
    for _, id in ipairs(bounds.array(security_of.groups, 16) or {}) do groups[#groups + 1] = tostring(id) end
    return policies, groups
end

local function allows(security_of: unknown, namespace: string): boolean
    local policies, groups = declared(security_of)
    local actor = security.new_actor("bee.node.scope")
    for _, id in ipairs(policies) do
        local policy = assert(security.policy(full(id, namespace)))
        if policy:evaluate(actor, ACTION, RESOURCE) == "allow" then return true end
    end
    for _, group in ipairs(groups) do
        local scope = assert(security.named_scope(full(group, namespace)))
        if scope:evaluate(actor, ACTION, RESOURCE) == "allow" then return true end
    end
    return false
end

local function define_tests()
    test.describe("the private state check's callers", function()
        test.it("hold its action, every one of them", function()
            local modules: {[string]: Module} = {}
            local runnable: {Entry} = {}
            local services: {Entry} = {}
            for _, kind in ipairs({"library.lua", "function.lua", "process.lua", "process.service"}) do
                for _, raw in ipairs(assert(registry.find({[".kind"] = kind}))) do
                    local entry: Entry = {id = tostring(raw.id), kind = kind, meta = bounds.object(raw.meta) or {}, data = bounds.object(raw.data) or {}}
                    local own = entry.id:sub(1, 4) == "bee." or entry.id:sub(1, 4) == "bee:"
                    if own and entry.id:sub(1, 10) ~= "bee.tests." and entry.meta.type ~= "test_support" then
                        if kind == "process.service" then services[#services + 1] = entry
                        else
                            modules[entry.id] = module_of(entry)
                            if kind ~= "library.lua" then runnable[#runnable + 1] = entry end
                        end
                    end
                end
            end
            local reaching, missing = 0, {}
            for _, entry in ipairs(runnable) do
                -- The check itself answers under its own policies.
                if entry.id ~= RESOURCE and reaches(modules, entry.id, tostring(entry.data.method)) then
                    reaching = reaching + 1
                    local namespace = namespace_of(entry.id)
                    local held = allows(entry.data.security, namespace)
                    local command = bounds.object(entry.meta.command)
                    if command and command.security ~= nil then held = allows(command.security, namespace) end
                    local served = 0
                    for _, service in ipairs(services) do
                        if full(tostring(service.data.process), namespace_of(service.id)) == entry.id then
                            served = served + 1
                            local lifecycle = bounds.object(service.data.lifecycle) or {}
                            if not allows(lifecycle.security, namespace_of(service.id)) then
                                missing[#missing + 1] = service.id
                            end
                        end
                    end
                    if served > 0 and not command then held = true end
                    local inherited = INHERITS[entry.id]
                    if inherited and inherited.group then held = allows({groups = {inherited.group}}, namespace) end
                    if inherited and inherited.spawned_by then
                        local spawner = assert(registry.get(inherited.spawned_by))
                        held = allows((bounds.object(spawner.data) or {}).security, namespace_of(inherited.spawned_by))
                    end
                    if not held then missing[#missing + 1] = entry.id end
                end
            end
            table.sort(missing)
            test.is_true(reaching > 20, "the sources are read: " .. tostring(reaching))
            test.eq(table.concat(missing, "\n"), "")
        end)
    end)
end

return test.run_cases(define_tests)

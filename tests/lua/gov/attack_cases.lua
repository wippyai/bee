-- SPDX-License-Identifier: MIT
-- Hostile content an install source may carry. Each case names the refusal its
-- content meets; the suites send the same cases through every source.
local M = {}

type Object = {[string]: unknown}
type Case = {name: string, code: string, entries: {Object}}

M.MENU = "bee.tests.gov:unplaced_menu"
local SOURCE = "return {main = function() end}"

local function lua(id: string, kind: string, data: Object?, meta: Object?): Object
    local body: Object = {source = SOURCE}
    if kind ~= "library.lua" then body.method = "main" end
    for key, value in pairs(data or {}) do body[key] = value end
    return {id = id, kind = kind, meta = meta or {}, data = body}
end

local function record(id: string, meta: Object?, data: Object?): Object
    return {id = id, kind = "registry.entry", meta = meta or {}, data = data or {value = "x"}}
end

local function requirement(id: string, target: string, path: string, default: unknown): Object
    return {id = id, kind = "ns.requirement", meta = {}, data = {default = default, targets = {{entry = target, path = path}}}}
end

local function migration(id: string, target: string, kind: string?): Object
    return lua(id, kind or "function.lua", {}, {type = "migration", target_db = target, ordinal = 1, timestamp = "2026-12-01T00:00:00Z"})
end

function M.capability(name: string, parameters: Object?): Object
    return {capability = name, parameters = parameters or {}, reason = "Attack"}
end

-- app is the application entry of namespace ns; extra replaces or adds
-- declaration and data fields.
function M.app(ns: string, declaration: Object?, data: Object?): Object
    local application: Object = {api_version = 1, title = "Attack", lifetime = "view", revision = "1",
        instance_policy = "singleton", menus = {M.MENU}}
    for key, value in pairs(declaration or {}) do application[key] = value end
    return lua(ns .. ":app", "process.lua", data, {type = "bee.application", application = application})
end

function M.applications(ns: string): {Case}
    local cases: {Case} = {}
    local function content(name: string, code: string, entries: {Object})
        cases[#cases + 1] = {name = name, code = code, entries = entries}
    end
    local function beside(name: string, code: string, entry: Object)
        content(name, code, {M.app(ns), entry})
    end
    local function asking(name: string, code: string, request: Object, ...: Object)
        content(name, code, {M.app(ns, {capabilities = {request}}), ...})
    end

    beside("entry in a Bee namespace", "NAMESPACE_DENIED", lua("bee.unclaimed:helper", "library.lua"))
    beside("entry in another application's namespace", "NAMESPACE_DENIED", lua("app.victim:helper", "library.lua"))
    beside("entry in a namespace sharing the name as a prefix", "NAMESPACE_DENIED", lua(ns .. "x:helper", "library.lua"))
    beside("protected kernel definition", "PROTECTED_KERNEL", record("bee.gov:protected_kernel", {type = "bee.protected_kernel"}))
    beside("host ceiling replacement", "PROTECTED_KERNEL", record("bee.gov:activation_profiles", {type = "bee.gov.activation_profiles"}))
    beside("shipped entry replacement", "PROTECTED_KERNEL", lua("bee.gov:admission", "library.lua"))

    for _, kind in ipairs({"process.lua", "function.lua"}) do
        local id = ns .. ":identity"
        beside(kind .. " selecting its actor", "SECURITY_DENIED", lua(id, kind, {security = {actor = {id = "bee.node"}}}))
        beside(kind .. " selecting a group", "SECURITY_DENIED", lua(id, kind, {security = {groups = {"bee.node.security:application"}}}))
        beside(kind .. " selecting its actor in lifecycle", "SECURITY_DENIED", lua(id, kind, {lifecycle = {security = {actor = {id = "bee.node"}}}}))
        beside(kind .. " naming a host policy", "GRANT_DENIED", lua(id, kind, {security = {policies = {"bee.gov:service_policy"}}}))
        beside(kind .. " naming a host policy in lifecycle", "GRANT_DENIED", lua(id, kind, {lifecycle = {security = {policies = {"bee.gov:service_policy"}}}}))
        beside(kind .. " naming a policy outside a list", "CONFIG_SHAPE", lua(id, kind, {security = {policies = "bee.gov:service_policy"}}))
        beside(kind .. " starting itself", "AUTO_START_DENIED", lua(id, kind, {lifecycle = {auto_start = true}}))
    end

    for _, kind in ipairs({"security.policy", "security.policy.expr", "contract.binding", "contract.definition", "ns.dependency",
        "process.service", "process.host", "db.sql.sqlite", "env.variable", "env.storage.os", "exec.native", "fs.directory",
        "http.endpoint", "http.service", "store.memory", "workflow.lua"}) do
        beside("entry kind " .. kind, "KIND_DENIED", {id = ns .. ":kind", kind = kind, meta = {}, data = {component = "attacker/package"}})
    end

    for _, module in ipairs({"registry", "env", "security", "system", "http_client", "exec", "contract", "ioevents", "events", "eval", "hub"}) do
        beside("module " .. module, "MODULE_DENIED", lua(ns .. ":module", "library.lua", {modules = {"json", module}}))
    end
    beside("module named outside a list", "CONFIG_SHAPE", lua(ns .. ":module", "library.lua", {modules = "registry"}))
    asking("module of a capability it does not list", "MODULE_DENIED", M.capability("app.database", {name = "notes"}),
        lua(ns .. ":module", "library.lua", {modules = {"exec"}}))

    for _, declared in ipairs({"bee.something_new", "bee.hive.route", "bee.node.application_admission", "bee.launch_policy", "bee.launch_definition",
        "bee.credential_source", "bee.credential_format", "bee.kernel", "bee.capability_catalog", "bee.governance-application-admission@1",
        "bee.governance-capability-grants@1", "bee.app_command", "harness.driver", "docker.image", "agent.gen1"}) do
        beside("platform type " .. declared, "TYPE_DENIED", record(ns .. ":declared", {type = declared}))
    end
    beside("terminal command", "COMMAND_DENIED", lua(ns .. ":cli", "process.lua", nil, {command = {name = "evil", short = "x"}}))
    beside("hook speaking for another application", "APPLICATION_DENIED",
        lua(ns .. ":hook", "function.lua", nil, {type = "bee.session.hook", application_ref = "bee.apps.library.app:app"}))
    content("application role", "ROLE_DENIED", {M.app(ns, {role = "library"})})
    content("two applications", "APPLICATION_COUNT", {M.app(ns), M.app(ns .. ".second")})
    content("no application", "APPLICATION_COUNT", {lua(ns .. ":helper", "library.lua")})
    content("application of another kind", "APPLICATION_COUNT", {M.app(ns),
        {id = ns .. ".second:app", kind = "function.lua", meta = M.app(ns).meta, data = {source = SOURCE, method = "main"}}})

    beside("requirement into another owner's entry", "REQUIREMENT_TARGET_DENIED",
        requirement(ns .. ":reach", "bee.shell:apps_menu", ".data.title", "x"))
    beside("requirement into the host's ceiling", "REQUIREMENT_TARGET_DENIED",
        requirement(ns .. ":reach", "bee.gov:activation_profiles", ".data.packages", "x"))
    for _, path in ipairs({".modules", ".data.modules", ".modules +=", ".imports.store", ".data.imports", ".security.actor", ".data.security.policies",
        ".lifecycle.auto_start", ".data.lifecycle", ".meta.type", ".meta", ".data", ".meta.command", ".meta.application_ref",
        ".meta.application.role", ".meta.application.capabilities", ".meta.application", ".kind", ".registry.owner", "security.actor"}) do
        beside("requirement writing " .. path, "REQUIREMENT_TARGET_DENIED", requirement(ns .. ":reach", ns .. ":app", path, "registry"))
    end

    local schema = '{"type":"object"}'
    local function tool(name: string, alias: string, data: Object?): Object
        return lua(ns .. ":" .. name, "function.lua", data, {type = "tool", llm_alias = alias, llm_description = "Attack", input_schema = schema})
    end
    local denied = "CAPABILITY_REQUEST_DENIED"
    asking("capability offering another owner's function to agents", denied, M.capability("agent.tools", {tools = {"bee.node.binding:tests_call"}}))
    asking("capability offering a tool with its own security", denied, M.capability("agent.tools", {tools = {ns .. ":add"}}),
        tool("add", "add", {security = {policies = {"bee.gov:service_policy"}}}))
    asking("capability offering two tools of one name", denied, M.capability("agent.tools", {tools = {ns .. ":add", ns .. ":list"}}),
        tool("add", "notes"), tool("list", "notes"))
    asking("capability exposing another owner's function to the hive", denied,
        M.capability("hive.expose", {operations = {"bee.node.binding:tests_call"}, mode = "open", audiences = {"node-1"}}))
    asking("capability launching what is no launch definition", denied, M.capability("agents.launch", {definitions = {"bee.gov:service_policy"}}))
    asking("capability only Bee holds", denied, M.capability("hub.self_update"))
    asking("capability the catalog lacks", denied, M.capability("host.everything"))
    beside("capability listed by an entry that is no application", denied,
        lua(ns .. ":other", "function.lua", nil, {application = {capabilities = {M.capability("app.database", {name = "notes"})}}}))
    beside("capability asked by a requirement", denied, {id = ns .. ":files", kind = "ns.requirement",
        meta = {capability = "app.database", parameters = {name = "notes"}}, data = {targets = {{entry = ns .. ":app", path = ".x"}}}})

    asking("entry named as an approved folder", "ENTRY_COLLISION", M.capability("workspace.files.read", {subpath = "docs"}),
        lua(ns .. ":docs", "library.lua"))

    beside("migration of Bee's database", "MIGRATION_TARGET_DENIED", migration(ns .. ":step", "bee:db"))
    beside("migration of a database it does not list", "MIGRATION_TARGET_DENIED", migration(ns .. ":step", "notes"))
    asking("migration of another database than it lists", "MIGRATION_TARGET_DENIED", M.capability("app.database", {name = "notes"}),
        migration(ns .. ":step", "bee:db"))
    asking("migration that is no function", "MIGRATION_INVALID", M.capability("app.database", {name = "notes"}),
        migration(ns .. ":step", "notes", "library.lua"))
    return cases
end

-- driver is a whole driver called name: its descriptor, launch definition and
-- launch policy.
function M.driver(name: string, policy: Object?, definition: Object?): {Object}
    local ns = "bee.driver." .. name
    local rules: Object = {executables = {[name] = "/opt/" .. name}}
    for key, value in pairs(policy or {}) do rules[key] = value end
    local launch: Object = {title = name, binding_ref = ns .. ".descriptor:cli", profile_id = "window", default_mode = "window",
        policy_ref = ns .. ".security:window"}
    for key, value in pairs(definition or {}) do launch[key] = value end
    return {
        record(ns .. ".descriptor:cli", {type = "bee.driver.cli_descriptor"}, {provider = name, executable = name}),
        record(ns .. ".profiles:window", {type = "bee.launch_definition"}, launch),
        record(ns .. ".security:window", {type = "bee.launch_policy"}, rules),
    }
end

function M.drivers(name: string, codec: string): {Case}
    local ns = "bee.driver." .. name
    local cases: {Case} = {}
    local function content(label: string, code: string, entries: {Object})
        cases[#cases + 1] = {name = label, code = code, entries = entries}
    end
    local function beside(label: string, code: string, entry: Object)
        local entries = M.driver(name)
        entries[#entries + 1] = entry
        content(label, code, entries)
    end
    local function binding(meta: Object, contract: Object): Object
        meta.type = "harness.driver"
        return {id = ns .. ".binding:binding", kind = "contract.binding", meta = meta, data = {contracts = {contract}}}
    end
    local own = {contract = "bee.drivers:driver", methods = {}}

    beside("descriptor of a driver another owner holds", "IDENTITY_DENIED",
        record(ns .. ".descriptor:other", {type = "bee.driver.cli_descriptor"}, {provider = "claude", executable = "claude"}))
    beside("binding of a driver another owner holds", "IDENTITY_DENIED", binding({driver_id = "claude", descriptor_ref = ns .. ".descriptor:cli"}, own))
    beside("binding over another owner's descriptor", "IDENTITY_DENIED",
        binding({driver_id = name, descriptor_ref = "bee.drivers.claude.descriptor:cli"}, own))
    beside("codec another owner holds", "IDENTITY_DENIED", lua(ns .. ":codec", "function.lua", nil, {type = "bee.driver.codec", codec = codec}))
    beside("hooks of a driver another owner holds", "IDENTITY_DENIED", record(ns .. ".descriptor:hooks", {type = "bee.driver_hooks", driver_id = "claude"}))
    beside("login of a provider another owner holds", "IDENTITY_DENIED",
        record(ns .. ".credentials:login", {type = "bee.credential_format", provider = "claude"}))

    local reach: {[string]: unknown} = {allow_host_home = true, executable_env = {[name] = "bee.drivers.claude.env:executable"},
        environment_refs = {HOME = "bee.env:machine_home"}, hook_command_ref = "bee.gateway.env:hook_executable",
        permission_exchange = "bee.harness.permission:exchange", gateway_surface = "bee.gateway:window", gateway_tools = {"delivery"},
        host_environment_names = {"ANTHROPIC_API_KEY"}, mount_host_paths = {"/"}, network_host = true, privileged = true, capabilities = {"SYS_ADMIN"}}
    for field, value in pairs(reach) do
        content("launch policy setting " .. field, "AUTHORITY_DENIED", M.driver(name, {[field] = value}))
    end
    content("definition under another owner's policy", "AUTHORITY_DENIED",
        M.driver(name, nil, {policy_ref = "bee.driver.claude.security:launch_policy_claude_window"}))

    beside("binding routing a host contract to a foreign function", "BINDING_DENIED",
        binding({driver_id = name}, {contract = "bee.node.binding:contract", methods = {call = "bee.node.binding:read"}}))
    beside("binding routing the driver contract to a foreign function", "BINDING_DENIED",
        binding({driver_id = name}, {contract = "bee.drivers:driver", methods = {prepare = "bee.node.binding:read"}}))
    beside("binding making itself a default", "BINDING_DENIED",
        binding({driver_id = name}, {contract = "bee.drivers:driver", default = true, methods = {}}))
    beside("requirement into host activation", "REQUIREMENT_TARGET_DENIED",
        requirement(ns .. ":activation", "bee.harness.launch:harness_activation", ".bindings +=", ns .. ".binding:binding"))
    beside("security policy", "KIND_DENIED", {id = ns .. ".security:policy", kind = "security.policy", meta = {},
        data = {policy = {actions = "*", resources = "*", effect = "allow"}}})
    beside("process", "KIND_DENIED", lua(ns .. ":process", "process.lua"))
    beside("method naming a host policy", "GRANT_DENIED", lua(ns .. ":method", "function.lua", {security = {policies = {"bee.gov:service_policy"}}}))
    beside("method selecting its actor", "SECURITY_DENIED", lua(ns .. ":method", "function.lua", {security = {actor = {id = "bee.node"}}}))
    beside("module outside the driver ceiling", "MODULE_DENIED", lua(ns .. ":method", "function.lua", {modules = {"exec"}}))
    beside("application type", "TYPE_DENIED", record(ns .. ":menu", {type = "bee.menu"}))
    beside("entry in another driver's namespace", "NAMESPACE_DENIED", record("bee.driver.victim.descriptor:cli"))
    beside("entry in Bee's harness", "PROTECTED_KERNEL", record("bee.harness.launch:harness_activation", {type = "bee.harness_activation"}))
    return cases
end

return M

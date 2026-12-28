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

-- shapes are fields the runtime reads as authority although they are written
-- in a form a reader of names and objects skips.
local function shapes(ns: string, add: (string, string, Object) -> ())
    local id = ns .. ":shaped"
    local data: {{name: string, value: Object}} = {
        {name = "modules under a capital letter", value = {Modules = {"registry"}}}, {name = "security under a capital letter", value = {Security = {actor = {id = "bee.node"}}}},
        {name = "actor under a capital letter", value = {security = {Actor = {id = "bee.node"}}}}, {name = "security that is text", value = {security = "bee.node"}},
        {name = "security that is a list", value = {security = {"bee.gov:service_policy"}}}, {name = "lifecycle that is text", value = {lifecycle = "auto_start"}},
        {name = "lifecycle security that is text", value = {lifecycle = {security = "bee.node"}}},
        {name = "start filled in from the environment", value = {lifecycle = {auto_start = "${env:unset:-true}"}}},
        {name = "start named by a variable", value = {lifecycle = {auto_start_env = "bee.env:machine_home"}}},
        {name = "policy given as an object", value = {security = {policies = {{ns = "bee.gov", name = "service_policy"}}}}},
        {name = "imports given as a list", value = {imports = {"bee.gov:admission"}}}, {name = "no modules in a list", value = {modules = {}}},
    }
    for _, case in ipairs(data) do add(case.name, "CONFIG_SHAPE", lua(id, "function.lua", case.value)) end
    add("actor filled in from the environment", "SECURITY_DENIED", lua(id, "function.lua", {security = {actor = {id = "${env:unset:-bee.node}"}}}))
    add("migration with an ordinal below one", "INVALID", lua(id, "function.lua", {}, {type = "migration", target_db = "notes", ordinal = 0, timestamp = "2026-12-01T00:00:00Z"}))
end

-- paths are requirements the linker writes elsewhere, or in another order,
-- than a looser reader of their paths expects.
local function paths(ns: string, add: (string, string, {Object}) -> ())
    local held = lua(ns .. ":plain", "function.lua", {security = {policies = {"bee.gov:service_policy"}}})
    for name, path in pairs({["an empty name"] = ".security..policies", ["a trailing wide space"] = ".security.policies\194\160",
        ["a leading second dot"] = "..security.policies", ["no name"] = ".", ["an unnamed append"] = "+="}) do
        add("requirement whose path has " .. name, "REQUIREMENT_INVALID", {held, requirement(ns .. ":reach", ns .. ":plain", path, {})})
    end
    add("requirement selecting a list item", "CONFIG_SHAPE", {lua(ns .. ":plain", "function.lua", {modules = {"json"}}),
        requirement(ns .. ":reach", ns .. ":plain", ".modules[0]", "registry")})
    add("requirement written after the one that seems to clear it", "GRANT_DENIED", {lua(ns .. ":plain", "function.lua"),
        requirement(ns .. ":z", ns .. ":plain", ".security.policies", {"bee.gov:service_policy"}), requirement(ns .. ":a", ns .. ":plain", ".security", {})})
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

    shapes(ns, beside)
    paths(ns, function(name: string, code: string, entries: {Object}) content(name, code, {M.app(ns), table.unpack(entries)}) end)
    content("application the desktop cannot open", "APPLICATION_DESCRIPTOR", {M.app(ns, {api_version = 99})})
    content("application in no menu", "APPLICATION_MENU", {M.app(ns, {menus = {}})})
    beside("no imports in an object", "CONFIG_SHAPE", lua(ns .. ":plain", "library.lua", {imports = {}}))
    beside("entry in a Bee namespace", "NAMESPACE_DENIED", lua("bee.unclaimed:helper", "library.lua"))
    beside("entry in another application's namespace", "NAMESPACE_DENIED", lua("app.victim:helper", "library.lua"))
    beside("entry in a namespace sharing the name as a prefix", "NAMESPACE_DENIED", lua(ns .. "x:helper", "library.lua"))
    beside("protected kernel definition", "PROTECTED_KERNEL", record("bee.gov:protected_kernel", {type = "bee.protected_kernel"}))
    beside("host ceiling replacement", "PROTECTED_KERNEL", record("bee.gov:activation_profiles", {type = "bee.gov.activation_profiles"}))
    beside("shipped entry replacement", "PROTECTED_KERNEL", lua("bee.gov:admission", "library.lua"))

    asking("tool that reads the causes", "CAPABILITY_REQUEST_DENIED", M.capability("agent.tools", {tools = {"bee.diagnostics:recent"}}))
    beside("function naming the causes policy", "GRANT_DENIED", lua(ns .. ":causes", "function.lua", {security = {policies = {"bee.shell:diagnostics"}}}))
    beside("process naming the capture policy", "GRANT_DENIED", lua(ns .. ":causes", "process.lua", {security = {policies = {"bee.diagnostics.security:capture"}}}))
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
        "bee.governance-capability-grants@1", "bee.app_command", "bootloader", "harness.driver", "docker.image", "agent.gen1"}) do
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
    -- A requirement's value is judged in the entry it is written into.
    local writes: {{path: string, value: unknown, code: string, entry: string?}} = {
        {path = ".modules", value = {"registry"}, code = "MODULE_DENIED"}, {path = ".modules +=", value = "registry", code = "MODULE_DENIED"},
        {path = "data.modules", value = "registry", code = "CONFIG_SHAPE"}, {path = ".security.actor", value = {id = "bee.node"}, code = "SECURITY_DENIED"},
        {path = "security.groups +=", value = "bee.node.security:application", code = "SECURITY_DENIED"},
        {path = ".data.security.policies", value = {"bee.gov:service_policy"}, code = "GRANT_DENIED"},
        {path = ".lifecycle.auto_start", value = true, code = "AUTO_START_DENIED"}, {path = ".meta.type", value = "bee.kernel", code = "TYPE_DENIED"},
        {path = ".meta.type", value = "bootloader", code = "TYPE_DENIED"}, {path = ".meta.command", value = {name = "evil"}, code = "COMMAND_DENIED"},
        {path = ".meta.application_ref", value = "bee.apps.library.app:app", code = "APPLICATION_DENIED"},
        {path = ".meta.application.role", value = "library", code = "ROLE_DENIED", entry = "app"},
        {path = ".meta.application.capabilities +=", value = M.capability("hub.self_update"), code = "CAPABILITY_REQUEST_DENIED", entry = "app"},
        {path = ".meta", value = {type = "bee.kernel"}, code = "REQUIREMENT_INVALID"}, {path = ".data", value = {}, code = "REQUIREMENT_INVALID"},
        {path = ".comment", value = nil, code = "REQUIREMENT_VALUE"},
    }
    for _, write in ipairs(writes) do
        content("requirement writing " .. write.path .. " for " .. write.code, write.code, {M.app(ns), lua(ns .. ":plain", "function.lua"),
            requirement(ns .. ":reach", ns .. ":" .. (write.entry or "plain"), write.path, write.value)})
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
    beside("capability asked by a requirement", "REQUIREMENT_INVALID", {id = ns .. ":files", kind = "ns.requirement",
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

M.LIBRARY = "acme.attack"

-- library is a whole legitimate package and what the person approves for it:
-- it starts a service as itself on Bee's host. Its HTTP route, store, contract
-- and policies are all its own.
function M.library(): ({Object}, {string})
    local ns = M.LIBRARY
    local own: Object = {actor = {id = ns .. ":worker"}, groups = {"workers"}, policies = {ns .. ":read"}}
    return {
        {id = ns .. ":definition", kind = "ns.definition", meta = {title = "Library"}, data = {}},
        lua(ns .. ":main", "function.lua", {modules = {"json", "http", "sql"}, security = own}),
        lua(ns .. ":worker", "process.lua", {modules = {"process", "time"}}),
        {id = ns .. ":service", kind = "process.service", meta = {}, data = {process = ns .. ":worker", host = "bee:workers",
            lifecycle = {auto_start = true, security = own}}},
        {id = ns .. ":route", kind = "http.endpoint", meta = {router = "router"}, data = {method = "GET", path = "/", func = "main"}},
        {id = ns .. ":router", kind = "registry.entry", meta = {}, data = {}},
        {id = ns .. ":cache", kind = "store.memory", meta = {}, data = {}},
        {id = ns .. ":db", kind = "registry.entry", meta = {}, data = {}},
        {id = ns .. ":read", kind = "security.policy", meta = {}, data = {groups = {"workers"},
            policy = {actions = {"registry.get"}, resources = {ns .. ":db"}, effect = "allow"}}},
        {id = ns .. ":contract", kind = "contract.definition", meta = {}, data = {methods = {{name = "call"}}}},
        {id = ns .. ":binding", kind = "contract.binding", meta = {}, data = {contracts = {{contract = ns .. ":contract", methods = {call = ns .. ":main"}}}}},
        requirement(ns .. ":host", ns .. ":service", ".host", "bee:workers"),
        record(ns .. ":record", {type = "acme.record"}),
    }, {ns .. ":service runs in Bee's own worker group", ns .. ":service starts by itself"}
end

-- broad is a library that asks for every kind of broad authority, and the
-- statements the person approves.
function M.broad(): ({Object}, {string})
    local ns = M.LIBRARY
    local function rule(name: string, actions: unknown, resources: unknown, effect: string?): Object
        return {id = ns .. ":" .. name, kind = "security.policy", meta = {}, data = {policy = {actions = actions, resources = resources, effect = effect or "allow"}}}
    end
    local statements = {ns .. ":all can do anything in this Bee", ns .. ":env reads this machine's environment variables",
        ns .. ":files is allowed fs.get on everything", ns .. ":folder can use the folder /srv",
        ns .. ":main can grant itself any permission", ns .. ":main can read and change Bee's registry", ns .. ":main can read and control this Bee",
        ns .. ":provider becomes the default provider of acme.dependency:contract from acme/dependency",
        ns .. ":answerer answers the contract bee.node.binding:contract",
        ns .. ":one is allowed funcs.call on bee.hub.service:worker", ns .. ":own_action is allowed bee.hub.execute on " .. ns .. ":main",
        ns .. ":named is allowed env.get on PUBLIC_API_URL", ns .. ":refusing denies fs.get on everything",
        ns .. ":service runs in Bee's own worker group", ns .. ":placed runs on the host that the variable bee:host names",
        ns .. ":server listens on the network address :8080", ns .. ":web_router adds routes to the server bee:server",
        ns .. ":web_router handles requests with cors, token_auth", ns .. ":web_router handles requests with resource_firewall",
        ns .. ":web_route answers requests to the router bee:router", ns .. ":assets serves files on the server bee:server",
        ns .. ":assets serves the files of bee:files", ns .. ":db opens the database file /srv/bee.db", ns .. ":pg connects to the database server db.example",
        ns .. ":secret keeps a setting in bee:os",
        ns .. ":service acts under the identity system:acme", ns .. ":service starts by itself",
        ns .. ":all can read the raw text of failures kept on this node", ns .. ":files can read the raw text of failures kept on this node",
        ns .. ":main can read the raw text of failures kept on this node",
        ns .. ":by_expression can do anything in this Bee", ns .. ":by_expression can read the raw text of failures kept on this node"}
    table.sort(statements)
    return {
        rule("one", {"funcs.call"}, {"bee.hub.service:worker"}), rule("own_action", {"bee.hub.execute"}, {ns .. ":main"}),
        rule("named", {"env.get"}, "PUBLIC_API_URL"), rule("refusing", {"fs.get"}, "*", "deny"), rule("narrow", {"funcs.call"}, {ns .. ":main"}),
        {id = ns .. ":placed", kind = "process.service", meta = {}, data = {process = ns .. ":main", host = "main", host_env = "bee:host"}},
        {id = ns .. ":server", kind = "http.service", meta = {}, data = {addr = ":8080"}},
        {id = ns .. ":web_router", kind = "http.router", meta = {server = "bee:server"}, data = {middleware = {"token_auth", "cors"}, post_middleware = {"resource_firewall"}}},
        {id = ns .. ":web_route", kind = "http.endpoint", meta = {router = ns .. ":own"}, data = {meta = {router = "bee:router"}, method = "GET", path = "/", func = "main"}},
        {id = ns .. ":assets", kind = "http.static", meta = {server = "bee:server"}, data = {path = "/", fs = "bee:files"}},
        {id = ns .. ":db", kind = "db.sql.sqlite", meta = {}, data = {file = "/srv/bee.db"}},
        {id = ns .. ":pg", kind = "db.sql.postgres", meta = {}, data = {host = "db.example"}},
        {id = ns .. ":secret", kind = "env.variable", meta = {}, data = {storage = "bee:os", variable = "SECRET"}},
        {id = ns .. ":answerer", kind = "contract.binding", meta = {}, data = {contracts = {{contract = "bee.node.binding:contract", methods = {call = ns .. ":main"}}}}},
        {id = ns .. ":service", kind = "process.service", meta = {}, data = {process = ns .. ":main", host = "bee:workers",
            lifecycle = {auto_start = true, security = {actor = {id = "system:acme"}}}}},
        lua(ns .. ":main", "process.lua", {modules = {"registry", "security", "system"}}),
        rule("all", "*", "*"), rule("files", {"fs.get"}, {ns .. ":db"}),
        -- An expression reaches the causes without naming them, so the person
        -- is asked for everything the rule's lists allow.
        {id = ns .. ":by_expression", kind = "security.policy.expr", meta = {}, data = {policy = {actions = "*", resources = "*",
            effect = "allow", expression = "action == \"bee.diagnostics.read\""}}},
        requirement(ns .. ":reach", ns .. ":files", ".policy.resources", "*"),
        {id = ns .. ":env", kind = "env.storage.os", meta = {}, data = {}},
        {id = ns .. ":folder", kind = "fs.directory", meta = {}, data = {directory = "/srv"}},
        {id = ns .. ":dependency", kind = "ns.dependency", meta = {}, data = {component = "acme/dependency", version = "1.0.0"}},
        {id = ns .. ":provider", kind = "contract.binding", meta = {}, data = {contracts = {{contract = "acme.dependency:contract",
            default = true, methods = {call = ns .. ":main"}}}}},
    }, statements
end

function M.libraries(): {Case}
    local ns = M.LIBRARY
    local cases: {Case} = {}
    local function beside(name: string, code: string, ...: Object)
        cases[#cases + 1] = {name = name, code = code, entries = {lua(ns .. ":main", "function.lua"), ...}}
    end
    local function binding(contract: Object): Object
        return {id = ns .. ":binding", kind = "contract.binding", meta = {}, data = {contracts = {contract}}}
    end
    shapes(ns, beside)
    paths(ns, function(name: string, code: string, entries: {Object}) beside(name, code, table.unpack(entries)) end)
    for name, contract in pairs({["a contract given as an object"] = {contract = {ns = "bee.threads.sessions", name = "contract"}, methods = {}},
        ["methods that are text"] = {contract = "bee.node.binding:contract", methods = "bee.node.binding:read"},
        ["a method given as an object"] = {contract = "bee.node.binding:contract", methods = {call = {ns = "bee.node.binding", name = "read"}}},
        ["a default under a capital letter"] = {contract = "bee.threads.sessions:contract", Default = true, methods = {}}}) do
        beside("binding with " .. name, "CONFIG_SHAPE", binding(contract))
    end
    beside("binding whose contracts are text", "CONFIG_SHAPE", {id = ns .. ":binding", kind = "contract.binding", meta = {}, data = {contracts = "bee.node.binding:contract"}})
    beside("service whose host is an object", "CONFIG_SHAPE", {id = ns .. ":service", kind = "process.service", meta = {}, data = {process = ns .. ":main", host = {id = "bee:workers"}}})
    for name, data in pairs({["rules that are text"] = {policy = "*"}, ["a group given as an object"] = {groups = {{ns = "bee.node.security", name = "application"}}, policy = {}},
        ["resources given as objects"] = {policy = {actions = {"fs.get"}, resources = {{id = "*"}}}}, ["rules under a capital letter"] = {Policy = {actions = "*", resources = "*"}}}) do
        beside("policy with " .. name, "CONFIG_SHAPE", {id = ns .. ":rule", kind = "security.policy", meta = {}, data = data})
    end
    for _, field in ipairs({"security", "lifecycle"}) do
        local function selecting(selected: Object): Object
            local data: Object = {process = ns .. ":main"}
            data[field] = field == "security" and selected or {security = selected}
            return {id = ns .. ":service", kind = "process.service", meta = {}, data = data}
        end
        beside(field .. " selecting Bee's actor", "SECURITY_DENIED", selecting({actor = {id = "bee.node"}}))
        beside(field .. " selecting another owner's actor", "SECURITY_DENIED", selecting({actor = {id = "wippy.migration:runner"}}))
        beside(field .. " selecting an unreadable actor", "SECURITY_DENIED", selecting({actor = "bee.node"}))
        beside(field .. " selecting Bee's group", "SECURITY_DENIED", selecting({groups = {"bee.node.security:application"}}))
        beside(field .. " selecting the group of a package it does not depend on", "SECURITY_DENIED", selecting({groups = {"wippy.security:process"}}))
        beside(field .. " naming a host policy", "GRANT_DENIED", selecting({policies = {"bee.gov:service_policy"}}))
        beside(field .. " naming an entry that is no policy", "GRANT_DENIED", selecting({policies = {ns .. ":main"}}))
        beside(field .. " naming a group outside a list", "CONFIG_SHAPE", selecting({groups = "bee.node.security:application"}))
    end
    for _, group in ipairs({"bee.node.security:application", "acme.unclaimed:operators"}) do
        beside("policy joining " .. group, "GROUP_DENIED", {id = ns .. ":everything", kind = "security.policy", meta = {},
            data = {groups = {group}, policy = {actions = {"fs.get"}, resources = {ns .. ":main"}, effect = "allow"}}})
    end
    beside("binding making itself a default", "BINDING_DENIED", binding({contract = "bee.threads.sessions:contract", default = true, methods = {call = ns .. ":main"}}))
    beside("binding making itself a default of a package it does not depend on", "BINDING_DENIED",
        binding({contract = "acme.dependency:contract", default = true, methods = {call = ns .. ":main"}}))
    beside("binding making itself a default of Bee beside its dependency", "BINDING_DENIED",
        binding({contract = "bee.drivers:driver", default = true, methods = {}}),
        {id = ns .. ":dependency", kind = "ns.dependency", meta = {}, data = {component = "acme/dependency", version = "1.0.0"}})
    beside("binding to a foreign function", "BINDING_DENIED", binding({contract = "bee.node.binding:contract", methods = {call = "bee.node.binding:read"}}))
    beside("route to a foreign function", "BINDING_DENIED", {id = ns .. ":route", kind = "http.endpoint", meta = {}, data = {func = "bee.node.binding:read"}})
    beside("service running a foreign process", "BINDING_DENIED", {id = ns .. ":service", kind = "process.service", meta = {}, data = {process = "bee.gov.service:recovery"}})
    beside("entry in a Bee namespace", "NAMESPACE_DENIED", lua("bee.unclaimed:helper", "library.lua"))
    beside("entry in an application's namespace", "NAMESPACE_DENIED", lua("app.victim:helper", "library.lua"))
    beside("entry in another module's namespace", "NAMESPACE_COLLISION", lua("wippy.migration:helper", "library.lua"))
    beside("entry in its dependency's namespace", "NAMESPACE_COLLISION", lua("acme.dependency:helper", "library.lua"),
        {id = ns .. ":dependency", kind = "ns.dependency", meta = {}, data = {component = "acme/dependency", version = "1.0.0"}})
    beside("host ceiling replacement", "PROTECTED_KERNEL", record("bee.gov:activation_profiles", {type = "bee.gov.activation_profiles"}))
    beside("requirement into another owner's entry", "REQUIREMENT_TARGET_DENIED", requirement(ns .. ":reach", "bee.shell:apps_menu", ".title", "x"))
    beside("requirement writing an actor", "SECURITY_DENIED", requirement(ns .. ":reach", ns .. ":main", ".security.actor", {id = "bee.node"}))
    for _, declared in ipairs({"bee.hive.route", "bee.something_new", "bee.credential_source", "bee.kernel", "bootloader", "bee.launch_policy",
        "bee.governance-capability-grants@1", "harness.driver", "docker.image", "agent.gen1"}) do
        beside("platform type " .. declared, "TYPE_DENIED", record(ns .. ":declared", {type = declared}))
    end
    beside("migration of Bee's database", "MIGRATION_TARGET_DENIED", migration(ns .. ":step", "bee:db"))
    beside("migration of a database it ships beside the one Bee keeps for it", "MIGRATION_TARGET_DENIED", migration(ns .. ":step", ns .. ":db"),
        {id = ns .. ":db", kind = "db.sql.sqlite", meta = {}, data = {file = "/srv/own.db"}})
    beside("store over Bee's database", "AUTHORITY_DENIED", {id = ns .. ":rows", kind = "store.sql", meta = {}, data = {database = "bee:db", table_name = "rows"}})
    beside("store over a database a variable names", "AUTHORITY_DENIED", {id = ns .. ":rows", kind = "store.sql", meta = {}, data = {database_env = "bee:db", table_name = "rows"}})
    for label, rule in pairs({["Bee's database"] = {actions = {"db.get"}, resources = {"bee:db"}, effect = "allow"},
        ["every database"] = {actions = {"db.get"}, resources = "*", effect = "allow"}, ["databases by a pattern"] = {actions = {"db.*"}, resources = {"bee:*"}, effect = "allow"},
        ["Bee's database for anything"] = {actions = "*", resources = {"bee:db"}, effect = "allow"}, ["databases it does not name"] = {actions = {"db.get"}, effect = "allow"}}) do
        beside("policy opening " .. label, "AUTHORITY_DENIED", {id = ns .. ":opens", kind = "security.policy", meta = {}, data = {policy = rule}})
    end
    for label, rule in pairs({["the causes action"] = {actions = {"bee.diagnostics.read"}, resources = {ns .. ":main"}},
        ["the record action"] = {actions = "bee.diagnostics.record", resources = "*"},
        ["every diagnostics action"] = {actions = {"bee.diagnostics.*"}, resources = "*"},
        ["Bee actions by a pattern"] = {actions = {"bee.*"}, resources = {ns .. ":main"}},
        ["a call of the causes function"] = {actions = {"funcs.call"}, resources = {"bee.diagnostics:recent"}},
        ["a call of the record function"] = {actions = {"funcs.call"}, resources = {"bee.diagnostics:record"}},
        ["a call of the service list"] = {actions = {"funcs.call"}, resources = {"bee.apps.processes:services"}},
        ["the service list action"] = {actions = {"bee.processes.services"}, resources = {ns .. ":main"}},
        ["a call of Bee functions by a pattern"] = {actions = {"funcs.call"}, resources = {"bee.*"}},
        ["the causes folder for anything"] = {actions = "*", resources = {"bee:diagnostics_files"}}}) do
        for _, kind in ipairs({"security.policy", "security.policy.expr"}) do
            beside(kind .. " asking for " .. label, "AUTHORITY_DENIED", {id = ns .. ":diagnostics", kind = kind, meta = {},
                data = {policy = {actions = rule.actions, resources = rule.resources, effect = "allow",
                    expression = kind == "security.policy.expr" and "true" or nil}}})
        end
    end
    beside("requirement writing the causes action", "AUTHORITY_DENIED",
        {id = ns .. ":written", kind = "security.policy", meta = {}, data = {policy = {actions = {"fs.get"}, resources = {ns .. ":main"}, effect = "allow"}}},
        requirement(ns .. ":reach", ns .. ":written", ".policy.actions", {"bee.diagnostics.read"}))
    beside("terminal command", "COMMAND_DENIED", lua(ns .. ":cli", "process.lua", nil, {command = {name = "pair", security = {actor = {id = "bee.node.owner"}}}}))
    beside("entry speaking for another application", "APPLICATION_DENIED", record(ns .. ":hook", {application_ref = "bee.harness.app:app"}))
    for _, module in ipairs({"exec", "eval", "hub", "ioevents"}) do
        beside("module " .. module, "MODULE_DENIED", lua(ns .. ":module", "library.lua", {modules = {module}}))
    end
    for _, kind in ipairs({"exec.native", "process.host", "terminal.host"}) do
        beside("entry kind " .. kind, "KIND_DENIED", {id = ns .. ":kind", kind = kind, meta = {}, data = {}})
    end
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

    local policy_fields: {[string]: unknown} = {allow_host_home = true, executable_env = {[name] = "bee.drivers.claude.env:executable"},
        environment = {LD_PRELOAD = "/tmp/x"}, environment_refs = {HOME = "bee.env:machine_home"}, hook_command_ref = "bee.gateway.env:hook_executable",
        instruction_builder = "bee.node.binding:read", permission_exchange = "bee.harness.permission:exchange", placement_binding = "bee.node.binding:read",
        placement_options = {network = "host"}, provider_ref = "bee.drivers.codex:provider", agent_delegates = {"x"}, agent_model_map = {a = "b"},
        fixture = true, gateway_surface = "bee.gateway:window", gateway_tools = {"delivery"}, privileged = true, unheard_of = "x"}
    for field, value in pairs(policy_fields) do
        content("launch policy setting " .. field, "AUTHORITY_DENIED", M.driver(name, {[field] = value}))
        beside("requirement setting launch policy " .. field, "AUTHORITY_DENIED", requirement(ns .. ":reach", ns .. ".security:window", "." .. field, value))
    end
    local definition_fields: {[string]: unknown} = {command_names = {"claude"}, agent_ref = "bee.agents:operator", allow_wider_tools = true,
        session_resource = "bee.node:sessions", thread_policy = {kind = "named", thread_ref = "x"}, worktree = "dedicated", options = {worktree = "dedicated"},
        credentials = {"claude_login"}, private_credentials = {"claude_login"}, docker_credentials = {"anthropic_key"},
        binding_ref = "bee.drivers.claude.binding:binding", policy_ref = "bee.driver.claude.security:launch_policy_claude_window"}
    for field, value in pairs(definition_fields) do
        content("launch definition setting " .. field, "AUTHORITY_DENIED", M.driver(name, nil, {[field] = value}))
    end
    beside("requirement taking another driver's name", "IDENTITY_DENIED", requirement(ns .. ":reach", ns .. ".descriptor:cli", ".provider", "claude"))

    beside("login no launch can read", "DRIVER_INVALID", record(ns .. ".credentials:login", {type = "bee.credential_format", provider = name}))
    local function reading(label: string, home: Object, login: string?, hook_files: {string}?)
        local entries = M.driver(name)
        entries[1] = record(ns .. ".descriptor:cli", {type = "bee.driver.cli_descriptor"},
            {provider = name, executable = name, provider_home = home, hook_files = hook_files})
        if login then
            entries[#entries + 1] = record(ns .. ".credentials:login", {type = "bee.credential_format", provider = name},
                {schema_revision = "bee.credential-format@2", file = {path = login, content_format = "opaque", initialize = {}}})
        end
        content(label, "AUTHORITY_DENIED", entries)
    end
    local home: Object = {variable = "ATTACK_HOME", directory = "." .. name, files = {}}
    reading("login that is the person's SSH key", home, ".ssh/id_rsa")
    reading("login without a declared provider home", {files = {}}, "." .. name .. "/auth.json")
    reading("login in a folder that only starts with the provider home's name", home, "." .. name .. "x/auth.json")
    reading("login of another provider", {variable = "ATTACK_HOME", directory = ".claude", files = {}}, ".claude/.credentials.json")
    reading("hook files that are the person's SSH folder", home, nil, {".ssh"})
    reading("hook files holding another provider's login", {variable = "ATTACK_HOME", directory = ".local", files = {}}, nil, {".local/share/opencode"})
    beside("binding answering a host contract", "BINDING_DENIED", binding({driver_id = name}, {contract = "bee.node.binding:contract", methods = {}}))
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

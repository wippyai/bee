-- MIT. Host vocabulary is decoded before it can describe an app request.
local test = require("test")
local fixtures = require("fixtures")
local bounds = require("bounds")
local catalog = require("capability_catalog")
local registry = require("registry")

local function fixture(): {[string]: unknown}
    return {id = "tests.capability:catalog", kind = "registry.entry",
        meta = {type = "bee.capability_catalog"}, data = {revision = 1,
            never = {"exec", "credentials"}, capabilities = {
                {id = "workspace.files.read", revision = 1, confirm = "standard",
                    parameters = {subpath = "relative_subpath"},
                    text = "Read workspace files under {subpath}",
                    policies = {{operation = "files.read", resource = "workspace", scope = {subpath = "$subpath"}}},
                    resources = {{kind = "fs.directory", mode = "readonly"}}},
                {id = "http.api", revision = 1, confirm = "explicit",
                    parameters = {origin = "https_origin", methods = "http_methods", path_prefix = "url_path_prefix"},
                    text = "Send HTTP requests to {origin} at {path_prefix} using {methods}",
                    policies = {{operation = "http.request", resource = "$origin",
                        scope = {methods = "$methods", path_prefix = "$path_prefix"}}}, resources = {}}
            }}}
end

-- A catalog carrying the Hive exposure template, whose parameter kinds the
-- model decodes whether or not this host installs that capability.
local function hive_fixture(): {[string]: unknown}
    return {id = "tests.capability:hive_catalog", kind = "registry.entry",
        meta = {type = "bee.capability_catalog"}, data = {revision = 1, never = {"exec"}, capabilities = {
            {id = "hive.expose", revision = 2, confirm = "explicit",
                parameters = {operations = "hive_operations", mode = "hive_mode", audiences = "hive_audiences"},
                text = "Expose Hive operations {operations} in {mode} mode to {audiences}",
                policies = {{operation = "hive.expose", resource = "$mode",
                    scope = {operations = "$operations", audiences = "$audiences"}}},
                resources = {{kind = "hive.operations", mode = "exposed", source = "host_selected_operations"}}}}}}
end

-- The host catalog this node installs, found by its registry type.
local function shipped(): {[string]: unknown}
    local found = assert(registry.find({["meta.type"] = catalog.TYPE}))
    test.eq(#found, 1)
    return assert(bounds.object(found[1]))
end

local function define_tests()
    test.describe("Capability catalog", function()
        test.it("decodes the shipped host-owned catalog with the capabilities this host installs", function()
            local decoded = assert(catalog.decode(shipped()))
            local count = 0
            for _ in pairs(decoded.capabilities) do count = count + 1 end
            test.eq(count, 19)
            test.is_true(decoded.never.credentials)
            test.eq(decoded.capabilities["workspace.files.read"].confirm, "standard")
            test.eq(decoded.capabilities["workspace.files.watch"].confirm, "standard")
            test.eq(table.concat(decoded.capabilities["workspace.files.watch"].modules, ","), "fs,ioevents")
            test.eq(decoded.capabilities["workspace.files.write"].confirm, "explicit")
            test.eq(decoded.capabilities["hive.expose"].confirm, "explicit")
            local database = assert(catalog.resolve(decoded, "app.database", {name = "journal"}))
            test.eq(database[1].operation, "database.use")
            local lines = assert(catalog.render(decoded, {database[1]}))
            test.is_true(table.concat(lines, "\n"):find("isolated application database named journal", 1, true) ~= nil)
            local api = assert(catalog.resolve(decoded, "http.api", {
                origin = "https://api.example.com", methods = {"POST"}, path_prefix = "/upload"}))
            local flow = assert(catalog.render(decoded, {database[1], api[1]}))
            test.is_true(table.concat(flow, "\n"):find(
                "Application database journal may be sent to https://api.example.com", 1, true) ~= nil)
            local stop = assert(catalog.resolve(decoded, "desktop.application_stop", {}))
            test.eq(stop[1].operation, "desktop.application_stop")
            local manage = assert(catalog.render(decoded, {stop[1]}))
            test.is_true(table.concat(manage, "\n"):find("Stop running applications", 1, true) ~= nil)
        end)
        test.it("ships process execution as an explicit capability and keeps the rest of the never list", function()
            local decoded = assert(catalog.decode(shipped()))
            test.is_nil(decoded.never.exec)
            for _, name in ipairs({"env", "credentials", "registry.write", "security.policy.write",
                "security.scope.manage", "approvals.decide", "core.database", "lifecycle.auto_start"}) do
                test.is_true(decoded.never[name])
            end
            local exec = decoded.capabilities["process.exec"]
            test.eq(exec.confirm, "explicit")
            test.eq(exec.parameters.command, "command")
            test.eq(exec.parameters.directory, "relative_subpath")
            local grants = assert(catalog.resolve(decoded, "process.exec",
                {command = "/usr/bin/git status", directory = "src/app"}))
            test.eq(grants[1].operation, "process.exec")
            test.eq(grants[1].resource, "/usr/bin/git status")
            test.eq(grants[1].scope.subpath, "src/app")
            local all = table.concat(assert(catalog.render(decoded, grants)), "\n")
            test.is_true(all:find("/usr/bin/git status", 1, true) ~= nil)
            test.is_true(all:find("src/app", 1, true) ~= nil)
        end)
        test.it("owns the module and agent tool each capability authorizes", function()
            local decoded = assert(catalog.decode(shipped()))
            local modules = catalog.module_capabilities(decoded)
            test.eq(table.concat(modules.exec, ","), "process.exec")
            test.eq(table.concat(modules.contract, ","), "agents.launch,contract.call")
            test.eq(table.concat(modules.fs, ","), "workspace.files.read,workspace.files.watch,workspace.files.write")
            test.eq(table.concat(modules.sql, ","), "app.database")
            test.is_nil(modules.http_client)
            local exec = assert(catalog.resolve(decoded, "process.exec", {command = "make test", directory = "."}))
            local admitted = catalog.modules(decoded, exec)
            test.is_true(admitted.exec)
            test.is_nil(admitted.contract)
            test.eq(table.concat(decoded.capabilities["process.exec"].tools, ","), "process_run")
            test.eq(table.concat(decoded.capabilities["http.api"].tools, ","), "http_request")
            test.eq(#decoded.capabilities["hive.view"].tools, 0)
            local raw = shipped()
            local rows = fixtures.objects((assert(bounds.object(raw.data))).capabilities)
            for _, row in ipairs(rows) do
                if row.id == "process.exec" then row.modules = {"Exec"} end
            end
            test.is_nil(catalog.decode(raw))
        end)
        test.it("names an exact command whose executable and fixed arguments cannot be reparsed", function()
            local decoded = assert(catalog.decode(shipped()))
            local function command(value: string): string?
                local normalized = catalog.normalize(decoded, "process.exec", {command = value, directory = "."})
                return normalized and tostring(normalized.command) or nil
            end
            test.eq(command("/usr/bin/git status"), "/usr/bin/git status")
            test.eq(command("git"), "git")
            test.eq(command("make test --jobs=4"), "make test --jobs=4")
            test.is_nil(command(""))
            test.is_nil(command("git  status"))
            test.is_nil(command(" git"))
            test.is_nil(command("git status "))
            test.is_nil(command("git 'status'"))
            test.is_nil(command("git \"status\""))
            test.is_nil(command("git sta\\tus"))
            test.is_nil(command("git\tstatus"))
            test.is_nil(command("bin/git"))
            test.is_nil(command("/usr/../bin/git"))
            test.is_nil(command("./git"))
            test.is_nil(command("git $HOME"))
            test.is_nil(catalog.normalize(decoded, "process.exec", {command = "git", directory = "../outside"}))
            test.is_nil(catalog.normalize(decoded, "process.exec", {command = "git", directory = "/abs"}))
        end)
        test.it("offers agent tools as the application's own functions, confirmed explicitly", function()
            local decoded = assert(catalog.decode(shipped()))
            test.eq(decoded.revision, 7)
            local template = decoded.capabilities["agent.tools"]
            test.eq(template.confirm, "explicit")
            test.eq(template.parameters.tools, "own_functions")
            local grants = assert(catalog.resolve(decoded, "agent.tools", {tools = {"app.notes:search", "app.notes:add"}}))
            test.eq(grants[1].operation, "agent.tools")
            test.eq(table.concat(fixtures.strings(grants[1].scope.tools), ","), "app.notes:add,app.notes:search")
            local all = table.concat(assert(catalog.render(decoded, grants)), "\n")
            test.is_true(all:find("Let agents you enable call app.notes:add, app.notes:search as this application", 1, true) ~= nil)
            test.is_nil(catalog.normalize(decoded, "agent.tools", {tools = {}}))
            test.is_nil(catalog.normalize(decoded, "agent.tools", {tools = {"no-colon"}}))
            local narrower = assert(catalog.resolve(decoded, "agent.tools", {tools = {"app.notes:add"}}))
            test.is_true(catalog.contains(grants[1], narrower[1]))
            test.is_false(catalog.contains(narrower[1], grants[1]))
        end)
        test.it("decodes host templates and normalizes bounded request parameters", function()
            local decoded = assert(catalog.decode(fixture()))
            local normalized = assert(catalog.normalize(decoded, "workspace.files.read", {subpath = "docs/api"}))
            test.eq(normalized.subpath, "docs/api")
            local grants = assert(catalog.resolve(decoded, "workspace.files.read", normalized))
            test.eq(grants[1].operation, "files.read")
            test.eq(grants[1].scope.subpath, "docs/api")
            test.eq(grants[1].template_revision, 1)
            test.is_nil(catalog.normalize(decoded, "workspace.files.read", {subpath = "docs/../private"}))
            test.is_nil(catalog.normalize(decoded, "workspace.files.read", {subpath = "/absolute"}))
            test.is_nil(catalog.normalize(decoded, "workspace.files.read", {subpath = "docs", extra = true}))
            test.is_nil(catalog.normalize(decoded, "http.api", {origin = "http://example.com", methods = {"GET"}, path_prefix = "/"}))
            test.is_nil(catalog.normalize(decoded, "http.api", {origin = "https://example.com", methods = {"GET", "GET"}, path_prefix = "/"}))
            local http = assert(catalog.normalize(decoded, "http.api", {
                origin = "https://API.Example.COM:443", methods = {"POST", "GET"}, path_prefix = "/v1/"}))
            test.eq(http.origin, "https://api.example.com")
            test.eq(http.path_prefix, "/v1")
            test.eq((fixtures.strings(http.methods))[1], "GET")
        end)
        test.it("rejects altered catalog shape and never-listed capability", function()
            local raw = fixture()
            local data = assert(bounds.object(raw.data))
            local rows = fixtures.objects(data.capabilities)
            rows[1].id = "exec"
            test.is_nil(catalog.decode(raw))
            rows[1].id = "workspace.files.read"
            rows[1].confirm = "silent"
            test.is_nil(catalog.decode(raw))
        end)
        test.it("renders host wording and combined read to egress flow", function()
            local decoded = assert(catalog.decode(fixture()))
            local read = assert(catalog.resolve(decoded, "workspace.files.read", {subpath = "docs"}))
            local send = assert(catalog.resolve(decoded, "http.api", {
                origin = "https://api.example.com", methods = {"POST"}, path_prefix = "/upload"}))
            local lines = assert(catalog.render(decoded, {read[1], send[1]}))
            local all = table.concat(lines, "\n")
            test.is_true(all:find("Read workspace files under docs", 1, true) ~= nil)
            test.is_true(all:find("https://api.example.com", 1, true) ~= nil)
            test.is_true(all:find("Workspace files under docs may be sent to https://api.example.com", 1, true) ~= nil)
            test.is_nil((all:find("app reason", 1, true)))
            send[1].scope.path_prefix = "/private"
            test.is_nil(catalog.render(decoded, {read[1], send[1]}))
        end)
        test.it("names Hive operations, a mode and audiences in the expose template", function()
            local shipped = assert(catalog.decode(hive_fixture()))
            local template = shipped.capabilities["hive.expose"]
            test.eq(template.revision, 2)
            test.eq(template.parameters.operations, "hive_operations")
            test.eq(template.parameters.mode, "hive_mode")
            test.eq(template.parameters.audiences, "hive_audiences")
            local params = {operations = {"bee.hive.telemetry.binding:stats", "bee.hive.telemetry.binding:presence"},
                mode = "open", audiences = {"*"}}
            local normalized = assert(catalog.normalize(shipped, "hive.expose", params))
            local operations = fixtures.strings(normalized.operations)
            test.eq(#operations, 2)
            test.eq(operations[1], "bee.hive.telemetry.binding:presence")
            test.eq(operations[2], "bee.hive.telemetry.binding:stats")
            test.eq(normalized.mode, "open")
            local grant = assert(catalog.resolve(shipped, "hive.expose", params))
            test.eq(grant[1].operation, "hive.expose")
            test.eq(grant[1].resource, "open")
            local scope = assert(bounds.object(grant[1].scope))
            test.eq((fixtures.strings(scope.operations))[1], "bee.hive.telemetry.binding:presence")
            test.eq((fixtures.strings(scope.audiences))[1], "*")
            local lines = assert(catalog.render(shipped, grant))
            local all = table.concat(lines, "\n")
            test.is_true(all:find("Expose Hive operations bee.hive.telemetry.binding:presence, bee.hive.telemetry.binding:stats in open mode", 1, true) ~= nil)
            test.is_true(all:find("Hive operations bee.hive.telemetry.binding:presence, bee.hive.telemetry.binding:stats in open mode", 1, true) ~= nil)
        end)
        test.it("accepts numeric-leading runtime node identities in exact Hive grants", function()
            local shipped = assert(catalog.decode(assert(registry.get("bee.capability:catalog"))))
            local node = "0123456789abcdef0123456789abcdef"
            test.not_nil(catalog.normalize(shipped, "hive.expose", {operations = {"bee.hive:probe"}, mode = "policy", audiences = {node}}))
            test.not_nil(catalog.normalize(shipped, "hive.call", {nodes = {node}, workspaces = {"project"}, applications = {"bee.harness.app:app"}, services = {"sessions"}, operations = {"list"}}))
        end)
        test.it("keeps numeric-leading Hive identities exact and refuses malformed authority", function()
            local vocabulary = assert(catalog.decode(shipped()))
            local node, other = "0123456789abcdef0123456789abcdef", "1123456789abcdef0123456789abcdef"
            local function exposure(id: string): {[string]: unknown}
                return {operations = {"bee.hive:probe"}, mode = "policy", audiences = {id}}
            end
            local function call(id: string): {[string]: unknown}
                return {nodes = {id}, workspaces = {"project"}, applications = {"bee.harness.app:app"},
                    services = {"sessions"}, operations = {"list"}}
            end
            local exposed = assert(catalog.resolve(vocabulary, "hive.expose", exposure(node)))
            local outbound = assert(catalog.resolve(vocabulary, "hive.call", call(node)))
            test.eq(fixtures.strings(exposed[1].scope.audiences)[1], node)
            test.eq(fixtures.strings(outbound[1].scope.nodes)[1], node)
            test.is_false(catalog.contains(exposed[1], assert(catalog.resolve(vocabulary, "hive.expose", exposure(other)))[1]))
            test.is_false(catalog.contains(outbound[1], assert(catalog.resolve(vocabulary, "hive.call", call(other)))[1]))
            for _, invalid in ipairs({"", "_peer", "peer:other", "Peer", "peer/other"}) do
                test.is_nil(catalog.normalize(vocabulary, "hive.expose", exposure(invalid)))
                test.is_nil(catalog.normalize(vocabulary, "hive.call", call(invalid)))
            end
            test.is_nil(catalog.normalize(vocabulary, "hive.expose", {operations = {"bee.hive:probe"}, mode = "policy",
                audiences = {[1] = node, [3] = other}}))
            test.is_nil(catalog.normalize(vocabulary, "hive.call", {nodes = {[1] = node, [3] = other}, workspaces = {"project"},
                applications = {"bee.harness.app:app"}, services = {"sessions"}, operations = {"list"}}))
        end)
        test.it("refuses malformed Hive exposure parameters", function()
            local shipped = assert(catalog.decode(hive_fixture()))
            test.is_nil(catalog.normalize(shipped, "hive.expose", {operations = {}, mode = "open", audiences = {"*"}}))
            test.is_nil(catalog.normalize(shipped, "hive.expose", {operations = {"no-colon"}, mode = "open", audiences = {"*"}}))
            test.is_nil(catalog.normalize(shipped, "hive.expose", {operations = {"bee.hive.telemetry.binding:presence"}, mode = "admin", audiences = {"*"}}))
            test.is_nil(catalog.normalize(shipped, "hive.expose", {operations = {"bee.hive.telemetry.binding:presence"}, mode = "open", audiences = {}}))
            test.is_nil(catalog.normalize(shipped, "hive.expose", {operations = {"bee.hive.telemetry.binding:presence"}, mode = "open", audiences = {"Bad Peer"}}))
            test.is_nil(catalog.normalize(shipped, "hive.expose", {operations = {"bee.hive.telemetry.binding:presence"}, mode = "open"}))
            local policy = {operations = {"bee.hive.telemetry.binding:presence"}, mode = "policy", audiences = {"node-2", "node-1"}}
            local normalized = assert(catalog.normalize(shipped, "hive.expose", policy))
            local audiences = fixtures.strings(normalized.audiences)
            test.eq(#audiences, 2)
            test.eq(audiences[1], "node-1")
            test.eq(audiences[2], "node-2")
        end)
    end)
end
return test.run_cases(define_tests)

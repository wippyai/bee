-- MIT. The names a workspace gives its folders, under the roots the host
-- admits.
local test = require("test")
local uuid = require("uuid")
local registry = require("registry")
local funcs = require("funcs")
local security = require("security")
local env = require("env")
local bounds = require("bounds")
local folders = require("folders")
local store = require("store")
local PROJECT = "bee.tests.resources:project_fixture"
local SHARED = "bee.tests.resources:shared_fixture"
local UNRELATED_ENV_ROOT = "bee.tests.resources:unrelated_env_root"
local function with_roots(extra: {folders.Folder}, body: () -> ())
    local entry = assert(registry.get(folders.ROOTS))
    local original = entry.data
    local roots: {{[string]: unknown}} = {}
    for _, raw in ipairs(assert(bounds.array(assert(bounds.object(original)).roots))) do roots[#roots + 1] = assert(bounds.object(raw)) end
    for _, root in ipairs(extra) do roots[#roots + 1] = {root_ref = root.root_ref, access = root.access} end
    local function put(data: unknown)
        entry.data = data
        local changes = registry.snapshot():changes()
        changes:update(entry)
        assert(changes:apply())
    end
    put({roots = roots})
    local ok, problem = pcall(body)
    put(original)
    if not ok then error(tostring(problem)) end
end
local ADMITTED: {folders.Folder} = {{root_ref = PROJECT, subpath = "", access = "write"}, {root_ref = SHARED, subpath = "", access = "read"}, {root_ref = UNRELATED_ENV_ROOT, subpath = "", access = "write"}}
local function define_tests()
    test.describe("Workspace folders", function()
        test.it("names folders only under a root the host admits, with no more access than it allows", function()
            with_roots(ADMITTED, function()
                local db = assert(store.open())
                local workspace = tostring(uuid.v7())
                local function define(root: string, access: folders.Access): string?
                    local code = folders.define(db, {workspace_id = workspace, name = "folder", root_ref = root, subpath = "", access = access})
                    return code
                end
                test.eq(define("bee.tests.resources:unadmitted_fixture", "read"), "FORBIDDEN")
                test.eq(define(SHARED, "write"), "FORBIDDEN")
                local reader = funcs.new():with_actor(security.new_actor("bee.test.folders")):with_scope(security.new_scope({assert(security.policy("bee.tests.resources:client_test_policy"))}))
                local raw = reader:call("bee.tests.resources:associate", {workspace_id = workspace, name = "folder", root_ref = UNRELATED_ENV_ROOT, allowed_access = "write"})
                test.eq(assert(bounds.object(assert(bounds.object(raw)).error)).code, "INVALID", "a root behind a variable the host did not select")
                test.eq(#assert(folders.names(db, workspace)), 0)
                test.is_nil(define(SHARED, "read"))
                test.is_nil(define(PROJECT, "write"))
                local names = assert(folders.names(db, workspace))
                db:release()
                test.eq(#names, 1)
                test.eq(names[1].root_ref, PROJECT)
            end)
        end)
        test.it("names no folder of Bee's private state, but the host's whole session store", function()
            local state = assert(env.get("bee.env:state_dir"))
            local MACHINE, STORE = "bee.node:machine", "bee.placement.native.env:root"
            with_roots({{root_ref = MACHINE, subpath = "", access = "write"}}, function()
                local db = assert(store.open())
                local workspace = tostring(uuid.v7())
                local function define(root: string, subpath: string): (string?, string?)
                    return folders.define(db, {workspace_id = workspace, name = "private", root_ref = root, subpath = subpath, access = "write"})
                end
                for _, path in ipairs({state, state .. "/sessions", state .. "/bee.db"}) do
                    local code, refused = define(MACHINE, path:sub(2))
                    test.eq(code, "DENIED", path)
                    test.contains(tostring(refused), "private state")
                end
                test.eq((define(STORE, "sessions")), "DENIED")
                test.eq(#assert(folders.names(db, workspace)), 0)
                test.is_nil((define(MACHINE, (state:gsub("^/", ""):gsub("/[^/]+$", "")))), "a folder that holds the state is a folder to work in")
                test.eq((define(STORE, "")), "DENIED", "the store is named session and nothing else")
                local function session(subpath: string): (string?, string?)
                    return folders.define(db, {workspace_id = workspace, name = "session", root_ref = STORE, subpath = subpath, access = "write"})
                end
                test.eq((session("sessions")), "DENIED")
                test.is_nil((session("")))
                test.eq(assert((folders.find(db, workspace, "session", "write", nil))).root_ref, STORE)
                local _, code = folders.find(db, workspace, "session", "write", "sessions")
                test.eq(code, "DENIED", "the store is found whole")
                -- A row another writer left names the store otherwise.
                assert(db:execute("INSERT INTO bee_node_folders (workspace_id, name, root_ref, subpath, access) VALUES (?, ?, ?, ?, ?)",
                    {workspace, "alias", STORE, "", "write"}))
                for _, subpath in ipairs({"", "sessions"}) do
                    local found, refused_code, refused = folders.find(db, workspace, "alias", "read", subpath)
                    test.is_nil(found)
                    test.eq(refused_code, "DENIED")
                    test.contains(tostring(refused), "private state")
                end
                db:release()
            end)
        end)
        test.it("takes no root that climbs", function()
            local entry = assert(registry.get(SHARED))
            local original = assert(bounds.object(entry.data)).directory
            local function put(directory: unknown)
                assert(bounds.object(entry.data)).directory = directory
                local changes = registry.snapshot():changes()
                changes:update(entry)
                assert(changes:apply())
            end
            local ok, problem = pcall(function()
                for _, directory in ipairs({".wippy/../.wippy/climbs", "./.wippy/./climbs"}) do
                    put(directory)
                    local found, refused = folders.directory(SHARED)
                    test.is_nil(found, directory)
                    test.contains(tostring(refused), "without traversal")
                end
            end)
            put(original)
            if not ok then error(tostring(problem)) end
        end)
        test.it("finds a folder by its name, narrowed to what was asked and never outside it", function()
            local db = assert(store.open())
            local workspace = tostring(uuid.v7())
            local function find(name: string, access: folders.Access, subpath: string?): (folders.Folder?, string?)
                local found, code = folders.find(db, workspace, name, access, subpath)
                return found, code
            end
            with_roots(ADMITTED, function()
                test.is_nil(folders.define(db, {workspace_id = workspace, name = "source", root_ref = PROJECT, subpath = "src", access = "read"}))
                test.eq(assert(find("source", "read", "src/deep")).subpath, "src/deep")
                test.eq(assert(find("source", "read")).subpath, "src")
                test.eq(select(2, find("other", "read")), "NOT_FOUND")
                test.eq(select(2, find("source", "write")), "FORBIDDEN")
                test.eq(select(2, find("source", "read", "srcs")), "DENIED")
                test.eq(select(2, find("source", "read", "")), "DENIED")
                for _, path in ipairs({"src/../x", "src/./deep", "/src", "src//deep"}) do
                    test.eq(select(2, find("source", "read", path)), "INVALID", path)
                    test.eq((folders.define(db, {workspace_id = workspace, name = "odd", root_ref = PROJECT, subpath = path, access = "read"})), "INVALID", path)
                end
            end)
            test.eq(select(2, find("source", "read")), "FORBIDDEN", "the host no longer admits the root")
            db:release()
        end)
    end)
end
return test.run_cases(define_tests)

-- SPDX-License-Identifier: MIT
-- A placement admits no working folder and no profile file in Bee's state.
local test = require("test")
local env = require("env")
local exec = require("exec")
local quote = require("quote")
local uuid = require("uuid")
local spec_fixture = require("spec_fixture")
local environment = require("environment")
local types = require("types")
local homes = require("homes")

local MACHINE = "bee.node:machine"
local ROOT = "bee.placement.native.env:root"

local function shell(command: string): string
    local executor = assert(exec.get("bee.node:path_executor"))
    local proc = assert(executor:exec(quote.line({"sh", "-c", command})))
    local stdout = assert(proc:stdout_stream())
    assert(proc:start())
    local output = stdout:read(8192)
    stdout:close()
    local code = proc:wait()
    executor:release()
    assert(code == 0, "fixture command failed: " .. command)
    return (tostring(output or ""):gsub("\n$", ""))
end

local function spec(resources: {types.ResourceGrant}, grants: {types.ProfileGrant}, working: string?, session: string?): types.Spec
    local id = "private-" .. assert(uuid.v7())
    return spec_fixture.spec({idempotency_key = id, owner_id = "bee.test", owner_incarnation = 1, action_id = id, attempt_id = id,
        binding_ref = "bee.tests.placement.native:fixture_agent_binding", policy_ref = "bee.tests.placement.native:test_launch_policy_without_provider",
        launch = {executable = "sh", argv = {}, environment = {}, working_directory_ref = working, readiness = "none"},
        resources = resources, profile_grants = grants, session_ref = session})
end

local function request(worked: string, file: string?): types.Spec
    local grants: {types.ProfileGrant} = {}
    if file then
        grants[1] = {workspace_id = "workspace-1", name = "notes", root_ref = MACHINE, subpath = (file:gsub("^/", "")), access = "read"}
    end
    return spec({{name = "project", root_ref = MACHINE, subpath = (worked:gsub("^/", "")), access = "write", purpose = "project"}}, grants, "project", nil)
end

-- A window's launch names the placement root as its session resource.
local function window(session: string?, subpath: string, purpose: types.Purpose): types.Spec
    return spec({{name = "session", root_ref = ROOT, subpath = subpath, access = "write", purpose = purpose}}, {}, nil, session)
end

local function define_tests()
    test.describe("placement folders and Bee's private state", function()
        test.it("refuses the state folder as a working folder or profile file and keeps the project", function()
            local database = assert(env.get("bee:db_path"))
            local state = shell("cd -P -- " .. quote.posix(database:match("^(.*)/[^/]*$") or ".") .. " && pwd -P")
            local project = assert(state:match("^(.*)/[^/]+$"))
            local scratch = project .. "/private-placement"
            shell("mkdir -p " .. quote.posix(scratch) .. " && ln -sfn " .. quote.line({state, scratch .. "/link"}))
            for _, worked in ipairs({state, scratch .. "/link"}) do
                local code, reason = environment.record_folders(request(worked))
                test.eq(code, "DENIED", worked)
                test.contains(tostring(reason), "private state")
            end
            local code, reason = environment.record_folders(request(scratch, state))
            test.eq(code, "DENIED")
            test.contains(tostring(reason), "private state")
            test.is_nil((environment.record_folders(request(project))))
        end)
        test.it("refuses a folder that holds the state folder for every resource but the working folder", function()
            local database = assert(env.get("bee:db_path"))
            local state = shell("cd -P -- " .. quote.posix(database:match("^(.*)/[^/]*$") or ".") .. " && pwd -P")
            local project = assert(state:match("^(.*)/[^/]+$"))
            local scratch = project .. "/private-placement"
            shell("mkdir -p " .. quote.posix(scratch))
            local code, reason = environment.record_folders(request(scratch, project))
            test.eq(code, "DENIED")
            test.contains(tostring(reason), "private state")
            local extra = request(scratch)
            extra.resources[2] = {name = "cache", root_ref = MACHINE, subpath = (state:gsub("^/", "")), access = "write", purpose = "cache"}
            test.eq((environment.record_folders(extra)), "DENIED")
            test.is_nil((environment.record_folders(request(project))), "the working folder may hold it: the agent runs as the person")
        end)
        test.it("narrows every session grant of an attempt to its own home", function()
            local session = "private-session-" .. assert(uuid.v7())
            local made = window(session, "", "session")
            made.resources[2] = {name = "again", root_ref = ROOT, subpath = "", access = "write", purpose = "session"}
            test.is_nil((environment.record_folders(made)))
            local own = "sessions/" .. assert(homes.session_key(made.owner_id, session))
            test.eq(made.resources[1].subpath, own)
            test.eq(made.resources[2].subpath, own)
        end)
        test.it("refuses at admission a container mount that no mask can cover", function()
            local state = assert(env.get("bee.env:state_dir"))
            local project = assert(state:match("^(.*)/[^/]+$"))
            local function container(mounted: string): types.Spec
                local made: any = request(mounted)
                made.placement_binding = {binding_id = "bee.placement.docker.binding:binding", placement_kind = "docker",
                    method = made.placement_binding.method, entry_digest = made.placement_binding.entry_digest}
                made.placement_profile = {ref = "bee.tests:profile", digest = string.rep("a", 64), profile = {
                    placement_binding = "bee.placement.docker.binding:binding", mounts = {{resource = "project", target = "/workspace", access = "write"}},
                }}
                return made :: types.Spec
            end
            test.is_nil((environment.record_folders(container(project))), "the state folder lies directly below the mount")
            local code, reason = environment.record_folders(container(assert(project:match("^(.*)/[^/]+$"))))
            test.eq(code, "DENIED")
            test.contains(tostring(reason), "cannot be hidden")
        end)
        test.it("gives a window its own session home and nothing else of the placement root", function()
            local session = "private-session-" .. assert(uuid.v7())
            local spec = window(session, "", "session")
            test.is_nil((environment.record_folders(spec)))
            local own = assert(spec.resources[1])
            local key = assert(homes.session_key(spec.owner_id, session))
            test.eq(own.subpath, "sessions/" .. key)
            test.eq(assert(own.folder).path:sub(-#key), key)
            for _, path in ipairs(assert(environment.write_roots(spec, "bee.placement.native.env:placement_executor"))) do
                test.eq(path:sub(-#key), key, "a writable root is the session's own home")
            end
            test.is_nil((environment.record_folders(window(session, own.subpath, "session"))), "a resumed session names it")
            local other = assert(homes.session_key(spec.owner_id, session .. "-other"))
            assert(homes.ensure_session(other))
            for _, refused in ipairs({window(session, "sessions/" .. other, "session"), window(session, "sessions", "session"),
                window(session, "", "project"), window(nil, "", "session")}) do
                local code, reason = environment.record_folders(refused)
                test.eq(code, "DENIED", refused.resources[1].subpath)
                test.contains(tostring(reason), "private state")
            end
        end)
    end)
end

return test.run_cases(define_tests)

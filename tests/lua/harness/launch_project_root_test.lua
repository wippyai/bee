-- MIT. Provisioned host project root (BEE_PROJECT_ROOT) admission, first-use
-- setup, cwd precedence, refusal, and restart-change behaviour.
local test = require("test")
local funcs = require("funcs")
local registry = require("registry")
local security = require("security")
local system = require("system")
local bounds = require("bounds")
local principals = require("principals")
local resources = require("resources")
local node_client = require("node_client")
local fixture = require("fixture")

local DEFINITION = fixture.DEFINITION
local RETAINED_DEFINITION = fixture.RETAINED_DEFINITION
local REQUESTER = fixture.REQUESTER
local ROOT = fixture.ROOT
local SECOND_ROOT = fixture.SECOND_ROOT
local PROJECT_ROOT = "bee.env:project_root"
local PROJECT_ROOT_VAR = "bee.env:project_root_path"
local WORKSPACE_ROOT = "bee.env:workspace_root"
local TEST_STORAGE = "bee.tests.harness:project_root_test_storage"

local fresh = fixture.fresh
local call = fixture.call
local call_setup = fixture.call_setup
local value = fixture.value
local code = fixture.code
local associations = fixture.associations
local apply = fixture.apply
local scope = fixture.scope
local with_entry = fixture.with_entry
local shell = fixture.shell

local function add_workspace_at(dir: string, label: string): string
    shell("mkdir -p " .. dir)
    local added, add_error = node_client.call(assert(system.node.id()), "workspace_add", {path = dir, label = label})
    if not added then error(tostring(add_error)) end
    return tostring(added.workspace)
end

local function with_project_root_value(target: string?, body: () -> ())
    local entry = assert(registry.get(PROJECT_ROOT_VAR))
    local original = assert(bounds.object(entry.data))
    local changed: {[string]: unknown} = {}
    for key, item in pairs(original) do changed[key] = item end
    changed.storage = TEST_STORAGE
    changed.variable = (fresh("PROJECT_ROOT"):gsub("[^A-Za-z0-9_]", "_"))
    changed.default = target
    entry.data = changed
    apply(entry)
    local ok, failure = pcall(body)
    entry.data = original
    apply(entry)
    if not ok then error(tostring(failure)) end
end

local function with_standard_setup_root(body: () -> ())
    with_entry("bee.harness.launch:harness_setup", function(data)
        local selected: {[string]: unknown} = {}
        for key, item in pairs(assert(bounds.object(data.roots))) do selected[key] = item end
        selected.project = WORKSPACE_ROOT
        data.roots = selected
    end, body)
end

local function association_named(workspace: string, name: string): {[string]: unknown}?
    for _, item in ipairs(associations(workspace)) do
        if item.name == name then return item end
    end
    return nil
end

local function define_tests()
    test.describe("Host project root provisioning", function()
        local cwd = assert(system.process.cwd()):gsub("/+$", "")
        local run_root = assert(cwd:match("^(.*)/[^/]+$"), "shard cwd has no parent directory")
        local sandbox = run_root .. "/" .. fresh("bee-project-root-test")
        local root_a = sandbox .. "/provisioned-a"
        local root_b = sandbox .. "/provisioned-b"
        local outside = sandbox .. "/outside-both"
        fixture.prepare(function() shell("rm -rf " .. sandbox) end)
        shell("mkdir -p " .. root_a .. " " .. root_b .. " " .. outside)

        test.it("prefers existing node cwd before the provisioned project root", function()
            -- A folder below the node's, outside its state folder.
            local ws_dir = cwd .. "/fixture-folders/" .. fresh("cwd-first")
            local ws = add_workspace_at(ws_dir, "cwd-first")
            with_standard_setup_root(function()
                with_project_root_value(root_a, function()
                    local plan = value(call("bee.tests.harness.launch:resolve", {definition_ref = DEFINITION}))
                    local reply = call_setup({workspace_id = ws, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.eq(reply.ok, true, tostring(reply.error))
                    local project = assert(association_named(ws, "project"))
                    test.eq(project.root_ref, WORKSPACE_ROOT)
                    local admitted = value(call("bee.tests.harness.launch:admit", {
                        request_id = fresh("cwd-admit"), definition_ref = DEFINITION, workspace_id = ws, brief = "ping",
                    }))
                    local res = principals.objects((assert(bounds.object(admitted.request))).resources)
                    test.eq(res[1].root_ref, WORKSPACE_ROOT)
                end)
            end)
        end)

        test.it("admits managed workspaces under the provisioned root while keeping session root unchanged", function()
            local sub = fresh("alpha")
            local ws = add_workspace_at(root_a .. "/" .. sub, sub)
            with_standard_setup_root(function()
                with_project_root_value(root_a, function()
                    local plan = value(call("bee.tests.harness.launch:resolve", {definition_ref = RETAINED_DEFINITION}))
                    local reply = call_setup({workspace_id = ws, definition_ref = RETAINED_DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.eq(reply.ok, true, tostring(reply.error))
                    local project = assert(association_named(ws, "project"))
                    local session = assert(association_named(ws, "session"))
                    test.eq(project.root_ref, PROJECT_ROOT)
                    test.eq(project.subpath, sub)
                    test.eq(project.allowed_access, "write")
                    test.eq(session.root_ref, ROOT)
                    local admitted = value(call("bee.tests.harness.launch:admit", {
                        request_id = fresh("prov-admit"), definition_ref = RETAINED_DEFINITION, workspace_id = ws, brief = "ping",
                    }))
                    local res = principals.objects((assert(bounds.object(admitted.request))).resources)
                    test.eq(#res, 2)
                    test.eq(res[1].root_ref, ROOT)
                    test.eq(res[2].root_ref, PROJECT_ROOT)
                    test.eq(res[2].subpath, sub)
                end)
            end)
        end)

        test.it("fails closed for invalid facts, custom roots, outside workspaces, request overrides, and cross-workspace callers", function()
            -- The runtime refuses to leave the root without a directory, and
            -- the variable keeps the value it had.
            local configured = assert(bounds.object(assert(registry.get(PROJECT_ROOT_VAR)).data)).default
            local applied, refusal = pcall(with_project_root_value, nil, function() end)
            test.is_false(applied)
            test.contains(tostring(refusal), PROJECT_ROOT_VAR .. " not found")
            test.eq(assert(bounds.object(assert(registry.get(PROJECT_ROOT_VAR)).data)).default, configured)

            -- Every one of these directories exists, so only Bee's rule for a
            -- provisioned root refuses them.
            local relative = ".wippy/" .. fresh("relative-root")
            shell("mkdir -p " .. cwd .. "/" .. relative .. " \"" .. root_a .. "/dir\nbad\"")
            for _, bad in ipairs({".", relative, "/", root_b .. "/../provisioned-a", root_a .. "/./", root_a .. "/dir\nbad"}) do
                with_project_root_value(bad, function()
                    local dir, err = resources.directory(PROJECT_ROOT)
                    test.is_nil(dir, bad)
                    test.not_nil(err, bad)
                end)
            end

            local sub_a = fresh("beta")
            local ws_a = add_workspace_at(root_a .. "/" .. sub_a, sub_a)
            local ws_b = add_workspace_at(root_a .. "/" .. fresh("gamma"), "gamma")
            local ws_out = add_workspace_at(outside .. "/" .. fresh("outside"), "outside")

            -- Custom configured host root must not fall back to bee.env:project_root.
            with_entry("bee.harness.launch:harness_setup", function(data)
                local selected: {[string]: unknown} = {}
                for key, item in pairs(assert(bounds.object(data.roots))) do selected[key] = item end
                selected.project = SECOND_ROOT
                data.roots = selected
            end, function()
                with_project_root_value(root_a, function()
                    local plan = value(call("bee.tests.harness.launch:resolve", {definition_ref = DEFINITION}))
                    local reply = call_setup({workspace_id = ws_a, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.eq(reply.ok, false)
                    test.eq(#associations(ws_a), 0)
                end)
            end)

            with_standard_setup_root(function()
                with_project_root_value(root_a, function()
                    local plan = value(call("bee.tests.harness.launch:resolve", {definition_ref = DEFINITION}))
                    -- Outside both cwd and provisioned root fails closed.
                    local out_reply = call_setup({workspace_id = ws_out, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.eq(out_reply.ok, false)
                    test.eq(#associations(ws_out), 0)

                    -- Request cannot select or override project root.
                    local client_field = call_setup({workspace_id = ws_a, definition_ref = DEFINITION,
                        expected_plan_digest = plan.plan_digest, project_root = root_b})
                    test.eq(client_field.ok, false)

                    -- Invalid workdir override fails closed with no fallback.
                    local bad_override = call_setup({workspace_id = ws_a, definition_ref = DEFINITION,
                        expected_plan_digest = plan.plan_digest, workdir = {root_ref = PROJECT_ROOT, path = "../escape"}})
                    test.eq(bad_override.ok, false)

                    -- Cross-workspace actor authorization remains enforced.
                    local cross, cross_err = funcs.new():with_actor(principals.actor(REQUESTER, ws_a)):with_scope(scope())
                        :call("bee.tests.harness.launch:setup", {workspace_id = ws_b, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.is_nil(cross_err)
                    test.eq((assert(bounds.object(cross))).ok, false)
                end)
            end)
        end)

        test.it("names a workspace's folder where the host places it now, and refuses one the host no longer reaches", function()
            local shared = fresh("shared-project")
            local ws = add_workspace_at(root_a .. "/" .. shared, shared)
            local ws_b = add_workspace_at(root_b .. "/" .. shared, shared)
            value(call("bee.tests.resources:associate", {workspace_id = ws, name = "project", root_ref = WORKSPACE_ROOT, subpath = shared, allowed_access = "write"}))
            with_standard_setup_root(function()
                local plan = value(call("bee.tests.harness.launch:resolve", {definition_ref = DEFINITION}))
                with_project_root_value(root_a, function()
                    local reply = call_setup({workspace_id = ws, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.eq(reply.ok, true, tostring(reply.error))
                    test.eq(assert(association_named(ws, "project")).root_ref, PROJECT_ROOT)
                end)
                with_project_root_value(root_b, function()
                    test.eq(call_setup({workspace_id = ws, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest}).ok, false)
                    test.eq(code(call("bee.tests.harness.launch:admit", {request_id = fresh("moved"), definition_ref = DEFINITION, workspace_id = ws, brief = "ping"})), "CONFLICT",
                        "the name now leads outside the workspace's folder")
                    local reply = call_setup({workspace_id = ws_b, definition_ref = DEFINITION, expected_plan_digest = plan.plan_digest})
                    test.eq(reply.ok, true, tostring(reply.error))
                    test.eq(assert(association_named(ws_b, "project")).subpath, shared)
                end)
            end)
        end)
    end)
end

return test.run_cases(define_tests)

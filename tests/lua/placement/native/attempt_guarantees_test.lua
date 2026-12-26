-- MIT. What a person relies on when a native attempt starts, stops and
-- resumes: one child per key, a revoke that reaches the child whatever became
-- of its notice, and a sign-out that lasts.
local test = require("test")
local sql = require("sql")
local bounds = require("bounds")
local principals = require("principals")
local service = require("service")
local homes = require("homes")
local clock = require("clock")
local native_fixture = require("native_fixture")
local OWNER = native_fixture.OWNER

local function state_of(attempt_id: string): string
    return native_fixture.attempt_of({ok = true, value = native_fixture.value(native_fixture.call(OWNER, "status", {attempt_id = attempt_id})).attempt}).execution_state
end

local function ended(attempt_id: string)
    if not native_fixture.wait_for(function() return state_of(attempt_id) == "exited" end, 15000) then
        error("attempt " .. attempt_id .. " did not exit: " .. state_of(attempt_id))
    end
end

local function define_tests()
    test.describe("Native attempt guarantees", function()
        test.it("runs one child when the same request is prepared and started twice at once", function()
            local mark = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("starts")
            local request = native_fixture.launch({"sh", "-c", "echo run >> '" .. mark .. "'"}, "direct_process")
            local client = native_fixture.caller(OWNER, nil)
            local prepares = {assert(client:async("bee.placement.native.binding:prepare", {spec = assert(native_fixture.resolved(request))})), assert(client:async("bee.placement.native.binding:prepare", {spec = assert(native_fixture.resolved(request))}))}
            local ids: {string} = {}
            for index, future in ipairs(prepares) do
                ids[index] = native_fixture.attempt_of(principals.reply(native_fixture.await(future))).attempt_id
            end
            test.eq(ids[1], ids[2])
            local starts = {assert(client:async("bee.placement.native.binding:start", {attempt_id = ids[1]})), assert(client:async("bee.placement.native.binding:start", {attempt_id = ids[1]}))}
            for _, future in ipairs(starts) do native_fixture.await(future) end
            ended(ids[1])
            test.eq(native_fixture.shell("wc -l < '" .. mark .. "'"):match("%d+"), "1")
            local moved: {[string]: unknown} = {}
            for name, item in pairs(request) do moved[name] = item end
            moved.resources = {{name = "project", grant_ref = "grant-1", root_ref = native_fixture.ROOT, subpath = "", access = "read", purpose = "project"}}
            local refused = native_fixture.call(OWNER, "prepare", moved)
            test.eq(refused.error and refused.error.code, "CONFLICT", "the same key asks for another folder")
        end)

        test.it("starts nothing in a work folder replaced by a link out of its granted root", function()
            local base = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy"
            local name = native_fixture.fresh("folder")
            local folder, outside = base .. "/placement-project/" .. name, base .. "/" .. name .. "-outside"
            native_fixture.shell("mkdir '" .. folder .. "' '" .. outside .. "'")
            local request = native_fixture.launch({"sh", "-c", "echo ran > ran"}, "process_group")
            assert(principals.objects(request.resources)[1]).subpath = name
            local attempt_id = native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request)).attempt_id
            native_fixture.shell("rmdir '" .. folder .. "' && ln -s '" .. outside .. "' '" .. folder .. "'")
            test.eq(native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = attempt_id})).execution_state, "start_failed")
            test.eq(native_fixture.shell("ls '" .. outside .. "'"), "")
        end)

        test.it("stops an attempt whose folder was revoked by a Bee that died before telling placement", function()
            local workspace = native_fixture.fresh("ws")
            native_fixture.resource_call("associate", {workspace_id = workspace, name = "project", root_ref = native_fixture.ROOT, subpath = "", allowed_access = "write"})
            native_fixture.resource_mode("granted")
            local ok, problem = pcall(function()
                local attempt_id = native_fixture.fresh("attempt")
                local granted = native_fixture.resource_call("grant", {workspace_id = workspace, name = "project", access = "write",
                    purpose = "project", audience = OWNER, attempt_id = attempt_id})
                local request = native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "process_group")
                request.attempt_id = attempt_id
                assert(principals.objects(request.resources)[1]).grant_ref = granted.grant_id
                native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request))
                test.eq(native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = attempt_id})).execution_state, "running")
                -- The committed revoke alone, as a crash right after it leaves it.
                local db = assert(sql.get("bee:db"))
                assert(db:execute("UPDATE bee_resource_grants SET revoked_at = ? WHERE grant_id = ?", {clock.stamp(clock.milliseconds()), granted.grant_id}))
                db:release()
                native_fixture.value(service.sweep())
                test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "grant.revoked"), table.concat(native_fixture.kinds(attempt_id), ","))
                ended(attempt_id)
            end)
            native_fixture.resource_mode("host_configured")
            if not ok then error(tostring(problem)) end
        end)

        test.it("keeps a session signed out after the person signs out of its private home", function()
            local source = "bee.tests.credentials:codex_login_fixture"
            native_fixture.admit_login_source(source)
            native_fixture.shell("mkdir -p .wippy/codex-login-fixture && printf '{\"fixture\":\"login\"}' > .wippy/codex-login-fixture/auth.json")
            local workspace = native_fixture.fresh("login-workspace")
            native_fixture.credential_call("define", {workspace_id = workspace, name = "login", provider = "codex", optional = true, source = {kind = "fs_directory", ref = source}})
            local session_ref = native_fixture.fresh("login-session")
            local function run(marker: string)
                local request = native_fixture.retained_launch(OWNER, session_ref, marker)
                local id = assert(bounds.id(request.attempt_id))
                request.projections = {native_fixture.credential_call("issue_projection", {workspace_id = workspace, name = "login", audience = OWNER, attempt_id = id,
                    profile_id = "batch", profile_digest = native_fixture.DIGEST, binding_digest = native_fixture.DIGEST,
                    launch_policy_digest = native_fixture.DIGEST, idempotency_key = native_fixture.fresh("login-key")}).projection_id}
                native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request))
                native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = id}))
                ended(id)
                native_fixture.attempt_of(native_fixture.call(OWNER, "cleanup", {attempt_id = id}))
            end
            run("signed-in")
            local home = assert(homes.os_path(assert(homes.ensure_session(assert(homes.session_key(OWNER, session_ref)))) .. "/home"))
            native_fixture.shell("test -f '" .. home .. "/.codex/auth.json' && rm '" .. home .. "/.codex/auth.json'")
            run("signed-out")
            test.eq(native_fixture.shell("cat '" .. home .. "/marker'; test -e '" .. home .. "/.codex/auth.json' && echo restored || true"):find("restored", 1, true), nil)
        end)
    end)
end
return {run = native_fixture.suite(define_tests)}

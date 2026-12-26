-- MIT. Guarantees the attempt row brings, each stated as what a person or an
-- agent sees. They fail against a placement that keeps the parts of one
-- attempt in separate authorities; the plan is os-design/part3-contract.md,
-- step 3.
local test = require("test")
local channel = require("channel")
local process = require("process")
local time = require("time")
local bounds = require("bounds")
local principals = require("principals")
local protocol = require("protocol")
local store = require("store")
local service = require("service")
local accounts = require("accounts")
local native_fixture = require("native_fixture")
local OWNER = native_fixture.OWNER
type Object = {[string]: unknown}

local function status(attempt_id: string): string
    return native_fixture.attempt_of({ok = true, value = native_fixture.value(native_fixture.call(OWNER, "status", {attempt_id = attempt_id})).attempt}).execution_state
end

local function prepare(request: Object): string
    return native_fixture.attempt_of(native_fixture.call(OWNER, "prepare", request)).attempt_id
end

local function start(attempt_id: string): string
    return native_fixture.attempt_of(native_fixture.call(OWNER, "start", {attempt_id = attempt_id})).execution_state
end

-- granted runs one case with folders granted per attempt.
local function granted(run: (workspace: string, request: (command: string) -> (Object, string)) -> ())
    local workspace = native_fixture.fresh("ws")
    native_fixture.resource_call("associate", {workspace_id = workspace, name = "project", root_ref = native_fixture.ROOT, subpath = "", allowed_access = "write"})
    native_fixture.resource_mode("granted")
    local ok, problem = pcall(run, workspace, function(command: string): (Object, string)
        local request = native_fixture.launch({"sh", "-c", command}, "process_group")
        local grant = native_fixture.resource_call("grant", {workspace_id = workspace, name = "project", access = "write", purpose = "project",
            audience = OWNER, attempt_id = request.attempt_id})
        assert(principals.objects(request.resources)[1]).grant_ref = grant.grant_id
        return request, tostring(grant.grant_id)
    end)
    native_fixture.resource_mode("host_configured")
    if not ok then error(tostring(problem)) end
end

local function define_tests()
    test.describe("Attempt row", function()
        test.it("L2 records the boot an attempt starts in before its child exists", function()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "true"}, "process_group"))
            local db = assert(store.open())
            test.is_true(store.transition(db, attempt_id, {expected_execution = "intended", execution = "starting",
                fields = {runner_pid = tostring(process.pid())}, evidence = {kind = "runner.started", detail = "claimed"}}).ok)
            local row = assert(store.row(db, attempt_id))
            db:release()
            test.eq(row.boot_id, service.host_boot())
        end)

        test.it("L2 keeps a process-group attempt open while its group has members after the child it started exits", function()
            local holders = native_fixture.holder_watch()
            local attempt_id = prepare(native_fixture.launch({"sh", "-c", "exec 9>'" .. holders.path .. "'; sleep 6 >/dev/null 2>&1 </dev/null & exit 0"}, "process_group"))
            start(attempt_id)
            native_fixture.wait_for(function() return native_fixture.has(native_fixture.kinds(attempt_id), "child.exited") or status(attempt_id) == "exited" end, 4000)
            test.neq(status(attempt_id), "exited")
            test.is_true(holders.wait(15000))
            test.is_true(native_fixture.wait_for(function() return status(attempt_id) == "exited" end, 5000))
        end)

        test.it("L3 stops an attempt whose credential source the person replaced", function()
            native_fixture.admit_credential_source()
            local workspace = native_fixture.fresh("ws")
            local definition = {workspace_id = workspace, name = "anthropic", provider = "claude", source = {kind = "env_variable", ref = "bee.tests.placement.native:sentinel_key"}}
            native_fixture.credential_call("define", definition)
            local request = native_fixture.launch({"sh", "-c", "exec tail -f /dev/null"}, "process_group")
            request.projections = {native_fixture.credential_call("issue_projection", {workspace_id = workspace, name = "anthropic", audience = OWNER,
                attempt_id = request.attempt_id, profile_id = "batch", profile_digest = native_fixture.DIGEST, binding_digest = native_fixture.DIGEST,
                launch_policy_digest = native_fixture.DIGEST, idempotency_key = native_fixture.fresh("key")}).projection_id}
            local attempt_id = prepare(request)
            test.eq(start(attempt_id), "running")
            native_fixture.credential_call("define", definition)
            local after = status(attempt_id)
            native_fixture.call(OWNER, "stop", {attempt_id = attempt_id, mode = "forced"})
            test.is_true(after == "stopping" or after == "exited", after)
        end)

        test.it("L4 refuses a work folder replaced before the child starts", function()
            local project = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/placement-project"
            for _, replace in ipairs({'mv "$folder" "$folder-kept"; mkdir "$folder"', 'rmdir "$folder"; mkdir "$folder-other"; ln -s "$folder-other" "$folder"'}) do
                local name = native_fixture.fresh("folder")
                native_fixture.shell("mkdir '" .. project .. "/" .. name .. "'")
                local request = native_fixture.launch({"sh", "-c", "echo ran > ran"}, "process_group")
                assert(principals.objects(request.resources)[1]).subpath = name
                local attempt_id = prepare(request)
                native_fixture.shell("folder='" .. project .. "/" .. name .. "'; " .. replace)
                test.eq(start(attempt_id), "start_failed", replace)
                test.eq(native_fixture.shell("find '" .. project .. "' -path '*" .. name .. "*' -name ran"), "", replace)
            end
        end)

        test.it("L5 ends an attempt that has not started when its folder is revoked", function()
            granted(function(_workspace, request)
                local wanted, grant_id = request("true")
                local attempt_id = prepare(wanted)
                native_fixture.resource_call("revoke", {grant_id = grant_id})
                test.eq(status(attempt_id), "start_failed")
                test.is_true(native_fixture.has(native_fixture.kinds(attempt_id), "child.not_started"))
            end)
        end)

        test.it("L6 shares only login and conversations between two sessions of one named account", function()
            local account = "row-" .. native_fixture.fresh("account"):sub(-10):gsub("[^a-z0-9]", "0")
            local homes: {string} = {}
            local base = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("homes")
            for index = 1, 2 do
                homes[index] = base .. "/" .. tostring(index)
                native_fixture.shell("mkdir -p '" .. homes[index] .. "'")
                local problem = accounts.attach("agy", account, homes[index], "bee.placement.native.env:placement_executor")
                assert(not problem, problem)
            end
            native_fixture.shell("mkdir -p '" .. homes[1] .. "/" .. accounts.AGY_CLI_DIR .. "' && echo mine > '" .. homes[1] .. "/" .. accounts.AGY_CLI_DIR .. "/settings.json'")
            test.eq(native_fixture.shell("cat '" .. homes[2] .. "/" .. accounts.AGY_CLI_DIR .. "/settings.json' 2>/dev/null || true"), "")
        end)

        test.it("L9 writes no input to an attempt whose stop was requested", function()
            local got = native_fixture.shell("pwd"):gsub("\n$", "") .. "/.wippy/" .. native_fixture.fresh("answers")
            local request = native_fixture.launch({"sh", "-c", "trap '' TERM INT HUP; while IFS= read -r line; do echo \"$line\" >> '" .. got .. "'; done"}, "process_group")
            request.timeouts = {stop_grace_ms = 3000, retain_ms = 1000}
            local attempt_id = prepare(request)
            native_fixture.attempt_of(native_fixture.call(OWNER, "attach", {attempt_id = attempt_id, recipient = process.pid(), generation = 1}))
            test.eq(start(attempt_id), "running")
            local db = assert(store.open())
            local runner = tostring(assert(store.row(db, attempt_id)).runner_pid)
            db:release()
            local answers = assert(process.listen(protocol.TOPIC_ACK, {message = true}))
            native_fixture.attempt_of(native_fixture.call(OWNER, "stop", {attempt_id = attempt_id, mode = "cooperative"}))
            assert(process.send(runner, protocol.TOPIC_INPUT, {write_id = "late", generation = 1, data = "late answer\n"}))
            local selected = channel.select({answers:case_receive(), time.after("5s"):case_receive()})
            process.unlisten(answers)
            assert(selected.ok and selected.channel == answers, "the runner did not answer the write")
            test.is_false(assert(bounds.object(selected.value:payload():data())).accepted == true)
            native_fixture.call(OWNER, "stop", {attempt_id = attempt_id, mode = "forced"})
            test.eq(native_fixture.shell("cat '" .. got .. "' 2>/dev/null || true"), "")
        end)
    end)
end
return {run = native_fixture.suite(define_tests)}

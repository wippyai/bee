-- MIT. A driver's launch reply decodes exactly or not at all; what it
-- declares must be supplied; a spec's digest follows its content and its
-- stored form answers only for its own attempt; the state machines move only
-- along recorded edges.
local test = require("test")
local bounds = require("bounds")
local driver_reply = require("driver_reply")
local spec_codec = require("spec")
local spec_fixture = require("spec_fixture")
local transitions = require("transitions")
local protocol = require("protocol")
local resource_resolution = require("resource_resolution")
local types = require("types")
local DIGEST = string.rep("a", 64)
local function launch(): {[string]: unknown}
    return {executable = "claude", argv = {"-p", "hello world"}, environment = {"ANTHROPIC_BASE_URL"}, working_directory_ref = "project", readiness = "protocol:system.init"}
end
local function project(): types.ResourceGrant
    return {name = "project", grant_ref = "grant-1", root_ref = "app:project", subpath = "src/app", access = "write", purpose = "project"}
end
local function spec(argv: {string}?): types.Spec
    local declared = launch()
    declared.argv = argv or declared.argv
    return spec_fixture.spec({idempotency_key = "key-1", owner_id = "bee.owner", action_id = "action-1", attempt_id = "attempt-1", binding_ref = "bee.drivers.claude.binding:binding",
        launch = assert(driver_reply.launch(declared)), resources = {project()}, environment = {ANTHROPIC_BASE_URL = "http://127.0.0.1:9"}, delivery = {arguments = {"--flag"}, files = {}}})
end
local function rejects(mutate: ({[string]: unknown}) -> (), message: string)
    local value = launch()
    mutate(value)
    local decoded, err = driver_reply.launch(value)
    test.is_nil(decoded)
    test.eq(err, message)
end
local function define_tests()
    test.describe("Placement specs", function()
        test.it("decodes resource authority replies exactly", function()
            local reply: {[string]: unknown} = {grant_id = "grant-1", workspace_id = "workspace-1", name = "project",
                root_ref = "app:project", root_digest = string.rep("a", 64), directory = "/workspace/project", subpath = "src/app",
                access = "write", purpose = "project", association_id = "association-1", association_revision = 2,
                expires_at = "2025-01-01T00:00:00.000Z", authorization_epoch = 0}
            local decoded, decode_error = resource_resolution.decode(reply)
            if not decoded then error(tostring(decode_error)) end
            test.eq(decoded.grant_id, "grant-1")
            test.eq(decoded.root_ref, "app:project")
            test.eq(decoded.access, "write")
            test.eq(decoded.association_revision, 2)

            local malformed: {[string]: unknown} = {}
            for key, value in pairs(reply) do malformed[key] = value end
            malformed.access = true
            test.is_nil(resource_resolution.decode(malformed))
            malformed.access = "write"
            malformed.extra = "unexpected"
            local _, unknown_error = resource_resolution.decode(malformed)
            test.eq(unknown_error, "resource resolution: unknown field extra")
            malformed.extra = nil
            malformed.association_revision = nil
            local _, missing_error = resource_resolution.decode(malformed)
            test.eq(missing_error, "resource resolution has invalid or missing fields")
        end)
        test.it("decodes bounded login evidence and refuses unsafe paths", function()
            local value = launch()
            value.login = {provider = "claude", command = "claude", files = {
                {variable = "CLAUDE_CONFIG_DIR", default_directory = ".claude", path = ".credentials.json"}}}
            local decoded, err = driver_reply.launch(value)
            if not decoded then error(tostring(err)) end
            test.eq(decoded.login and decoded.login.provider, "claude")
            test.eq(decoded.login and decoded.login.files[1].path, ".credentials.json")
            rejects(function(item)
                item.login = {provider = "claude", command = "claude", files = {
                    {variable = "HOME", path = "../auth.json"}}}
            end, "launch.login.files[1].path must be a safe relative path")
            rejects(function(item)
                item.login = {provider = "claude", command = "claude\nrm", files = {
                    {variable = "HOME", path = "auth.json"}}}
            end, "launch.login.command must be a bounded single line")
            rejects(function(item)
                item.login = {provider = "claude", command = "claude", files = {}}
            end, "launch.login.files must contain 1 to 8 paths")
        end)
        test.it("preserves non-file alternatives in window login advisories", function()
            local value = launch()
            value.login = {provider = "fixture", command = "fixture login", files = {},
                any_of = {{kind = "env_present", names = {"FIXTURE_KEY"}}}}
            local decoded, err = driver_reply.launch(value)
            if not decoded then error(tostring(err)) end
            local login = assert(decoded.login)
            test.eq(#login.files, 0)
            test.eq(login.any_of and login.any_of[1].kind, "env_present")
            value.login = {provider = "fixture", command = "fixture login", files = {}, any_of = {}}
            test.is_nil(driver_reply.launch(value))
        end)
        test.it("admits an account-free private home without ambient file projections", function()
            local value = launch()
            value.provider_home = {provider = "stubagent", private = true, files = {}}
            local decoded, err = driver_reply.launch(value)
            if not decoded or not decoded.provider_home then error(tostring(err)) end
            test.eq(decoded.provider_home.provider, "stubagent")
            test.is_true(decoded.provider_home.private)
            test.eq(#decoded.provider_home.files, 0)
        end)
        test.it("decodes exact provider-home files and bounded private environment roots", function()
            local value = launch()
            value.provider_home = {provider = "opencode", private = true,
                extra_variables = {{variable = "XDG_CONFIG_HOME", directory = ".config"}, {variable = "XDG_DATA_HOME", directory = ".local/share"}},
                files = {{source_path = ".local/share/opencode/auth.json", path = ".local/share/opencode/auth.json", kind = "login", optional = true, write_back = true},
                    {source_path = ".config/opencode/opencode.json", path = ".config/opencode/.bee-global-opencode.json", kind = "config", optional = true, write_back = false}}}
            local decoded, err = driver_reply.launch(value)
            if not decoded or not decoded.provider_home then error(tostring(err)) end
            test.eq(decoded.provider_home.provider, "opencode")
            test.eq(decoded.provider_home.private, true)
            test.eq(#(decoded.provider_home.extra_variables or {}), 2)
            test.eq(#decoded.provider_home.files, 2)
            rejects(function(item)
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", files = {{source_path = "../auth.json", path = ".codex/auth.json", kind = "login"}}}
            end, "launch.provider_home.files[1].source_path must be a safe relative path")
            rejects(function(item)
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", extra_variables = {{variable = "CODEX_HOME", directory = ".codex"}},
                    files = {{source_path = ".codex/auth.json", path = ".codex/auth.json", kind = "login"}}}
            end, "launch.provider_home.extra_variables contains an invalid or duplicate variable")
            rejects(function(item)
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", files = {{source_path = ".codex/auth.json", path = ".codex/auth.json", kind = "login",
                        optional = false, write_back = false}, {source_path = ".codex/config.toml", path = ".codex/config.toml", kind = "config", optional = true, write_back = true}}}
            end, "launch.provider_home.files[2].write_back is only valid for login files")
            rejects(function(item)
                local sparse: {[integer]: unknown} = {[1] = {source_path = ".codex/auth.json", path = ".codex/auth.json", kind = "login"},
                    [3] = {source_path = ".codex/config.toml", path = ".codex/config.toml", kind = "config"}}
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", files = sparse}
            end, "launch.provider_home.files must be a dense list: list keys must be dense")
            rejects(function(item)
                local keyed: {[string]: unknown} = {primary = {source_path = ".codex/auth.json", path = ".codex/auth.json", kind = "login"}}
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", files = keyed}
            end, "launch.provider_home.files must be a dense list: list keys must be dense")
            rejects(function(item)
                local too_many: {unknown} = {}
                for index = 1, driver_reply.MAX_REQUIRED_FILES + 1 do
                    too_many[index] = {source_path = ".codex/file" .. tostring(index), path = ".codex/file" .. tostring(index), kind = "config"}
                end
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", files = too_many}
            end, "launch.provider_home.files must be a dense list: list exceeds 8 items")
            rejects(function(item)
                local sparse: {[integer]: unknown} = {[2] = {variable = "XDG_CONFIG_HOME", directory = ".config"}}
                item.provider_home = {provider = "codex", private = true,
                    variable = "CODEX_HOME", directory = ".codex", extra_variables = sparse,
                    files = {{source_path = ".codex/auth.json", path = ".codex/auth.json", kind = "login"}}}
            end, "launch.provider_home.extra_variables must be a dense list: list keys must be dense")
        end)
        test.it("digests a spec by what it fixes, without the measured file version", function()
            local first = assert(spec_codec.digest(spec()))
            test.eq(#first, 64)
            test.eq(spec_codec.digest(spec()), first)
            test.neq(spec_codec.digest(spec({"-p", "other"})), first)
            local measured = spec()
            measured.executable = {revision = "bee.executable-measurement@1", kind = "elf", digest = DIGEST}
            local content = spec_codec.digest(measured)
            test.neq(content, first)
            measured.executable.identity = {dev = "1", ino = "2", size = 3, ctime_ns = "4", mtime_ns = "5"}
            test.eq(spec_codec.digest(measured), content)
        end)
        test.it("refuses folders and environment a launch declares and nothing supplies", function()
            local function unsupplied(mutate: ({[string]: unknown}) -> (), resources: {types.ResourceGrant}?, environment: {[string]: string}?, refs: {[string]: string}?): string?
                local value = launch()
                mutate(value)
                return driver_reply.unsupplied(assert(driver_reply.launch(value)), resources or {project()}, environment or {ANTHROPIC_BASE_URL = "http://127.0.0.1:9"}, refs or {})
            end
            local function same(_: {[string]: unknown}) end
            test.is_nil(unsupplied(same))
            test.eq(unsupplied(same, nil, {}), "launch.environment requires ANTHROPIC_BASE_URL and nothing supplies it")
            test.eq(unsupplied(function(value) value.working_directory_ref = "missing" end), "launch.working_directory_ref names no resource")
            test.eq(unsupplied(function(value) value.home_ref = "project" end), "launch.home_ref must name a writable session resource")
            test.eq(unsupplied(same, nil, nil, {ANTHROPIC_BASE_URL = "bee:x"}), "environment and environment_refs both set ANTHROPIC_BASE_URL")
            test.eq(unsupplied(same, nil, {["bad-name"] = "x"}), "environment names bad-name, not a variable name")
            test.eq(unsupplied(same, {project(), project()}), "resources name project twice")
        end)
        test.it("rejects unknown fields and contradictory input endings", function()
            rejects(function(value) value.extra = true end, "launch: unknown field extra")
            rejects(function(value) value.session_end = "signal" end, "launch.session_end must be stdin_close")
            rejects(function(value) value.stdin, value.stdin_eof, value.session_end = "hello\n", true, "stdin_close" end, "launch.session_end names a closed stdin")
            rejects(function(value) value.stdin_eof = true end, "launch.stdin_eof needs launch.stdin")
            rejects(function(value) value.stdin_eof = "yes" end, "launch.stdin_eof must be a boolean")
        end)
        test.it("accepts a runner status reply only from the recorded runner, attempt, generation and probe", function()
            local expected = {runner = "runner-1", attempt_id = "attempt-1", generation = 3, probe = "probe-1"}
            local reply = {attempt_id = "attempt-1", generation = 3, probe = "probe-1", execution = "running", eof_seen = 0,
                pending_outputs = 0, remembered_writes = 0, truncated = false}
            local accepted = protocol.status_reply_accepted("runner-1", reply, expected)
            test.not_nil(accepted)
            local _, other_sender = protocol.status_reply_accepted("runner-2", reply, expected)
            test.eq(other_sender, "reply from runner-2, not the recorded runner")
            local starting = {attempt_id = "attempt-1", generation = 3, probe = "probe-1", execution = "starting", eof_seen = 0,
                pending_outputs = 0, remembered_writes = 0, truncated = false}
            local startup = protocol.status_reply_accepted("runner-1", starting, expected)
            test.not_nil(startup)
            test.eq(startup and startup.execution, "starting")
            local _, forged_start = protocol.status_reply_accepted("runner-2", starting, expected)
            test.eq(forged_start, "reply from runner-2, not the recorded runner")
            local foreign = {attempt_id = "attempt-2", generation = 3, probe = "probe-1", execution = "running", eof_seen = 0, pending_outputs = 0, remembered_writes = 0}
            local _, foreign_error = protocol.status_reply_accepted("runner-1", foreign, expected)
            test.eq(foreign_error, "reply names another attempt")
            local stale = {attempt_id = "attempt-1", generation = 2, probe = "probe-1", execution = "running", eof_seen = 0, pending_outputs = 0, remembered_writes = 0}
            local _, stale_error = protocol.status_reply_accepted("runner-1", stale, expected)
            test.eq(stale_error, "reply names generation 2, not 3")
            local replayed = {attempt_id = "attempt-1", generation = 3, probe = "probe-0", execution = "running", eof_seen = 0, pending_outputs = 0, remembered_writes = 0}
            local _, replay_error = protocol.status_reply_accepted("runner-1", replayed, expected)
            test.eq(replay_error, "reply answers another probe")
            local odd = {attempt_id = "attempt-1", generation = 3, probe = "probe-1", execution = "done", eof_seen = 0, pending_outputs = 0, remembered_writes = 0}
            local _, odd_error = protocol.status_reply_accepted("runner-1", odd, expected)
            test.eq(odd_error, "reply reports an unknown execution")
            local wrong_flag = {attempt_id = "attempt-1", generation = 3, probe = "probe-1", execution = "running", eof_seen = 0,
                pending_outputs = 0, remembered_writes = 0, truncated = "no"}
            local _, flag_error = protocol.status_reply_accepted("runner-1", wrong_flag, expected)
            test.eq(flag_error, "reply truncated flag is invalid")
            local unknown = {attempt_id = "attempt-1", generation = 3, probe = "probe-1", execution = "running", eof_seen = 0,
                pending_outputs = 0, remembered_writes = 0, extra = true}
            local _, unknown_error = protocol.status_reply_accepted("runner-1", unknown, expected)
            test.eq(unknown_error, "reply: unknown field extra")
            local fractional = {attempt_id = "attempt-1", generation = 3, probe = "probe-1", execution = "running", eof_seen = 0.5,
                pending_outputs = 0, remembered_writes = 0}
            local _, counter_error = protocol.status_reply_accepted("runner-1", fractional, expected)
            test.eq(counter_error, "reply counters are outside their bounds")
            local stdin_expected = {runner = "runner-1", attempt_id = "attempt-1", generation = 3, probe = "probe-1"}
            local _, stdin_error = protocol.stdin_reply_accepted("runner-1", {attempt_id = "attempt-1", generation = 3,
                probe = "probe-1", closed = false}, stdin_expected)
            test.eq(stdin_error, "refused reply has no reason")
        end)
        test.it("ranks capabilities and moves states only along recorded edges", function()
            test.is_true(types.satisfies("process_group", "direct_process"))
            test.is_false(types.satisfies("direct_process", "process_group"))
            test.is_true(types.satisfies("contained_tree", "process_group"))
            test.is_true(types.observes("independent", "eof_gated"))
            test.is_true(types.observes("eof_gated", "eof_gated"))
            test.is_false(types.observes("eof_gated", "independent"))
            local function allowed(change: string, state: types.ExecutionState, spawn: transitions.Spawn, cleanup: types.CleanupState?): boolean
                return transitions.plan(change, state, cleanup or "pending", spawn, {}) ~= nil
            end
            test.is_true(allowed("supervise", "intended", "none"))
            test.is_true(allowed("started", "starting", "intended"))
            test.is_true(allowed("stop", "running", "seen"))
            test.is_false(allowed("started", "exited", "seen"))
            test.is_false(allowed("started", "intended", "none"))
            test.is_false(allowed("ask_child", "starting", "intended"))
            for _, state in ipairs({"intended", "starting", "running", "stopping"}) do test.is_false(allowed("clear", state :: types.ExecutionState, "none"), state) end
            for _, state in ipairs({"starting", "running", "stopping", "uncertain"}) do test.is_false(allowed("withdraw", state :: types.ExecutionState, "none"), state) end
            test.is_true(allowed("prove", "uncertain", "seen"))
            test.is_true(allowed("clear", "uncertain", "seen"))
            test.is_true(allowed("clean", "exited", "seen"))
            test.is_false(allowed("clean", "exited", "seen", "complete"))
            test.is_true(transitions.may_clean("exited"))
            test.is_false(transitions.may_clean("uncertain"))
            test.is_true(transitions.live("stopping"))
            test.is_false(transitions.live("intended"))
        end)
        test.it("stores a spec whole and restores it only for its own attempt", function()
            local original = spec()
            local encoded = assert(spec_codec.encode(original))
            local row = {attempt_id = original.attempt_id, owner_id = original.owner_id, action_id = original.action_id}
            local restored = assert(spec_codec.decode(encoded, row))
            test.eq(restored.launch.argv[2], "hello world")
            test.eq(restored.environment.ANTHROPIC_BASE_URL, "http://127.0.0.1:9")
            test.eq(assert(restored.delivery).arguments[1], "--flag")
            test.eq(spec_codec.digest(restored), spec_codec.digest(original))
            local other, other_error = spec_codec.decode(encoded, {attempt_id = "other-attempt", owner_id = original.owner_id, action_id = original.action_id})
            test.is_nil(other)
            test.eq(other_error, "attempt spec identity differs from its row")
            local unreadable, unreadable_error = spec_codec.decode("{not-json", row)
            test.is_nil(unreadable)
            test.eq(unreadable_error, "attempt spec is unreadable")
        end)
    end)
end
return test.run_cases(define_tests)

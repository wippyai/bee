local test = require("test")
local exec = require("exec")
local fs = require("fs")
local funcs = require("funcs")
local security = require("security")
local drivers = require("drivers")
local placements = require("placements")

local CLAUDE_HOME = "/home"

local function recording(path: string): string
    local volume = assert(fs.get("bee.drivers.tests:fixtures"))
    return assert(volume:readfile(path))
end

local function joined(list: {string}): string return table.concat(list, " ") end

local function contains(list: {string}, item: string): boolean
    for _, candidate in ipairs(list) do if candidate == item then return true end end
    return false
end

local function allowing(allows: {string}): placement.Placement
    return {kind = "container", mounts = placements.DOCKER.mounts, network = "bridge", allows = allows}
end

local function file_at(launch: drivers.Launch, path: string): configuration_types.Configuration?
    for _, file in ipairs(launch.files) do if file.path == path then return file end end
    return nil
end

local function without(capability: string): placement.Placement
    local allows: {string} = {}
    for _, item in ipairs(placements.DOCKER.allows) do if item ~= capability then allows[#allows + 1] = item end end
    return {kind = "container", mounts = placements.DOCKER.mounts, network = "bridge", allows = allows}
end

local function read(driver_id: string, path: string, size: integer): (driver_types.Terminal?, integer, integer)
    local reader = assert(drivers.reader(driver_id, false))
    local content = recording(path)
    local terminal: driver_types.Terminal? = nil
    local observations, problems = 0, 0
    for offset = 1, #content, size do
        local step, feed_err = reader:feed(content:sub(offset, offset + size - 1))
        if not step then error(tostring(feed_err)) end
        observations = observations + #step.observations
        problems = problems + #step.problems
        terminal = step.terminal or terminal
    end
    local last, finish_err = reader:finish()
    if not last then error(tostring(finish_err)) end
    observations = observations + #last.observations
    problems = problems + #last.problems
    return last.terminal or terminal, observations, problems
end

local function define_tests()
    test.describe("Driver library", function()
        test.it("prepares every MCP driver with 128 tools without growing its configuration", function()
            local tools: {string} = {}
            for index = 1, 128 do tools[index] = "tool_" .. string.rep("a", index // 26 + 1) .. string.char(97 + index % 26) end
            for _, id in ipairs({"claude", "codex", "agy", "grok", "muse", "opencode", "pi"}) do
                local gateway: configuration_types.GatewayInput = {endpoint = "127.0.0.1:4100", action_id = "action", tools = {tools[1]}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}
                local small, small_error = drivers.launch(id, {brief = "work", home = CLAUDE_HOME, placement = placements.DOCKER, gateway = gateway})
                if not small then error(id .. ": " .. tostring(small_error)) end
                gateway.tools = tools
                local large, large_error = drivers.launch(id, {brief = "work", home = CLAUDE_HOME, placement = placements.DOCKER, gateway = gateway})
                if not large then error(id .. ": " .. tostring(large_error)) end
                test.eq(#large.argv, #small.argv, id)
                test.eq(#large.files, #small.files, id)
                for index, file in ipairs(large.files) do test.eq(file.content, small.files[index].content, id) end
            end
        end)
        test.it("lists the activated drivers with their options, profiles and credentials", function()
            local list = assert(drivers.list())
            local ids: {string} = {}
            for _, driver in ipairs(list) do
                ids[#ids + 1] = driver.id
                test.not_nil(driver.unattended, driver.id .. " declares an unattended mode")
            end
            test.eq(joined(ids), "agy claude codex grok muse opencode pi")
            local claude = assert(drivers.get("claude"))
            test.eq(claude.title, "Claude Code")
            test.eq(claude.executable, "claude")
            test.eq(assert(claude.unattended).permission_mode, "bypassPermissions")
            local model = nil
            for _, option in ipairs(claude.options) do if option.name == "model" then model = option end end
            test.eq(assert(model).label, "Model")
            for _, option in ipairs(claude.options) do
                test.is_false(contains({"resume_ref", "gateway_tools", "gateway_hooks", "permission_exchange", "control_enabled"}, option.name),
                    option.name .. " is a protocol field, not an option")
            end
            test.is_true(#claude.profiles > 0)
            test.is_true(contains(claude.capabilities, "bypass"))
            test.is_true(contains(claude.capabilities, "profile-option"))
            test.is_true(contains(assert(drivers.get("codex")).capabilities, "write-anywhere"))
            test.eq(claude.credentials.files[1].path, ".claude/.credentials.json")
            test.is_true(claude.credentials.files[1].write_back)
            test.eq(claude.credentials.files[1].initialize[1].path, ".claude/.claude.json")
            test.eq(joined(claude.credentials.variables), "CLAUDE_CODE_OAUTH_TOKEN")
            test.eq(table.concat(claude.credentials.subscriptions, ","), "CLAUDE_CODE_OAUTH_TOKEN", "a Claude Code OAuth token is a subscription login")
            local codex = assert(drivers.get("codex"))
            test.eq(table.concat(codex.credentials.variables, ","), "CODEX_API_KEY")
            local opencode = assert(drivers.get("opencode"))
            test.is_false(contains(opencode.credentials.variables, "OPENCODE_CONFIG_CONTENT"), "configuration is not a credential")
        end)
        test.it("declares the supported headless API-key variables", function()
            local codex = assert(drivers.get("codex"))
            test.eq(joined(codex.credentials.variables), "CODEX_API_KEY")
            local agy = assert(drivers.get("agy"))
            test.eq(joined(agy.credentials.variables), "GEMINI_API_KEY")
            test.eq(agy.credentials.files[1].path, ".gemini/antigravity-cli/antigravity-oauth-token")
        end)
        test.it("selects Gemini API-key authentication explicitly for agy", function()
            local launch, err = drivers.launch("agy", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER,
                options = {model = "gemini-api://gemini-3.5-flash-lite", model_provider = "gemini"}})
            if not launch then error(tostring(err)) end
            test.is_true(contains(launch.argv, "gemini-api://gemini-3.5-flash-lite"))
            local settings = assert(file_at(launch, ".gemini/antigravity-cli/settings.json"))
            test.is_true(settings.content:find('"modelProvider":"gemini"', 1, true) ~= nil)
            test.is_nil(settings.composition)
            test.is_nil(settings.secret_fields)
            local plain = assert(drivers.launch("agy", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER}))
            test.is_nil(file_at(plain, ".gemini/antigravity-cli/settings.json"))
        end)
        test.it("renders provider-prefixed and variant Codex endpoint models", function()
            for _, model in ipairs({"deepseek/deepseek-v4.1-flash", "provider/model:variant"}) do
                local launch, err = drivers.launch("codex", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER,
                    endpoint = {protocol = "openai-responses", base_url = "https://models.example.test/v1", model = model}})
                if not launch then error(tostring(err)) end
                local config = assert(file_at(launch, ".codex/config.toml"))
                test.is_true(config.content:find('model = "' .. model .. '"', 1, true) ~= nil)
                test.is_true(config.content:find('env_key = "CODEX_API_KEY"', 1, true) ~= nil)
                test.eq(launch.stdin, "say pong")
                test.eq(launch.environment.CODEX_HOME, CLAUDE_HOME .. "/.codex")
            end
        end)
        test.it("accepts a brief up to its own bound, beyond the general text bound", function()
            local brief = string.rep("a", 96 * 1024)
            local launch, err = drivers.launch("codex", {brief = brief, home = CLAUDE_HOME, placement = placements.DOCKER})
            if not launch then error(tostring(err)) end
            test.eq(launch.stdin, brief)
            local refused, refused_err = drivers.launch("codex", {brief = brief .. "a", home = CLAUDE_HOME, placement = placements.DOCKER})
            test.is_nil(refused)
            test.is_true(errors.is(refused_err, errors.INVALID))
        end)
        test.it("names an unknown driver as not found", function()
            local driver, err = drivers.get("nonexistent")
            test.is_nil(driver)
            test.is_true(errors.is(err, errors.NOT_FOUND))
            local launch, launch_err = drivers.launch("nonexistent", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER})
            test.is_nil(launch)
            test.is_true(errors.is(launch_err, errors.NOT_FOUND))
        end)
        test.it("launches an unattended Claude run in a container with the driver's MCP configuration", function()
            local launch = assert(drivers.launch("claude", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER,
                unattended = true, options = {model = "sonnet"}}))
            test.eq(launch.executable, "claude")
            local argv = joined(launch.argv)
            test.is_true(argv:find("--permission-mode bypassPermissions", 1, true) ~= nil, argv)
            test.is_true(argv:find("--model sonnet", 1, true) ~= nil, argv)
            test.is_true(contains(launch.argv, "--strict-mcp-config"), argv)
            test.eq(launch.argv[#launch.argv], "say pong")
            test.eq(launch.environment.CLAUDE_CONFIG_DIR, CLAUDE_HOME .. "/.claude")
        end)
        test.it("passes Claude's schema on first and resumed turns", function()
            local spec = {type = "object", properties = {ok = {type = "boolean"}}}
            for _, resume in ipairs({false, true}) do
                local launch = assert(drivers.launch("claude", {brief = "report", home = CLAUDE_HOME, placement = placements.DOCKER,
                    resume_ref = resume and "session-id" or nil, options = {json_schema = spec}}))
                local argv = joined(launch.argv)
                test.is_true(argv:find('--json-schema {"properties":{"ok":{"type":"boolean"}},"type":"object"}', 1, true) ~= nil, argv)
                test.is_true(argv:find("--output-format stream-json", 1, true) ~= nil, argv)
            end
            local invalid, err = drivers.launch("claude", {brief = "report", home = CLAUDE_HOME,
                placement = placements.DOCKER, options = {json_schema = "{}"}})
            test.is_nil(invalid)
            test.is_true(errors.is(err, errors.INVALID))
        end)
        test.it("keeps the host API key out of the Claude child environment", function()
            local launch = assert(drivers.launch("claude", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER}))
            test.is_nil(launch.environment.ANTHROPIC_API_KEY)
            local executor = assert(exec.get("bee.drivers.tests.drivers:launch_executor"))
            local child = assert(executor:exec([[sh -c 'test -z "${ANTHROPIC_API_KEY+x}" && test "$CLAUDE_CONFIG_DIR" = /home/.claude']],
                {env = launch.environment}))
            assert(child:start())
            local code = child:wait()
            child:close()
            executor:release()
            test.eq(code, 0)
        end)
        test.it("renders the host gateway as the CLI's only MCP server", function()
            local launch = assert(drivers.launch("claude", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER,
                gateway = {endpoint = "172.17.0.1:9000", action_id = "run-1", tools = {"kb_search"}, hooks = {}, token_environment = "RUN_GATEWAY_TOKEN"}}))
            local argv = joined(launch.argv)
            test.is_true(argv:find("http://172.17.0.1:9000/mcp/run-1", 1, true) ~= nil, argv)
            test.is_true(argv:find("${RUN_GATEWAY_TOKEN}", 1, true) ~= nil, argv)
            test.is_true(argv:find("--allowedTools mcp__bee__session,mcp__bee__kb_search", 1, true) ~= nil, argv)
        end)
        test.it("launches an unattended Codex run with the brief on stdin", function()
            local launch = assert(drivers.launch("codex", {brief = "say pong", home = CLAUDE_HOME, placement = placements.DOCKER, unattended = true}))
            test.eq(launch.executable, "codex")
            test.is_true(contains(launch.argv, "--dangerously-bypass-approvals-and-sandbox"), joined(launch.argv))
            test.eq(launch.stdin, "say pong")
            for _, file in ipairs(launch.files) do
                test.is_nil(file.composition, file.path .. " composes onto a machine-home projection the host does not make")
            end
        end)
        test.it("does not route Claude subscription traffic to a custom endpoint", function()
            local claude = assert(drivers.get("claude"))
            test.eq(#claude.endpoints, 0)
            local launch, err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                endpoint = {protocol = "anthropic-messages", base_url = "http://models.example.internal:8000"}})
            test.is_nil(launch)
            test.is_true(errors.is(err, errors.INVALID), tostring(err))
        end)
        test.it("points Codex at a host endpoint through a model provider in its configuration", function()
            local codex = assert(drivers.get("codex"))
            test.is_true(contains(codex.endpoints, "openai-responses"))
            local launch = assert(drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                endpoint = {protocol = "openai-responses", base_url = "http://models.example.internal:8000/v1", model = "qwen3-coder"}}))
            local config = assert(file_at(launch, ".codex/config.toml"))
            for _, expected in ipairs({'base_url = "http://models.example.internal:8000/v1"', 'env_key = "CODEX_API_KEY"', 'wire_api = "responses"', 'model = "qwen3-coder"'}) do
                test.is_true(config.content:find(expected, 1, true) ~= nil, config.content)
            end
            test.is_nil(config.composition)
        end)
        test.it("refuses endpoints a driver does not declare or cannot point at", function()
            local unknown, unknown_err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                endpoint = {protocol = "openai-responses", base_url = "https://models.example.test/v1"}})
            test.is_nil(unknown)
            test.is_true(errors.is(unknown_err, errors.INVALID), tostring(unknown_err))
            local modelless, modelless_err = drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                endpoint = {protocol = "openai-responses", base_url = "https://models.example.test/v1"}})
            test.is_nil(modelless)
            test.is_true(errors.is(modelless_err, errors.INVALID), tostring(modelless_err))
            for _, url in ipairs({"ftp://models.example.internal", "models.example.internal:8000", "http://models.example.internal/v1?key=x"}) do
                local launch, err = drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                    endpoint = {protocol = "openai-responses", base_url = url, model = "model"}})
                test.is_nil(launch)
                test.is_true(errors.is(err, errors.INVALID), url .. ": " .. tostring(err))
            end
        end)
        test.it("refuses unattended runs a placement does not allow to bypass permissions", function()
            local launch, err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = without("bypass"), unattended = true})
            test.is_nil(launch)
            test.is_true(errors.is(err, errors.INVALID))
            test.is_true(tostring(err):find("permission capabilities exceed", 1, true) ~= nil, tostring(err))
        end)
        test.it("refuses an explicit option the unattended mode sets differently", function()
            local launch, err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                unattended = true, options = {permission_mode = "plan"}})
            test.is_nil(launch)
            test.is_true(tostring(err):find("permission_mode conflicts with unattended", 1, true) ~= nil, tostring(err))
        end)
        test.it("refuses protocol fields as options and an invalid placement", function()
            for _, name in ipairs({"placement", "resume_ref", "gateway_tools", "permission_exchange"}) do
                local launch, err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER, options = {[name] = {}}})
                test.is_nil(launch)
                test.is_true(errors.is(err, errors.INVALID), name)
            end
            local misplaced, misplaced_err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = {kind = "container",
                network = "bridge", allows = {}, mounts = {{resource = "workspace", target = "relative/path", access = "write"}}}})
            test.is_nil(misplaced)
            test.is_true(errors.is(misplaced_err, errors.INVALID), tostring(misplaced_err))
        end)
        test.it("runs Claude unattended where the placement allows only bypass", function()
            local launch = assert(drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = allowing({"bypass"}), unattended = true}))
            test.is_true(joined(launch.argv):find("--permission-mode bypassPermissions", 1, true) ~= nil, joined(launch.argv))
        end)
        test.it("keeps a rendered stdin that is larger than the brief", function()
            local brief = string.rep("a", 16384)
            local launch = assert(drivers.launch("agy", {brief = brief, home = CLAUDE_HOME, placement = placements.DOCKER}))
            test.is_true(type(launch.stdin) == "string" and launch.stdin:find(brief, 1, true) ~= nil)
        end)
        test.it("delivers Claude instructions given as the instructions option", function()
            local launch = assert(drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                options = {system_prompt_append = "Answer tersely."}}))
            local file = file_at(launch, ".bee/system-prompt-append.txt")
            test.eq(file and file.content, "Answer tersely.")
            test.is_true(joined(launch.argv):find("--append-system-prompt-file " .. CLAUDE_HOME .. "/.bee/system-prompt-append.txt", 1, true) ~= nil, joined(launch.argv))
            local both, err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER,
                instructions = "One.", options = {system_prompt_append = "Two."}})
            test.is_nil(both)
            test.is_true(errors.is(err, errors.INVALID))
        end)
        test.it("delivers Codex instructions into its own home without composing another configuration", function()
            local launch = assert(drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER, instructions = "Answer tersely."}))
            local config = assert(file_at(launch, ".codex/config.toml"))
            test.is_nil(config.composition)
            test.is_true(config.content:find("Answer tersely.", 1, true) ~= nil, config.content)
        end)
        test.it("renders every home variable a driver declares", function()
            local launch = assert(drivers.launch("opencode", {brief = "x", home = CLAUDE_HOME, placement = placements.DOCKER}))
            test.eq(launch.environment.XDG_CONFIG_HOME, CLAUDE_HOME .. "/.config")
            test.eq(launch.environment.XDG_DATA_HOME, CLAUDE_HOME .. "/.local/share")
        end)
        test.it("bounds Codex network and write reach by the placement's capabilities", function()
            local networked, network_err = drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = without("network"),
                options = {network_access = true, sandbox = "workspace-write"}})
            test.is_nil(networked)
            test.is_true(errors.is(network_err, errors.INVALID), tostring(network_err))
            local bypassed, bypass_err = drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = without("write-anywhere"), unattended = true})
            test.is_nil(bypassed)
            test.is_true(errors.is(bypass_err, errors.INVALID), tostring(bypass_err))
            local open_allows: {string} = {"profile-option"}
            for _, item in ipairs(placements.DOCKER.allows) do open_allows[#open_allows + 1] = item end
            local open_launch, open_err = drivers.launch("codex", {brief = "x", home = CLAUDE_HOME, placement = allowing(open_allows),
                options = {network_access = true, sandbox = "workspace-write"}})
            test.not_nil(open_launch, tostring(open_err))
        end)
        test.it("bounds configuration-bearing and sandbox-disabling options by their capabilities", function()
            local muse, muse_err = drivers.launch("muse", {brief = "x", home = CLAUDE_HOME, placement = without("network"), unattended = true})
            test.is_nil(muse)
            test.is_true(errors.is(muse_err, errors.INVALID), tostring(muse_err))
            test.is_true(tostring(muse_err):find("permission capabilities exceed", 1, true) ~= nil, tostring(muse_err))
            local open_allows: {string} = {"profile-option"}
            for _, item in ipairs(placements.DOCKER.allows) do if item ~= "bypass" then open_allows[#open_allows + 1] = item end end
            local settings, settings_err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = allowing(open_allows),
                options = {settings_ref = "/workspace/settings.json"}})
            test.is_nil(settings)
            test.is_true(errors.is(settings_err, errors.INVALID), tostring(settings_err))
            test.is_true(tostring(settings_err):find("permission capabilities exceed", 1, true) ~= nil, tostring(settings_err))
        end)
        test.it("launches with exactly the grant a host gives the library", function()
            -- The group the host binds through access_scope holds host_access.
            local group = assert(security.named_scope("bee.drivers.tests.host:drivers_users"))
            local scope = group:with(assert(security.policy("bee.drivers.tests.drivers:host_grant")))
            local caller = assert(funcs.new():with_scope(scope))
            for _, driver in ipairs({"claude", "pi"}) do
                local reply, err = caller:call("bee.drivers.tests.drivers:launch_probe", driver)
                if err then error(tostring(err)) end
                test.is_true(reply.ok == true, tostring(reply.error))
                test.eq(reply.executable, driver)
                test.eq(reply.drivers, 7)
            end
        end)
        test.it("applies a placement's per-option ceilings before its allowances and names the placement", function()
            local limited: placement.Placement = {kind = "container", mounts = {}, network = "bridge", allows = placements.DOCKER.allows,
                ref = "fixture.placement:docker", option_ceilings = {claude = {permission_mode = {"prompt", "read"}}}}
            local refused, refused_err = drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = limited, unattended = true})
            test.is_nil(refused)
            test.is_true(tostring(refused_err):find("permission_mode: permission capabilities exceed the host ceiling for placement fixture.placement:docker", 1, true) ~= nil, tostring(refused_err))
            local planned = assert(drivers.launch("claude", {brief = "x", home = CLAUDE_HOME, placement = limited, options = {permission_mode = "plan"}}))
            test.is_true(joined(planned.argv):find("--permission-mode plan", 1, true) ~= nil, joined(planned.argv))
        end)
        test.it("reads a recorded Claude stream fed in chunks into records and one terminal report", function()
            local terminal, observations, problems = read("claude", "/claude/stream-json-2/plain.jsonl", 37)
            test.is_true(observations > 0)
            test.eq(problems, 0)
            test.eq(assert(terminal).outcome, "succeeded")
            test.eq(assert(terminal).answer, "pong")
        end)
        test.it("returns a Claude result's native data from the public reader", function()
            local reader = assert(drivers.reader("claude"))
            local step = assert(reader:feed('{"type":"result","subtype":"success","result":"Done.","structured_output":{"ok":true}}\n'))
            local terminal = assert(step.terminal)
            test.eq(terminal.answer, "Done.")
            test.eq(terminal.structured_output.ok, true)
            test.eq(#step.problems, 0)
        end)
        test.it("keeps Codex exec JSON output in the answer when the protocol reports text", function()
            local reader = assert(drivers.reader("codex"))
            local step = assert(reader:feed([[
{"type":"turn.started"}
{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"{\"ok\":true}"}}
{"type":"turn.completed"}
]]))
            local terminal = assert(step.terminal)
            test.eq(terminal.answer, '{"ok":true}')
            test.is_nil(terminal.structured_output)
        end)
        test.it("reads a recorded Codex stream with provider notices", function()
            local terminal, observations = read("codex", "/codex/exec-json-1/tool.jsonl", 64)
            test.is_true(observations > 0)
            test.eq(assert(terminal).outcome, "succeeded")
        end)
        test.it("reads real API-key Codex captures from OpenAI and OpenRouter", function()
            for _, provider in ipairs({"openai", "openrouter"}) do
                local terminal, observations, problems = read("codex", "/codex/api-key-0.163.0/" .. provider .. ".jsonl", 37)
                test.is_true(observations > 0)
                test.eq(problems, 0)
                test.eq(assert(terminal).outcome, "succeeded")
                test.eq(assert(terminal).answer, "pong")
            end
        end)
        test.it("reads a real Gemini API-key agy capture", function()
            local terminal, observations, problems = read("agy", "/agy/api-key-1.4.5/gemini.jsonl", 37)
            test.is_true(observations > 0)
            test.eq(problems, 0)
            test.eq(assert(terminal).outcome, "succeeded")
            test.eq(assert(terminal).answer, "pong\n")
        end)
        test.it("reports frames that are not JSON as problems", function()
            local reader = assert(drivers.reader("claude", false))
            local step = assert(reader:feed("not json\n"))
            test.eq(#step.problems, 1)
            test.eq(step.problems[1].index, 1)
            test.eq(#step.observations, 0)
        end)
    end)
end

return test.run_cases(define_tests)

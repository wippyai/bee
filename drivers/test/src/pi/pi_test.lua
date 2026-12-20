-- SPDX-License-Identifier: MIT
local test = require("test")
local fs = require("fs")
local json = require("json")
local registry = require("registry")
local codec = require("codec")
local normalize = require("host_methods").normalize("pi")
local prepare = require("host_methods").prepare("pi")
local dispatch = require("host_methods").dispatch("pi")
local configure = require("host_methods").configure("pi")
local descriptor = require("descriptor")
local profile = require("profile")
local format = require("format")
local drivers = require("drivers")
local placements = require("placements")
local bounds = require("bounds")
local observation = require("observation")
local types = require("types")
local configuration = require("configuration")
local configuration_types = require("configuration_types")
type Object = {[string]: unknown}
local function object(value: unknown): Object return assert(bounds.object(value)) end
local function fixture(name: string): string
    return assert(assert(fs.get("bee.drivers.tests:fixtures")):readfile("pi/json-1/" .. name .. ".jsonl"))
end
local function feed(state: codec.State, envelope: Object, index: integer): codec.Step
    local result = codec.normalize(state, index, envelope)
    for _, item in ipairs(result.observations) do
        local decoded, err = observation.decode(item)
        assert(decoded, tostring(err))
    end
    assert(codec.decode_state(state))
    return result
end
local function message(stop: string, text: string, error: string?): Object
    return {role = "assistant", content = {{type = "text", text = text}}, stopReason = stop,
        errorMessage = error, usage = {input = 10, output = 5, cacheRead = 2}}
end
local function completed(stop: string, text: string, error: string?): codec.State
    local state = codec.new(false)
    feed(state, {type = "agent_start"}, 0)
    local msg = message(stop, text, error)
    feed(state, {type = "message_end", message = msg}, 1)
    feed(state, {type = "agent_end", messages = {msg}}, 2)
    return state
end
local function define_tests()
    test.describe("Pi driver", function()
        test.it("declares the frozen descriptor and eight exact credential variables", function()
            local cli = assert(descriptor.load("bee.drivers.pi.descriptor:cli"))
            test.eq(cli.schema_revision, "bee.driver.cli-descriptor@4")
            test.eq(cli.executable, "pi")
            test.eq(cli.codec, "pi-json")
            local keys = assert(format.decode(assert(registry.get("bee.drivers.pi.credentials:credential_format")).data))
            test.eq(keys.schema_revision, "bee.credential-format@2")
            test.eq(table.concat(keys.environments, ","), "ANTHROPIC_API_KEY,OPENAI_API_KEY,GEMINI_API_KEY,OPENROUTER_API_KEY,GROQ_API_KEY,XAI_API_KEY,MISTRAL_API_KEY,DEEPSEEK_API_KEY")
            test.is_nil(keys.file)
            local selected = assert(profile.decode(object(assert(registry.get("bee.drivers.pi.profiles:profiles")).data).driver))
            test.eq(selected.default_profile, "batch")
            test.eq(#selected.profiles, 2)
            test.eq(selected.implementation_version, "1.8.0")
            test.eq(selected.profiles[1].resume.strategy, "per-process")
            test.eq(selected.profiles[1].inbound[1], "next_turn")
            test.eq(selected.profiles[1].permission_exchange.mode, "none")
            test.is_false(selected.profiles[1].exit_codes_trustworthy)
            test.eq(selected.profiles[2].id, "window")
            test.eq(selected.profiles[2].mode, "window")
            test.eq(selected.profiles[2].protocol, "pty")
            test.eq(#selected.profiles[2].hooks.events, 0)
        end)
        test.it("opens the interactive terminal with the same provider, MCP and tool selection", function()
            local gateway = {endpoint = "127.0.0.1:7001", action_id = "action-1", tools = {"docs"}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}
            local launch = assert(drivers.launch("pi", {profile_id = "window", brief = "", home = "/home", placement = placements.DOCKER,
                gateway = gateway, options = {provider = "anthropic", model = "claude-sonnet-4-6"}}))
            local line = table.concat(launch.argv, " ")
            test.eq(line, "--no-extensions -e builtin:mcp --no-skills --no-prompt-templates --no-context-files --offline --provider anthropic --model claude-sonnet-4-6 --tools read,bash,edit,write,mcp__bee__*")
            test.is_nil(launch.stdin)
            test.eq(launch.readiness, "terminal:attached")
            test.eq(#launch.files, 1)
            test.eq(launch.files[1].path, ".pi/agent/mcp.json")
            test.eq(launch.environment.PI_CODING_AGENT_DIR, "/home/.pi/agent")
            local prompted = assert(drivers.launch("pi", {profile_id = "window", brief = "-start here", home = "/home", placement = placements.DOCKER}))
            local tail = prompted.argv[#prompted.argv]
            test.eq(tail, "-start here")
            test.eq(prompted.argv[#prompted.argv - 1], "--")
            for _, options in ipairs({{resume_ref = "id"}, {gateway_hooks = {"Stop"}}}) do
                local input: Object = {profile_id = "window", brief = "x"}
                for name, value in pairs(options) do input[name] = value end
                test.is_false(prepare.handle(input).ok)
            end
        end)
        test.it("delivers an OpenAI-compatible endpoint key in the variable its provider reads", function()
            local keys = assert(format.decode(assert(registry.get("bee.drivers.pi.credentials:openai_format")).data))
            test.eq(table.concat(keys.environments, ","), "OPENAI_API_KEY")
            for name, want in pairs({anthropic_api_key = {"pi_anthropic_key", "pi", "bee.drivers.pi.credentials:credential_format"},
                openai_api_key = {"pi_openai_key", "pi-openai", "bee.drivers.pi.credentials:openai_format"}}) do
                local entry = assert(registry.get("bee.drivers.pi.env:" .. name))
                local meta = object(entry.meta)
                test.eq(meta.type, "bee.credential_source")
                test.eq(meta.credential_name, want[1])
                local credential = object(meta.credential)
                test.eq(credential.provider, want[2])
                test.eq(credential.format_ref, want[3])
            end
        end)
        test.it("renders unattended batch argv and preserves a literal stdin prompt", function()
            local prompt = "-literal @prompt\nwith 'quotes' and $symbols"
            local launch = assert(drivers.launch("pi", {brief = prompt, home = "/home", placement = placements.DOCKER,
                unattended = true, options = {provider = "anthropic", model = "anthropic/claude-sonnet-4-6:high", thinking = "high"}}))
            test.eq(launch.executable, "pi")
            test.eq(launch.stdin, prompt)
            test.is_true(launch.stdin_eof)
            test.eq(table.concat(launch.argv, " "), "-p --mode json --no-extensions --no-skills --no-prompt-templates --no-context-files --offline --provider anthropic --model anthropic/claude-sonnet-4-6:high --thinking high --tools read,bash,edit,write")
            test.eq(launch.environment.PI_CODING_AGENT_DIR, "/home/.pi/agent")
            test.eq(#launch.files, 0)
        end)
        test.it("renders tool subsets and an empty allowlist", function()
            for _, tools in ipairs({"read,grep", ""}) do
                local reply = prepare.handle({profile_id = "batch", brief = "x", tools = tools})
                test.is_true(reply.ok, tostring(reply.error))
                local argv = assert(bounds.ids(object(reply.launch).argv, true))
                local tail = table.concat(argv, " ")
                test.is_true(tail:find(tools == "" and "--no-tools" or "--tools read,grep", 1, true) ~= nil, tail)
            end
        end)
        test.it("validates provider, model, thinking, tools, profiles and unsupported protocols", function()
            for _, options in ipairs({{provider = "cerebras"}, {model = "--unsafe"}, {thinking = "max"}, {tools = "Bad Tool!"},
                {resume_ref = "--session"}, {gateway_tools = {"Bad-Tool"}}, {gateway_hooks = {"Stop"}}, {permission_mode = "bypass"}}) do
                local input: Object = {profile_id = "batch", brief = "x"}
                for name, value in pairs(options) do input[name] = value end
                test.is_false(prepare.handle(input).ok)
            end
            test.is_false(prepare.handle({profile_id = "session", brief = "x"}).ok)
        end)
        test.it("bounds unconfined tool capabilities through the placement", function()
            local launch, err = drivers.launch("pi", {brief = "x", home = "/home", placement = {
                kind = "container", network = "bridge", mounts = {}, allows = {"read"}}, unattended = true})
            test.is_nil(launch)
            test.not_nil(err)
        end)
        test.it("projects an Anthropic endpoint through the existing provider template", function()
            local launch = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER,
                options = {provider = "anthropic", model = "claude-sonnet-4-6"},
                endpoint = {protocol = "anthropic-messages", base_url = "http://models.example.com:8000"}}))
            test.eq(#launch.files, 1)
            test.eq(launch.files[1].path, ".pi/agent/models.json")
            local document = object(json.decode(launch.files[1].content))
            test.eq(object(object(document.providers).anthropic).baseUrl, "http://models.example.com:8000")
            test.is_nil(launch.environment.ANTHROPIC_API_KEY)
            test.not_nil(configuration.decode_file(launch.files[1]))
            local default = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER,
                endpoint = {protocol = "anthropic-messages", base_url = "https://models.example.com"}}))
            local providers = 0
            for index, token in ipairs(default.argv) do
                if token == "--provider" then providers = providers + 1; test.eq(default.argv[index + 1], "anthropic") end
            end
            test.eq(providers, 1)
            for _, options in ipairs({{provider = "openai"}, {model = "openai/gpt-4o"}}) do
                local rejected = drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, options = options,
                    endpoint = {protocol = "anthropic-messages", base_url = "https://models.example.com"}})
                test.is_nil(rejected)
            end
        end)
        test.it("rejects malformed provider configuration and gateway delivery", function()
            for _, request in ipairs({{provider_ref = "test:endpoint", provider = {meta = {type = "wrong"}, data = {}}},
                {provider_ref = "test:endpoint", provider = {meta = {type = "bee.pi_provider"}, data = {base_url = "https://models.example.com", command = "bad"}}},
                {provider_ref = "test:endpoint", provider = {meta = {type = "bee.pi_provider"}, data = {base_url = "file:///secret"}}},
                {gateway = {endpoint = "gateway:8000", action_id = "action", tools = {"read"}, hooks = {"Stop"}, token_environment = "BEE_TOKEN", hook_token_environment = "BEE_HOOK"}},
                {provider_ref = "test:endpoint", provider = {meta = {type = "bee.pi_provider"}, data = {api = "openai-completions", base_url = "https://models.example.com", model = "m"}}},
                {provider_ref = "test:endpoint", provider = {meta = {type = "bee.pi_provider"}, data = {api = "openai-completions", base_url = "https://models.example.com", model = "m", key_environment = "lower"}}},
                {provider_ref = "test:endpoint", provider = {meta = {type = "bee.pi_provider"}, data = {api = "gemini", base_url = "https://models.example.com"}}}}) do
                test.is_false(configure.handle(request).ok)
            end
        end)
        test.it("resumes a session by id and keeps the batch stdin closed after the brief", function()
            local first = assert(drivers.launch("pi", {brief = "first", home = "/home", placement = placements.DOCKER}))
            test.is_true(first.stdin_eof)
            test.is_true(table.concat(first.argv, " "):find("--no-session", 1, true) == nil)
            local resumed = assert(drivers.launch("pi", {brief = "-next @turn", home = "/home", placement = placements.DOCKER, resume_ref = "01a24303-22e1-711d-a9ac-b2b895688f4e"}))
            test.eq(resumed.stdin, "-next @turn")
            test.is_true(resumed.stdin_eof)
            local line = table.concat(resumed.argv, " ")
            test.is_true(line:find("--session 01a24303-22e1-711d-a9ac-b2b895688f4e", 1, true) ~= nil, line)
            test.is_true(line:find("--no-session", 1, true) == nil, line)
            test.is_false(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, resume_ref = "--session"}) ~= nil)
        end)
        test.it("delivers the Bee gateway as an MCP file and exposes its tools directly", function()
            local gateway = {endpoint = "127.0.0.1:7001", action_id = "action-1", tools = {"docs", "overlay"}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}
            local launch = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, gateway = gateway, unattended = true}))
            local line = table.concat(launch.argv, " ")
            test.is_true(line:find("--no-extensions -e builtin:mcp", 1, true) ~= nil, line)
            test.is_true(line:find("--tools read,bash,edit,write,mcp__bee__*", 1, true) ~= nil, line)
            test.eq(#launch.files, 1)
            test.eq(launch.files[1].path, ".pi/agent/mcp.json")
            test.not_nil(configuration.decode_file(launch.files[1]))
            local server = object(object(object(json.decode(launch.files[1].content)).mcpServers).bee)
            test.eq(server.url, "http://127.0.0.1:7001/mcp/action-1")
            test.eq(server.exposure, "direct")
            test.eq(object(server.headers).Authorization, "Bearer ${BEE_GATEWAY_TOKEN}")
            test.is_nil(launch.environment.BEE_GATEWAY_TOKEN)
            local mcp_only = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, gateway = gateway, options = {tools = ""}}))
            local only = table.concat(mcp_only.argv, " ")
            test.is_true(only:find("--tools mcp__bee__*", 1, true) ~= nil, only)
            test.is_true(only:find("--no-tools", 1, true) == nil, only)
            local plain = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER}))
            test.is_true(table.concat(plain.argv, " "):find("builtin:mcp", 1, true) == nil)
            test.eq(#plain.files, 0)
        end)
        test.it("projects an OpenAI-compatible endpoint as a custom provider whose key stays in the environment", function()
            local launch = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER,
                endpoint = {protocol = "openai-completions", base_url = "http://models.example.com:8000/v1", model = "local-model-1"},
                gateway = {endpoint = "127.0.0.1:7001", action_id = "a", tools = {"docs"}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}}))
            local models
            for _, file in ipairs(launch.files) do
                test.not_nil(configuration.decode_file(file))
                if file.path == ".pi/agent/models.json" then models = file end
            end
            local file = assert(models)
            test.is_true(file.content:find("sk-", 1, true) == nil)
            local provider = object(object(object(json.decode(file.content)).providers).endpoint)
            test.eq(provider.baseUrl, "http://models.example.com:8000/v1")
            test.eq(provider.api, "openai-completions")
            test.eq(provider.apiKey, "$OPENAI_API_KEY")
            test.is_true(provider.authHeader)
            test.eq(object(assert(bounds.array(provider.models, 8))[1]).id, "local-model-1")
            local line = table.concat(launch.argv, " ")
            test.is_true(line:find("--provider endpoint --model local-model-1", 1, true) ~= nil, line)
            local explicit = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, options = {model = "local-model-1"},
                endpoint = {protocol = "openai-completions", base_url = "https://models.example.com/v1", model = "local-model-1"}}))
            local count = 0
            for _, token in ipairs(explicit.argv) do if token == "--model" then count = count + 1 end end
            test.eq(count, 1)
            for _, options in ipairs({{provider = "openai"}, {model = "other-model"}}) do
                local rejected = drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, options = options,
                    endpoint = {protocol = "openai-completions", base_url = "https://models.example.com/v1", model = "local-model-1"}})
                test.is_nil(rejected)
            end
            local modelless = drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER,
                endpoint = {protocol = "openai-completions", base_url = "https://models.example.com/v1"}})
            test.is_nil(modelless)
        end)
        test.it("renders custom providers from the profile into models.json and counts a configured models file as login evidence", function()
            local providers = {endpoint = {baseUrl = "http://models.example.com:8000/v1", api = "openai-completions", apiKey = "$OPENAI_API_KEY",
                authHeader = true, models = {{id = "local-model-1", name = "Local", contextWindow = 200000, maxTokens = 16384}}}}
            local launch = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER,
                options = {providers = providers, model = "endpoint/local-model-1"}}))
            test.eq(#launch.files, 1)
            test.eq(launch.files[1].path, ".pi/agent/models.json")
            local provider = object(object(object(json.decode(launch.files[1].content)).providers).endpoint)
            test.eq(provider.apiKey, "$OPENAI_API_KEY")
            test.eq(provider.baseUrl, "http://models.example.com:8000/v1")
            test.is_true(table.concat(launch.argv, " "):find("--model endpoint/local-model-1", 1, true) ~= nil, table.concat(launch.argv, " "))
            local delivered = {endpoint = {baseUrl = "http://models.example.com:8000/v1", api = "openai-completions", apiKey = "$ANTHROPIC_API_KEY",
                authHeader = true, models = {{id = "local-model-1"}}}}
            local accepted = assert(drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, options = {providers = delivered, model = "endpoint/local-model-1"}}))
            test.eq(object(object(object(json.decode(accepted.files[1].content)).providers).endpoint).apiKey, "$ANTHROPIC_API_KEY")
            local literal = {endpoint = {baseUrl = "http://models.example.com:8000/v1", api = "openai-completions", apiKey = "sk-literal", models = {{id = "m"}}}}
            local refused = drivers.launch("pi", {brief = "x", home = "/home", placement = placements.DOCKER, options = {providers = literal}})
            test.is_nil(refused)
            local cli = assert(descriptor.load("bee.drivers.pi.descriptor:cli"))
            local login = assert(cli.login_evidence)
            local found = false
            for _, evidence in ipairs(login.any_of) do
                if evidence.kind == "file_exists" then
                    for _, path in ipairs(evidence.paths) do if path == ".pi/agent/models.json" then found = true end end
                end
            end
            test.is_true(found)
        end)
        test.it("delivers trait instructions once via private-home file and --append-system-prompt alongside MCP", function()
            local gateway = {endpoint = "127.0.0.1:7001", action_id = "action-1", tools = {"docs"}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}
            local rules = "Follow repo rules."
            local function count_pair(argv: {string}, flag: string, value: string): integer
                local count = 0
                for index, token in ipairs(argv) do
                    if token == flag and argv[index + 1] == value then count = count + 1 end
                end
                return count
            end
            local function find_file(files: {configuration_types.Configuration}, path: string): configuration_types.Configuration?
                for _, file in ipairs(files) do if file.path == path then return file end end
                return nil
            end
            local cases: {{name: string, request: Object, want_stdin: string?}} = {
                {name = "batch", request = {profile_id = "batch", brief = "hi", home = "/opt/agent", options = {},
                    placement = placements.DOCKER, gateway = gateway, instructions = rules}, want_stdin = "hi"},
                {name = "resume", request = {profile_id = "batch", brief = "next", home = "/opt/agent", options = {},
                    resume_ref = "01a24303-22e1-711d-a9ac-b2b895688f4e", placement = placements.DOCKER, gateway = gateway, instructions = rules}, want_stdin = "next"},
                {name = "window", request = {profile_id = "window", brief = "", home = "/opt/agent", options = {},
                    placement = placements.DOCKER, gateway = gateway, instructions = rules}, want_stdin = nil},
                {name = "option", request = {profile_id = "batch", brief = "hi", home = "/opt/agent",
                    options = {system_prompt_append = rules}, placement = placements.DOCKER, gateway = gateway}, want_stdin = "hi"},
            }
            for _, case in ipairs(cases) do
                local launch, err = drivers.launch("pi", case.request :: any)
                assert(launch, case.name .. ": " .. tostring(err))
                local prompt_path = "/opt/agent/.bee/system-prompt-append.txt"
                test.eq(count_pair(launch.argv, "--append-system-prompt", prompt_path), 1, case.name)
                local line = table.concat(launch.argv, " ")
                test.is_true(line:find(rules, 1, true) == nil, case.name .. ": instruction text must not appear in argv")
                test.is_true(line:find("BEE_GATEWAY_TOKEN", 1, true) == nil, case.name .. ": gateway token env must not appear in argv")
                test.is_true(line:find("--no-extensions -e builtin:mcp", 1, true) ~= nil, case.name .. ": " .. line)
                test.is_true(line:find("--tools read,bash,edit,write,mcp__bee__*", 1, true) ~= nil, case.name .. ": " .. line)
                test.eq(launch.stdin, case.want_stdin, case.name)
                test.eq(launch.environment.PI_CODING_AGENT_DIR, "/opt/agent/.pi/agent", case.name)
                test.is_nil(launch.environment.BEE_GATEWAY_TOKEN, case.name)
                local prompt_file = assert(find_file(launch.files, ".bee/system-prompt-append.txt"), case.name)
                test.eq(prompt_file.content, rules, case.name)
                test.not_nil(configuration.decode_file(prompt_file), case.name)
                local mcp_file = assert(find_file(launch.files, ".pi/agent/mcp.json"), case.name)
                test.not_nil(configuration.decode_file(mcp_file), case.name)
                local server = object(object(object(json.decode(mcp_file.content)).mcpServers).bee)
                test.eq(server.url, "http://127.0.0.1:7001/mcp/action-1", case.name)
                test.eq(server.exposure, "direct", case.name)
                test.eq(object(server.headers).Authorization, "Bearer ${BEE_GATEWAY_TOKEN}", case.name)
                test.eq(#launch.files, 2, case.name)
            end
            local both, both_err = drivers.launch("pi", {profile_id = "batch", brief = "hi", home = "/opt/agent",
                placement = placements.DOCKER, instructions = "One.", options = {system_prompt_append = "Two."}})
            test.is_nil(both)
            test.is_true(errors.is(both_err, errors.INVALID), tostring(both_err))
        end)
        test.it("verifies custom endpoint protocols and credential env selection through public API", function()
            local info = assert(drivers.get("pi"))
            test.eq(table.concat(info.endpoints, ","), "anthropic-messages,openai-completions")
            test.eq(table.concat(info.credentials.variables, ","), "ANTHROPIC_API_KEY,OPENAI_API_KEY,GEMINI_API_KEY,OPENROUTER_API_KEY,GROQ_API_KEY,XAI_API_KEY,MISTRAL_API_KEY,DEEPSEEK_API_KEY")
            local gateway = {endpoint = "127.0.0.1:7001", action_id = "action-2", tools = {"docs"}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}
            local function find_file(files: {configuration_types.Configuration}, path: string): configuration_types.Configuration?
                for _, file in ipairs(files) do if file.path == path then return file end end
                return nil
            end
            local openai = assert(drivers.launch("pi", {profile_id = "batch", brief = "hi", home = "/opt/agent",
                placement = placements.DOCKER, gateway = gateway, instructions = "Follow repo rules.",
                endpoint = {protocol = "openai-completions", base_url = "https://models.example.com/v1", model = "local-model-1"}}))
            test.eq(#openai.files, 3)
            local openai_models = object(object(object(json.decode(assert(find_file(openai.files, ".pi/agent/models.json")).content)).providers).endpoint)
            test.eq(openai_models.api, "openai-completions")
            test.eq(openai_models.apiKey, "$OPENAI_API_KEY")
            test.is_true(openai_models.authHeader)
            test.is_nil(openai.environment.OPENAI_API_KEY)
            test.is_nil(openai.environment.ANTHROPIC_API_KEY)
            test.is_nil(openai.environment.BEE_GATEWAY_TOKEN)
            test.not_nil(find_file(openai.files, ".pi/agent/mcp.json"))
            test.eq(assert(find_file(openai.files, ".bee/system-prompt-append.txt")).content, "Follow repo rules.")
            local openai_line = table.concat(openai.argv, " ")
            test.is_true(openai_line:find("--provider endpoint --model local-model-1", 1, true) ~= nil, openai_line)
            test.is_true(openai_line:find("--append-system-prompt /opt/agent/.bee/system-prompt-append.txt", 1, true) ~= nil, openai_line)
            local anthropic = assert(drivers.launch("pi", {profile_id = "batch", brief = "hi", home = "/opt/agent",
                placement = placements.DOCKER, gateway = gateway, instructions = "Follow repo rules.",
                endpoint = {protocol = "anthropic-messages", base_url = "https://models.example.com"}}))
            test.eq(#anthropic.files, 3)
            local anthropic_models = object(object(object(json.decode(assert(find_file(anthropic.files, ".pi/agent/models.json")).content)).providers).anthropic)
            test.eq(anthropic_models.baseUrl, "https://models.example.com")
            test.is_nil(anthropic_models.apiKey)
            test.is_nil(anthropic.environment.ANTHROPIC_API_KEY)
            test.is_nil(anthropic.environment.OPENAI_API_KEY)
            test.is_nil(anthropic.environment.BEE_GATEWAY_TOKEN)
            test.eq(assert(find_file(anthropic.files, ".bee/system-prompt-append.txt")).content, "Follow repo rules.")
            local unsupported, unsupported_err = drivers.launch("pi", {profile_id = "batch", brief = "hi", home = "/opt/agent",
                placement = placements.DOCKER, endpoint = {protocol = "openai-responses", base_url = "https://models.example.com/v1", model = "m"}})
            test.is_nil(unsupported)
            test.is_true(errors.is(unsupported_err, errors.INVALID), tostring(unsupported_err))
            for _, spec in ipairs({
                {api = "openai-completions", key = "$OPENAI_API_KEY"},
                {api = "openai-responses", key = "$OPENAI_API_KEY"},
                {api = "anthropic-messages", key = "$ANTHROPIC_API_KEY"},
            }) do
                local custom = assert(drivers.launch("pi", {profile_id = "batch", brief = "hi", home = "/opt/agent",
                    placement = placements.DOCKER, options = {model = "custom/m", providers = {
                        custom = {baseUrl = "https://models.example.com/v1", api = spec.api, apiKey = spec.key, authHeader = true, models = {{id = "m"}}},
                    }}}))
                local rendered = object(object(object(json.decode(assert(find_file(custom.files, ".pi/agent/models.json")).content)).providers).custom)
                test.eq(rendered.api, spec.api)
                test.eq(rendered.apiKey, spec.key)
                test.is_nil(custom.environment.OPENAI_API_KEY)
                test.is_nil(custom.environment.ANTHROPIC_API_KEY)
            end
            local wrong_key, wrong_key_err = drivers.launch("pi", {profile_id = "batch", brief = "hi", home = "/opt/agent",
                placement = placements.DOCKER, options = {providers = {
                    custom = {baseUrl = "https://models.example.com/v1", api = "openai-completions", apiKey = "$GEMINI_API_KEY", models = {{id = "m"}}},
                }}})
            test.is_nil(wrong_key)
            test.is_true(errors.is(wrong_key_err, errors.INVALID), tostring(wrong_key_err))
        end)
        test.it("reads the Pi 1.8 captures: system messages, settle markers and a 401", function()
            for _, name in ipairs({"v18-tool", "v18-error"}) do
                local reader = assert(drivers.reader("pi"))
                local content = fixture(name)
                local calls = 0
                for offset = 1, #content, 4096 do
                    local step = assert(reader:feed(content:sub(offset, offset + 4095)))
                    test.eq(#step.problems, 0)
                    for _, item in ipairs(step.observations) do
                        assert(observation.decode(item))
                        if item.type == "tool.call" then calls = calls + 1 end
                    end
                end
                local terminal = assert(assert(reader:finish()).terminal)
                test.eq(terminal.outcome, name == "v18-error" and "failed" or "succeeded")
                test.eq(calls, name == "v18-tool" and 1 or 0)
                if name == "v18-tool" then
                    test.eq(terminal.answer, "done")
                    test.eq(assert(terminal.usage).input_tokens > 0, true)
                else test.is_true(assert(terminal.error).message:find("401", 1, true) ~= nil) end
            end
        end)
        test.it("treats an agent_end that will retry as unfinished", function()
            local state = codec.new(false)
            feed(state, {type = "agent_start"}, 0)
            local failed = message("error", "", "529 overloaded")
            feed(state, {type = "message_end", message = failed}, 1)
            feed(state, {type = "agent_end", messages = {failed}, willRetry = true}, 2)
            test.eq(assert(codec.finish(assert(codec.decode_state(state)), 3).terminal).outcome, "uncertain")
            local fresh = codec.new(false)
            feed(fresh, {type = "agent_start"}, 0)
            feed(fresh, {type = "message_end", message = failed}, 1)
            feed(fresh, {type = "agent_end", messages = {failed}, willRetry = true}, 2)
            local good = message("stop", "recovered", nil)
            feed(fresh, {type = "agent_start"}, 3)
            feed(fresh, {type = "message_end", message = good}, 4)
            feed(fresh, {type = "agent_end", messages = {good}, willRetry = false}, 5)
            local settled = feed(fresh, {type = "agent_settled", aborted = false}, 6)
            test.eq(#settled.observations, 0)
            test.eq(assert(codec.finish(fresh, 7).terminal).answer, "recovered")
        end)
        for _, name in ipairs({"plain", "tool", "error", "stdin"}) do
            test.it("reads the real " .. name .. " capture through the activated library in tiny chunks", function()
                for _, size in ipairs({1, 7, 65536}) do
                    local reader = assert(drivers.reader("pi"))
                    local content = fixture(name)
                    local calls, results = 0, 0
                    for offset = 1, #content, size do
                        local step = assert(reader:feed(content:sub(offset, offset + size - 1)))
                        test.eq(#step.problems, 0)
                        test.is_nil(step.terminal)
                        for _, item in ipairs(step.observations) do
                            assert(observation.decode(item))
                            if item.type == "tool.call" then
                                calls = calls + 1
                                test.eq(object(item.data).tool_name, "bash")
                            elseif item.type == "tool.result" then
                                results = results + 1
                                test.eq(object(item.data).outcome, "succeeded")
                            end
                        end
                    end
                    local last = assert(reader:finish())
                    local terminal = assert(last.terminal)
                    assert(types.decode_terminal(terminal))
                    test.eq(terminal.outcome, name == "error" and "failed" or "succeeded")
                    test.is_nil(terminal.resume_ref)
                    if name == "error" then
                        test.is_false(assert(terminal.error).retryable)
                        test.is_true(assert(terminal.error).message:find("401", 1, true) ~= nil)
                    else test.eq(terminal.answer, "fixture answer") end
                    test.eq(calls, name == "tool" and 1 or 0)
                    test.eq(results, calls)
                    test.eq(assert(terminal.usage).input_tokens, name == "error" and 0 or name == "tool" and 20 or 10)
                end
            end)
        end
        test.it("keeps missing, truncated and intermediate terminals uncertain", function()
            for _, name in ipairs({"plain", "tool", "error"}) do
                local state = codec.new(false)
                for line in fixture(name):gmatch("([^\n]+)\n") do
                    local event = object(json.decode(line))
                    if event.type ~= "agent_end" then feed(state, event, 1) end
                end
                test.eq(assert(codec.finish(state, 2).terminal).outcome, "uncertain")
            end
            test.eq(assert(codec.finish(codec.new(false), 0).terminal).outcome, "uncertain")
            local state = completed("toolUse", "", nil)
            test.eq(assert(codec.finish(state, 4).terminal).outcome, "uncertain")
        end)
        test.it("waits for internal retries and uses the final agent loop", function()
            local state = completed("error", "", "429 rate limit")
            feed(state, {type = "auto_retry_start", attempt = 1, maxAttempts = 3, delayMs = 2000, errorMessage = "429 rate limit"}, 3)
            test.eq(assert(codec.finish(assert(codec.decode_state(state)), 4).terminal).outcome, "uncertain")
            feed(state, {type = "agent_start"}, 4)
            local msg = message("stop", "retried answer", nil)
            feed(state, {type = "message_end", message = msg}, 5)
            feed(state, {type = "auto_retry_end", success = true, attempt = 1}, 6)
            feed(state, {type = "agent_end", messages = {msg}}, 7)
            local terminal = assert(codec.finish(state, 8).terminal)
            test.eq(terminal.outcome, "succeeded")
            test.eq(terminal.answer, "retried answer")
        end)
        test.it("retries only rate limits and server errors", function()
            for _, status in ipairs({400, 401, 403, 404, 408, 429, 500, 503, 599}) do
                local terminal = assert(codec.finish(completed("error", "", tostring(status) .. " provider error"), 4).terminal)
                test.eq(terminal.outcome, "failed")
                test.eq(assert(terminal.error).retryable, status == 429 or status >= 500)
            end
            test.is_false(assert(assert(codec.finish(completed("error", "", "unknown API failure"), 4).terminal).error).retryable)
            test.is_false(assert(assert(codec.finish(completed("error", "", "401 rate_limit_error"), 4).terminal).error).retryable)
        end)
        test.it("reports output limits and cancellation without a successful answer", function()
            for _, stop in ipairs({"length", "aborted"}) do
                local terminal = assert(codec.finish(completed(stop, "partial", nil), 4).terminal)
                test.eq(terminal.outcome, stop == "length" and "failed" or "cancelled")
                test.is_nil(terminal.answer)
                test.is_false(assert(terminal.error).retryable)
            end
        end)
        test.it("bounds retained answers and keeps all text observations", function()
            local state = codec.new(false)
            feed(state, {type = "agent_start"}, 0)
            local text = string.rep("x", codec.MAX_ANSWER_BYTES + 1)
            local step = feed(state, {type = "message_update", assistantMessageEvent = {type = "text_delta", delta = text}}, 1)
            test.eq(#step.observations, 2)
            local msg = message("stop", text, nil)
            feed(state, {type = "message_end", message = msg}, 2)
            test.is_true(state.answer_truncated)
            test.is_nil(state.answer)
            feed(state, {type = "agent_end", messages = {msg}}, 3)
            test.is_nil(assert(codec.finish(state, 4).terminal).answer)
        end)
        test.it("reports failed tool results and preserves provider extensions", function()
            local state = codec.new(false)
            local result = feed(state, {type = "tool_execution_end", toolCallId = "call", toolName = "read",
                result = {content = {{type = "text", text = "missing file"}}}, isError = true}, 0)
            test.eq(object(result.observations[1].data).outcome, "failed")
            for _, kind in ipairs({"tool_execution_update", "compaction_start", "compaction_end", "queue_update", "session_info_changed", "thinking_level_changed", "new_event"}) do
                local step = feed(state, {type = kind}, 1)
                test.eq(step.observations[1].type, "extension")
            end
        end)
        test.it("rejects malformed persisted state through the binding boundary", function()
            local state = codec.new(false)
            for _, changes in ipairs({{started = "yes"}, {unexpected = true}, {answer = string.rep("x", codec.MAX_ANSWER_BYTES + 1)},
                {answer = "x", answer_truncated = true}, {session_id = {}}, {stop = "invalid"},
                {usage = {input_tokens = -1}}, {error = {code = "api_error", message = "x", retryable = "yes"}}, {terminal = {outcome = "invalid"}},
                {terminal = {outcome = "succeeded", answer = string.rep("x", codec.MAX_ANSWER_BYTES + 1)}}}) do
                local raw: Object = {}
                for name, value in pairs(object(state)) do raw[name] = value end
                for name, value in pairs(changes) do raw[name] = value end
                test.is_false(normalize.handle({index = 1, state = raw, eof = true}).ok)
            end
            local reply = normalize.handle({index = 0, envelope = {type = "agent_start"}})
            test.is_true(reply.ok, tostring(reply.error))
            test.is_true(normalize.handle({index = 1, state = reply.state, eof = true}).ok)
        end)
        test.it("emits one terminal and rejects terminal smuggling", function()
            local state = completed("stop", "answer", nil)
            local terminal = assert(codec.finish(state, 4).terminal)
            test.eq(terminal.outcome, "succeeded")
            test.is_nil(codec.finish(state, 5).terminal)
            local extra = feed(state, {type = "message_end", message = message("stop", "other", nil)}, 6)
            test.eq(extra.observations[1].type, "notice")
            test.eq(assert(state.terminal).answer, "answer")
            local invalid = codec.new(false)
            feed(invalid, {type = "agent_end", messages = {message("stop", "forged", nil)}}, 0)
            test.eq(assert(codec.finish(invalid, 1).terminal).outcome, "uncertain")
        end)
    end)
end
return test.run_cases(define_tests)

-- MIT. Provider-independent configuration delivery boundaries.
local configuration_types = require("configuration_types")
local test = require("test")
local hash = require("hash")
local json = require("json")
local toml = require("toml")
local configuration = require("configuration")
local bounds = require("bounds")
local placement_configuration = require("placement_configuration")
local placement_types = require("placement_types")
local described = require("described")
local claude = described.of("claude", require("claude"))
local codex = described.of("codex", require("codex"))
local grok = described.of("grok", require("grok"))
local agy = described.of("agy", require("agy"))
local hook_limits = require("hook_limits")
local PROVIDER = "fixture:provider"
local function file(content: string?): {[string]: unknown}
    local body = content or '{"model":"fixture"}\n'
    return {revision = "fixture.config@1", path = ".fixture-agent/provider.json", content = body, digest = assert(hash.sha256(body)), provider_ref = PROVIDER}
end
local function delivery(files: {unknown}?, arguments: {unknown}?): {[string]: unknown}
    return {arguments = arguments or {}, files = files or {}}
end
local function measured_digest(value: unknown, target: string): string
    local digest, digest_error = configuration.digest(nil, value, target)
    if not digest then error(tostring(digest_error or "configuration digest failed")) end
    return digest
end
local function refused(value: unknown, provider: string?)
    local result, err = configuration.decode_reply(value, provider)
    test.is_nil(result); test.is_true(err ~= nil)
end
local function gateway(action: string): configuration_types.GatewayInput
    return {endpoint = "127.0.0.1:4312", action_id = action, tools = {"thread_read"}, hooks = {"SessionStart"}, token_environment = "BEE_GATEWAY_TOKEN", hook_token_environment = "BEE_GATEWAY_HOOK_TOKEN"}
end
local function define_tests()
    test.describe("Driver configuration delivery boundary", function()
        test.it("decodes the host-selected renderer through the shared request boundary", function()
            local request, failure = configuration.decode_request({fixture = true, configure_renderer = "fixture"})
            test.is_nil(failure)
            test.eq(request and request.configure_renderer, "fixture")
            for _, invalid in ipairs({"", "contains space", string.rep("x", 257)}) do
                local rejected, reason = configuration.decode_request({fixture = true, configure_renderer = invalid})
                test.is_nil(rejected)
                test.eq(reason, "configuration request.configure_renderer is not an identifier")
            end
        end)
        test.it("fills admitted private JSON fields without modifying the recorded template", function()
            local selected: configuration_types.GatewayInput = {endpoint = "127.0.0.1:4312", action_id = "action-secret", tools = {"thread_read"}, hooks = {}, token_environment = "BEE_GATEWAY_TOKEN"}
            local output, output_error = configuration.decode_reply(agy.handle({
                fixture = false, gateway = selected, home_directory = "/private/agy-session",
            }), nil, selected)
            if not output then error(tostring(output_error)) end
            local template = output.files[1]
            local before = template.content
            test.eq(template.revision, "bee.agy-mcp@3")
            test.is_nil((before:find("BEE_GATEWAY_TOKEN", 1, true)))
            local secret = 'fixture-"quoted"-token'
            local content, content_error = placement_configuration.render(template, {BEE_GATEWAY_TOKEN = secret},
                {endpoint = selected.endpoint, tools = selected.tools, hooks = {}, destination = selected.token_environment})
            if not content then error(tostring(content_error)) end
            local actual = json.decode(content)
            test.eq(actual.mcpServers.bee.headers.Authorization, "Bearer " .. secret)
            test.eq(template.content, before)
            test.is_nil((before:find(secret, 1, true)))
            test.is_nil(placement_configuration.render(template, {}, {endpoint = selected.endpoint, tools = selected.tools, hooks = {}, destination = selected.token_environment}))
            test.is_nil(placement_configuration.render(template, {BEE_GATEWAY_TOKEN = secret}, nil))
            test.is_nil(placement_configuration.render(template, {BEE_GATEWAY_TOKEN = secret}, {endpoint = selected.endpoint, tools = selected.tools, hooks = {}, destination = "OTHER_TOKEN"}))
        end)
        test.it("rejects secret fields outside the admitted credential selection", function()
            local item = file('{"auth":""}')
            item.secret_fields = {{path = {"auth"}, environment = "UNSELECTED_SECRET", prefix = "Bearer "}}
            item.provider_ref = configuration.GATEWAY_PROVIDER_REF
            test.is_nil(configuration.decode_reply({ok = true, delivery = delivery({item})}, nil, gateway("action-a")))
            item.provider_ref = PROVIDER
            test.is_nil(configuration.decode_reply({ok = true, delivery = delivery({item})}, PROVIDER))
            item.secret_fields = {{path = {}, environment = "BEE_GATEWAY_TOKEN", prefix = "Bearer "}}
            test.is_nil(configuration.decode_file(item))
            item.secret_fields = {{path = {"auth"}, environment = "BEE_GATEWAY_TOKEN", prefix = "Bearer "}, {path = {"auth"}, environment = "BEE_GATEWAY_TOKEN", prefix = "Bearer "}}
            test.is_nil(configuration.decode_file(item))
        end)
        test.it("keeps the Git writable roots declaration private to native placement's stored delivery", function()
            local declared = {when_argv = {{"--sandbox"}}, argv_each = {"--add-dir", "{root}"}}
            local private: {[string]: unknown} = {arguments = {}, files = {}, git_writable_roots = declared}
            test.is_nil(configuration.decode_reply({ok = true, delivery = private}))
            local stored, stored_error = configuration.decode_stored_delivery(private)
            if not stored then error(tostring(stored_error)) end
            test.eq(assert(assert(stored.git_writable_roots).argv_each)[1], "--add-dir")
            private.git_writable_roots = "codex_workspace_write"
            local invalid, invalid_error = configuration.decode_stored_delivery(private)
            test.is_nil(invalid)
            test.eq(invalid_error, "delivery.git_writable_roots: writable_roots must be an object")
        end)
        test.it("refuses nonempty secret targets and oversized materialized content without exposing values", function()
            local item = file('{"auth":"existing"}')
            item.provider_ref = configuration.GATEWAY_PROVIDER_REF
            item.secret_fields = {{path = {"auth"}, environment = "BEE_GATEWAY_TOKEN", prefix = "Bearer "}}
            local decoded, decode_error = configuration.decode_file(item)
            if not decoded then error(tostring(decode_error)) end
            local selected: placement_types.Gateway = {endpoint = "127.0.0.1:4312", tools = {"thread_read"}, hooks = {}, destination = "BEE_GATEWAY_TOKEN"}
            local content, err = placement_configuration.render(decoded, {BEE_GATEWAY_TOKEN = "PRIVATE_FIXTURE_TOKEN"}, selected)
            test.is_nil(content); test.eq(err, "configuration secret target must be an empty string")
            item.content = '{"auth":""}'; item.digest = assert(hash.sha256(item.content))
            decoded, decode_error = configuration.decode_file(item)
            if not decoded then error(tostring(decode_error)) end
            content, err = placement_configuration.render(decoded, {BEE_GATEWAY_TOKEN = string.rep("x", 8192)}, selected)
            test.is_nil(content); test.eq(err, "materialized configuration exceeds its encoding bound")
        end)
        test.it("decodes and structurally composes a bounded TOML subtree", function()
            local body = '[mcp_servers.bee]\nurl = "http://127.0.0.1:4312/mcp/action"\nenabled = true\n'
            local item: {[string]: unknown} = {
                revision = "fixture.toml@1", path = ".grok/config.toml", content = body,
                digest = assert(hash.sha256(body)), provider_ref = configuration.GATEWAY_PROVIDER_REF,
                composition = {kind = "toml_insert", base_path = ".grok/.bee-global-config.toml", path = {"mcp_servers", "bee"}},
            }
            local decoded, decode_error = configuration.decode_file(item)
            if not decoded then error(tostring(decode_error)) end
            test.eq(decoded.composition and decoded.composition.base_path, ".grok/.bee-global-config.toml")
            local base = '[ui]\ntheme = "dark"\n[mcp_servers.existing]\nurl = "https://example.test/mcp"\n'
            local rendered, render_error = placement_configuration.render(decoded, {}, nil, base)
            if not rendered then error(tostring(render_error)) end
            test.is_true(rendered:find("theme%s*=%s*['\"]dark['\"]") ~= nil)
            test.is_true(rendered:find('[mcp_servers.existing]', 1, true) ~= nil)
            test.is_true(rendered:find('[mcp_servers.bee]', 1, true) ~= nil)
            local inline, inline_error = placement_configuration.render(decoded, {}, nil,
                'mcp_servers = { existing = { url = "https://example.test/mcp" } }\n')
            if not inline then error(tostring(inline_error)) end
            test.is_true(inline:find("https://example.test/mcp", 1, true) ~= nil)
            test.is_true(inline:find('[mcp_servers.bee]', 1, true) ~= nil)
            local collision = placement_configuration.render(decoded, {}, nil,
                '[mcp_servers.bee]\nurl = "https://user.example/mcp"\n')
            test.is_nil(collision)
            test.is_nil(placement_configuration.render(decoded, {}, nil, "[broken"))
            test.is_nil(placement_configuration.render(decoded, {}, nil, string.rep("x", 131073)))
            test.is_nil(placement_configuration.render(decoded, {}, nil))
        end)
        test.it("rejects malformed configuration composition metadata", function()
            local body = '[mcp_servers.bee]\nurl = "http://127.0.0.1/mcp"\n'
            local function composed(value: unknown): {[string]: unknown}
                return {revision = "fixture.toml@1", path = ".grok/config.toml", content = body,
                    digest = assert(hash.sha256(body)), provider_ref = configuration.GATEWAY_PROVIDER_REF,
                    composition = value}
            end
            for _, invalid in ipairs({
                true,
                {kind = "json_merge", base_path = ".grok/base.toml", path = {"mcp_servers", "bee"}},
                {kind = "toml_insert", base_path = ".grok/config.toml", path = {"mcp_servers", "bee"}},
                {kind = "toml_insert", base_path = "../config.toml", path = {"mcp_servers", "bee"}},
                {kind = "toml_insert", base_path = ".grok/base.toml", path = {}},
                {kind = "toml_insert", base_path = ".grok/base.toml", path = {[2] = "bee"}},
                {kind = "toml_insert", base_path = ".grok/base.toml", path = {"mcp_servers", true}},
                {kind = "toml_insert", base_path = ".grok/base.toml", path = {"mcp_servers"}, extra = true},
            }) do
                test.is_nil(configuration.decode_file(composed(invalid)))
            end
        end)

        test.it("renders Agy lifecycle and permission command hooks with quoted host inputs", function()
            local selected: configuration_types.GatewayInput = {endpoint = "127.0.0.1:4312", action_id = "action-a", tools = {},
                hooks = {"PreToolUse", "PostToolUse", "Stop", "PermissionRequest"}, token_environment = "MCP_TOKEN", hook_token_environment = "HOOK_TOKEN",
                hook_command = "/private/Bee's bin/bee"}
            local reply = agy.handle({fixture = false, gateway = selected, home_directory = "/private/agy-session"})
            local output, err = configuration.decode_reply(reply, nil, selected)
            if not output then error(tostring(err)) end
            test.eq(#output.files, 1)
            test.eq(#output.arguments, 0)
            test.eq(output.files[1].path, ".gemini/config/hooks.json")
            local raw, decode_error = json.decode(output.files[1].content)
            if decode_error then error(tostring(decode_error)) end
            local doc = raw
            test.eq(doc.bee.PreToolUse[1].matcher, "")
            test.eq(doc.bee.PreToolUse[1].hooks[1].type, "command")
            test.eq(doc.bee.PostToolUse[1].hooks[1].type, "command")
            test.eq(doc.bee.Stop[1].type, "command")
            test.is_nil(doc.bee.Stop[1].hooks)
            test.is_true(doc.bee.Stop[1].command:find("hook-post 127.0.0.1:4312 action-a HOOK_TOKEN agy:Stop", 1, true) ~= nil)
            test.eq(doc.bee.PreToolUse[2].hooks[1].timeout, hook_limits.PERMISSION_SECONDS)
            test.is_true(doc.bee.PreToolUse[2].hooks[1].command:find("HOOK_TOKEN agy:PermissionRequest", 1, true) ~= nil)
            test.is_true(doc.bee.Stop[1].command:find("MCP_TOKEN", 1, true) == nil)
            local original = measured_digest({fixture = false, gateway = selected}, "bee.drivers.agy.binding:configure")
            selected.hook_command = "/other/bee"
            test.neq(original, measured_digest({fixture = false, gateway = selected}, "bee.drivers.agy.binding:configure"))
            selected.hook_command = nil
            test.eq(agy.handle({fixture = false, gateway = selected}).ok, false)
            selected.hook_command = "/bee"
            selected.hooks = {"SessionStart"}
            test.eq(agy.handle({fixture = false, gateway = selected, home_directory = "/private/agy-session"}).ok, true)
            selected.hooks = {"SessionEnd"}
            test.eq(agy.handle({fixture = false, gateway = selected}).ok, false)
            for _, path in ipairs({"bee", "", "/bad\npath"}) do
                selected.hook_command = path
                test.is_nil(configuration.decode_request({fixture = false, gateway = selected}))
            end
        end)
        test.it("declares the Agy status line in the settings file it authors, beside the model provider", function()
            local selected: configuration_types.GatewayInput = {endpoint = "127.0.0.1:4312", action_id = "action-a", tools = {},
                hooks = {"Stop", "Status"}, token_environment = "MCP_TOKEN", hook_token_environment = "HOOK_TOKEN", hook_command = "/private/bee"}
            local function files(values: {[string]: unknown}): ({[string]: string}, {[string]: unknown})
                local delivery, err = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure",
                    {fixture = false, gateway = selected, home_directory = "/private/agy-session", option_values = values, context = "window"})
                if not delivery then error(tostring(err)) end
                local found: {[string]: string} = {}
                for _, file in ipairs(delivery.files) do found[file.path] = file.content end
                return found, assert(json.decode(assert(found[".gemini/antigravity-cli/settings.json"]))) :: {[string]: unknown}
            end
            local found, settings = files({})
            test.eq(found[".gemini/antigravity-cli/settings.json"],
                '{"statusLine":{"command":"/private/bee hook-post 127.0.0.1:4312 action-a HOOK_TOKEN agy:Status","stack_with_default":true,"type":"command"}}\n')
            test.is_nil(assert(found[".gemini/config/hooks.json"]):find("Status", 1, true), "Agy has no status hook")
            local _, composed = files({model_provider = "gemini"})
            test.eq(composed.modelProvider, "gemini")
            test.not_nil(composed.statusLine)
        end)
        test.it("keeps profile instructions separate from turn prompts and measures changes", function()
            local text = 'Review carefully.\nKeep "quoted" text and `literal` $(words).'
            local input = {fixture = false, instructions = text}
            local decoded, err = configuration.decode_request(input)
            if not decoded then error(tostring(err)) end
            test.eq(decoded.instructions, text)
            local original = assert(configuration.digest(nil, input, "fixture:configure"))
            input.instructions = "Different persistent guidance"
            test.neq(original, assert(configuration.digest(nil, input, "fixture:configure")))
            test.is_nil(configuration.decode_request({fixture = false, prompt = "not profile guidance"}))
            for _, invalid in ipairs({"", string.rep("x", 4097), "bad\0text", "bad\27text"}) do
                test.is_nil(configuration.decode_request({fixture = false, instructions = invalid}))
            end
            local claude_reply = claude.handle({fixture = false, instructions = text, home_directory = "/private/claude"})
            local claude_delivery, claude_error = configuration.decode_reply(claude_reply, nil, nil, text)
            if not claude_delivery then error(tostring(claude_error)) end
            test.eq(claude_delivery.arguments[#claude_delivery.arguments - 1], "--append-system-prompt-file")
            test.eq(claude_delivery.arguments[#claude_delivery.arguments], "/private/claude/.bee/system-prompt-append.txt")
            test.eq(claude_delivery.files[1].content, text)
            local grok_delivery, grok_error = configuration.decode_reply(grok.handle({fixture = false, instructions = text, home_directory = "/private/grok"}), nil, nil, text)
            if not grok_delivery then error(tostring(grok_error)) end
            test.eq(#grok_delivery.arguments, 0)
            test.eq(grok_delivery.files[1].path, ".grok/rules/bee.md")
            test.eq(grok_delivery.files[1].content, text)
            local agy_reply = agy.handle({fixture = false, instructions = text, home_directory = "/private/agy-session"})
            local agy_delivery, agy_error = configuration.decode_reply(agy_reply, nil, nil, text)
            if not agy_delivery then error(tostring(agy_error)) end
            test.eq(#agy_delivery.arguments, 0)
            test.eq(agy_delivery.files[1].path, ".agents/AGENTS.md")
            test.eq(agy_delivery.files[1].content, text)
            test.is_nil(configuration.decode_reply(agy_reply, nil))
            test.is_nil(configuration.decode_reply(agy_reply, nil, nil, "different instructions"))
        end)
        test.it("projects additive Codex instructions into private config and retains host guidance", function()
            local data = {schema_revision = "bee.codex-provider@1", name = "openai", authentication = "chatgpt"}
            local provider = {kind = "registry.entry", meta = {type = "bee.codex_provider"}, data = data}
            local request = {fixture = false, home_directory = "/private/codex", provider_ref = PROVIDER, provider = provider, instructions = "Review carefully.\nKeep boundaries."}
            local result, err = configuration.decode_reply(codex.handle(request), PROVIDER, nil, request.instructions)
            if not result then error(tostring(err)) end
            test.eq(result.files[#result.files].content, request.instructions)
            test.eq(#result.arguments, 0)
            local projected = assert(bounds.object(toml.decode(result.files[1].content)))
            test.eq(projected.developer_instructions, request.instructions)
            local conflicting = {kind = "registry.entry", meta = {type = "bee.codex_provider"}, data = {schema_revision = "bee.codex-provider@1", name = "openai", authentication = "chatgpt", developer_instructions = "Other guidance"}}
            local combined = assert(configuration.decode_reply(codex.handle({fixture = false, home_directory = "/private/codex", provider_ref = PROVIDER, provider = conflicting, instructions = "Profile guidance"}), PROVIDER, nil, "Profile guidance"))
            test.eq(assert(bounds.object(toml.decode(combined.files[1].content))).developer_instructions, "Other guidance\n\nProfile guidance")
            local private = assert(configuration.decode_reply(codex.handle({fixture = false, home_directory = "/private/codex", instructions = request.instructions}), nil, nil, request.instructions))
            test.eq(private.files[1].path, ".codex/config.toml")
            local materialized = assert(placement_configuration.render(private.files[1], {}, nil, 'model = "kept"\ndeveloper_instructions = "Host guidance"\n[profiles.custom]\nmodel = "custom"\n'))
            local parsed = assert(bounds.object(toml.decode(materialized)))
            test.eq(parsed.developer_instructions, "Host guidance\n\n" .. request.instructions)
            test.eq(parsed.model, "kept")
            test.is_true(materialized:find("custom", 1, true) ~= nil)
            test.is_nil(configuration.decode_reply(codex.handle({fixture = false, home_directory = "/private/codex", instructions = request.instructions}), nil, nil, "Wrong prompt"))
            test.is_nil(placement_configuration.render(private.files[1], {}, nil, "developer_instructions = 4\n"))
        end)
        test.it("copies only the admitted Codex baseline when a private login has no prompt", function()
            local reply = codex.handle({fixture = false, private_home = true, home_directory = "/private/codex"})
            local result = assert(configuration.decode_reply(reply, nil, nil, nil, true))
            test.eq(#result.files, 1)
            test.eq(result.files[1].path, ".codex/config.toml")
            test.eq(assert(result.files[1].composition).base_path, ".codex/.bee-user-config.toml")
            local original = 'model = "kept"\n[profiles.custom]\nmodel = "custom"\n'
            test.eq(placement_configuration.render(result.files[1], {}, nil, original), original)
            test.is_nil(configuration.decode_reply(reply, nil, nil, nil, false))
        end)
        test.it("accepts measured files and a bounded empty argv literal", function()
            local result, err = configuration.decode_reply({ok = true, delivery = delivery({file(nil)}, {"--setting-sources", ""})}, PROVIDER)
            if not result then error(tostring(err)) end
            test.eq(result.files[1].path, ".fixture-agent/provider.json")
            test.eq(result.arguments[2], "")
            local absent, absent_error = configuration.decode_reply({ok = true, delivery = delivery()}, nil)
            if not absent then error(tostring(absent_error)) end
            test.eq(#absent.files, 0); test.eq(#absent.arguments, 0)
            local gateway_file = file(nil)
            gateway_file.provider_ref = configuration.GATEWAY_PROVIDER_REF
            local gateway_delivery, gateway_error = configuration.decode_reply({ok = true, delivery = delivery({gateway_file})}, nil, gateway("action-a"))
            if not gateway_delivery then error(tostring(gateway_error)) end
            test.eq(gateway_delivery.files[1].provider_ref, configuration.GATEWAY_PROVIDER_REF)
        end)
        test.it("rejects contradictory, unsafe, duplicate, and oversized deliveries", function()
            refused({ok = true, delivery = delivery()}, PROVIDER)
            refused({ok = true, delivery = delivery({file(nil)}), extra = true}, PROVIDER)
            refused({ok = false, error = "refused", delivery = delivery()}, PROVIDER)
            refused({ok = true, delivery = delivery({file(nil)}), error = "ignored"}, PROVIDER)
            refused({ok = true, delivery = delivery({file(nil), file(nil)})}, PROVIDER)
            refused({ok = true, delivery = delivery({}, {true})}, nil)
            refused({ok = true, delivery = delivery({}, {"a\0b"})}, nil)
            refused({ok = true, delivery = delivery({}, {string.rep("x", configuration.MAX_DELIVERY_ARGUMENT_BYTES + 1)})}, nil)
            local sparse_arguments: {[number]: unknown} = {[2] = "late"}
            refused({ok = true, delivery = delivery({}, sparse_arguments)}, nil)
            local mapped_files: {[string]: unknown} = {wrong = file(nil)}
            refused({ok = true, delivery = delivery(mapped_files)}, PROVIDER)
            refused({ok = true, delivery = delivery({file(nil)})}, nil)
            local bad = file(nil); bad.path = "../escape"
            refused({ok = true, delivery = delivery({bad})}, PROVIDER)
            local changed = file(nil); changed.content = "changed"
            refused({ok = true, delivery = delivery({changed})}, PROVIDER)
        end)
        test.it("decodes host-only gateway names and fingerprints them without the home", function()
            local request = {fixture = false, gateway = gateway("action-a"), home_directory = "/private/home"}
            local decoded, decode_error = configuration.decode_request(request)
            if not decoded then error(tostring(decode_error)) end
            test.eq(decoded.gateway and decoded.gateway.token_environment, "BEE_GATEWAY_TOKEN")
            local first = assert(configuration.digest(nil, request, "fixture:configure"))
            request.home_directory = "/other/home"
            test.eq(first, assert(configuration.digest(nil, request, "fixture:configure")))
            request.gateway.action_id = "action-b"
            test.neq(first, assert(configuration.digest(nil, request, "fixture:configure")))
            local selected_gateway = gateway("action-c")
            selected_gateway.endpoint = "example.test:1"
            selected_gateway.token_environment = "TOKEN"
            test.not_nil(configuration.decode_request({fixture = false, gateway = selected_gateway}))
            for _, value in ipairs({
                {fixture = false, provider_ref = PROVIDER}, {fixture = false, provider = {}}, {fixture = "false"},
                {fixture = false, gateway_section = "x"}, {fixture = false, gateway = gateway("a"), home_directory = "relative"},
                {fixture = false, gateway = {endpoint = "example.test:1", action_id = "a", tools = {"x"}, hooks = {}, token_environment = "token"}},
            }) do test.is_nil(configuration.decode_request(value)) end
        end)
        test.it("decodes instruction_builder and measures its selection in configuration digest", function()
            local valid_builder = {func_id = "bee.tests.driver.binding:fixture_builder_ok", args = {tag = "unit", count = 1}}
            local request = {fixture = false, instruction_builder = valid_builder}
            local decoded, err = configuration.decode_request(request)
            if not decoded then error(tostring(err)) end
            test.is_true(decoded.instruction_builder ~= nil)
            test.eq(decoded.instruction_builder and decoded.instruction_builder.func_id, "bee.tests.driver.binding:fixture_builder_ok")
            test.eq(decoded.instruction_builder and decoded.instruction_builder.args.tag, "unit")

            -- Digest measurement
            local digest1 = measured_digest(request, "bee.drivers.claude.binding:configure")
            -- Key ordering in args should produce the same canonical digest
            local reordered = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_ok", args = {count = 1, tag = "unit"}}}
            local digest_reordered = measured_digest(reordered, "bee.drivers.claude.binding:configure")
            test.eq(digest1, digest_reordered)

            -- Changing func_id changes digest
            local diff_func = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_bad_output", args = {tag = "unit", count = 1}}}
            test.neq(digest1, measured_digest(diff_func, "bee.drivers.claude.binding:configure"))

            -- Changing args changes digest
            local diff_args = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_ok", args = {tag = "different", count = 1}}}
            test.neq(digest1, measured_digest(diff_args, "bee.drivers.claude.binding:configure"))

            -- Malformed args / builder validation
            for _, invalid in ipairs({
                "not_an_object",
                {args = {}}, -- missing func_id
                {func_id = "", args = {}}, -- empty func_id
                {func_id = "bad\0func", args = {}}, -- non-identifier func_id
                {func_id = "bee.driver:builder"}, -- missing args
                {func_id = "bee.driver:builder", args = "not_an_object"}, -- non-object args
                {func_id = "bee.driver:builder", args = {large = string.rep("x", 4097)}}, -- oversized args
                {func_id = "bee.driver:builder", args = {}, extra_field = "invalid"}, -- unexpected fields
            }) do
                test.is_nil(configuration.decode_request({fixture = false, instruction_builder = invalid}))
            end
        end)
        test.it("reports Claude's session start through the host hook command, since Claude runs only command hooks there", function()
            local selected = {endpoint = "127.0.0.1:4100", action_id = "action-claude", tools = {"thread_read"}, hooks = {"SessionStart", "UserPromptSubmit", "Stop"},
                token_environment = "BEE_GATEWAY_TOKEN", hook_token_environment = "BEE_GATEWAY_HOOK_TOKEN", hook_command = "/opt/bee/bee"}
            local delivered, err = configuration.call("bee.drivers.claude.binding:binding", "bee.drivers.claude.binding:configure", {fixture = false, gateway = selected})
            if not delivered then error(tostring(err)) end
            test.eq(delivered.arguments[4], "--settings")
            local settings = assert(bounds.object(json.decode(delivered.arguments[5])))
            local events = assert(bounds.object(settings.hooks))
            local function handler(event: string): {[string]: unknown}
                local groups = assert(bounds.array(events[event]))
                return assert(bounds.object(assert(bounds.array(assert(bounds.object(groups[1])).hooks))[1]))
            end
            local start = handler("SessionStart")
            test.eq(start.type, "command")
            test.eq(start.command, "/opt/bee/bee hook-post 127.0.0.1:4100 action-claude BEE_GATEWAY_HOOK_TOKEN SessionStart")
            test.eq(handler("UserPromptSubmit").type, "http")
            test.eq(handler("Stop").type, "http")
            selected.hook_command = nil
            local refused = configuration.call("bee.drivers.claude.binding:binding", "bee.drivers.claude.binding:configure", {fixture = false, gateway = selected})
            test.is_nil(refused)
        end)
        test.it("loads only Bee MCP even when no tools are selected", function()
            local ordinary, err = configuration.call("bee.drivers.claude.binding:binding", "bee.drivers.claude.binding:configure", {fixture = false})
            if not ordinary then error(tostring(err)) end
            test.eq(ordinary.arguments[1], "--strict-mcp-config")
            test.eq(ordinary.arguments[2], "--mcp-config")
            test.eq(ordinary.arguments[3], '{"mcpServers":{}}')
            test.eq(#ordinary.files, 0)
        end)
        test.it("accepts an empty memory result without adding or replacing guidance", function()
            local builder = {func_id = "bee.tests.driver.binding:fixture_builder_empty", args = {}}
            local empty, empty_error = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", {fixture = false, instruction_builder = builder})
            if not empty then error(tostring(empty_error)) end
            test.eq(#empty.files, 0)
            test.eq(#empty.arguments, 0)
            local retained, retained_error = configuration.call("bee.drivers.claude.binding:binding", "bee.drivers.claude.binding:configure", {
                fixture = false, home_directory = "/private/claude", instructions = "Persistent guidance.", instruction_builder = builder,
            })
            if not retained then error(tostring(retained_error)) end
            test.eq(retained.arguments[#retained.arguments - 1], "--append-system-prompt-file")
            test.eq(retained.arguments[#retained.arguments], "/private/claude/.bee/system-prompt-append.txt")
            test.eq(retained.files[1].content, "Persistent guidance.")
        end)
        test.it("evaluates builder in configuration.call, appends with blank line, and enforces bounds", function()
            local static_text = "Static profile guidance."
            local builder_target = "bee.tests.driver.binding:fixture_builder_ok"
            local request = {
                fixture = false,
                home_directory = "/private/agy-session",
                instructions = static_text,
                instruction_builder = {func_id = builder_target, args = {tag = "custom_test"}},
            }

            -- Static + Dynamic append for Claude
            local claude_delivery, claude_err = configuration.call("bee.drivers.claude.binding:binding", "bee.drivers.claude.binding:configure", request)
            if not claude_delivery then error(tostring(claude_err)) end
            local expected_combined = "Static profile guidance.\n\nDynamic memory rules from custom_test"
            test.eq(claude_delivery.arguments[#claude_delivery.arguments - 1], "--append-system-prompt-file")
            test.eq(claude_delivery.arguments[#claude_delivery.arguments], "/private/agy-session/.bee/system-prompt-append.txt")
            test.eq(claude_delivery.files[1].content, expected_combined)

            -- Static + Dynamic append for Agy
            local agy_delivery, agy_err = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", request)
            if not agy_delivery then error(tostring(agy_err)) end
            test.eq(#agy_delivery.arguments, 0)
            test.eq(agy_delivery.files[1].path, ".agents/AGENTS.md")
            test.eq(agy_delivery.files[1].content, expected_combined)

            -- Dynamic only (no static instructions)
            local dynamic_only_request = {
                fixture = false,
                home_directory = "/private/agy-session",
                instruction_builder = {func_id = builder_target, args = {tag = "standalone"}},
            }
            local dyn_delivery, dyn_err = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", dynamic_only_request)
            if not dyn_delivery then error(tostring(dyn_err)) end
            test.eq(dyn_delivery.files[1].content, "Dynamic memory rules from standalone")

            -- Malformed output: non-string
            local bad_output_req = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_bad_output", args = {}}}
            local res1, err1 = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", bad_output_req)
            test.is_nil(res1)
            test.is_true(err1 ~= nil and tostring(err1):find("output must be a plain string", 1, true) ~= nil)

            -- Malformed output: control bytes
            local control_req = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_control_chars", args = {}}}
            local res2, err2 = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", control_req)
            test.is_nil(res2)
            test.is_true(err2 ~= nil and tostring(err2):find("unsupported control bytes", 1, true) ~= nil)

            -- Malformed output: oversized builder output
            local oversized_req = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_oversized", args = {}}}
            local res3, err3 = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", oversized_req)
            test.is_nil(res3)
            test.is_true(err3 ~= nil and tostring(err3):find("up to 4096 bytes", 1, true) ~= nil)

            -- Malformed output: combined oversized (static + dynamic > 4096 bytes)
            local large_static = string.rep("A", 3000)
            local combined_oversized_req = {
                fixture = false,
                instructions = large_static,
                instruction_builder = {func_id = builder_target, args = {tag = string.rep("B", 1500)}},
            }
            local res4, err4 = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", combined_oversized_req)
            test.is_nil(res4)
            test.is_true(err4 ~= nil and tostring(err4):find("combined instructions must be nonempty text up to 4096 bytes", 1, true) ~= nil)

            -- Builder runtime error
            local error_req = {fixture = false, instruction_builder = {func_id = "bee.tests.driver.binding:fixture_builder_error", args = {}}}
            local res5, err5 = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", error_req)
            test.is_nil(res5)
            test.is_true(err5 ~= nil and tostring(err5):find("intentional builder failure", 1, true) ~= nil)

            -- Nonexistent builder
            local missing_req = {fixture = false, instruction_builder = {func_id = "bee.driver:nonexistent_builder_target", args = {}}}
            local res6, err6 = configuration.call("bee.drivers.agy.binding:binding", "bee.drivers.agy.binding:configure", missing_req)
            test.is_nil(res6)
            test.is_true(err6 ~= nil)
        end)
    end)
end
return test.run_cases(define_tests)

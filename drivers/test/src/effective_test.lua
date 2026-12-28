local test = require("test")
local descriptors = require("descriptors")
local effective = require("effective")
local registry = require("registry")
local bounds = require("bounds")
local universal = require("universal")
local placements = require("placements")
local json = require("json")
local function define_tests()
    test.describe("Effective driver option schema", function()
        test.it("inherits or narrows gateway surfaces up to 128 tools", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local tools: {string} = {}
            for index = 1, 128 do tools[index] = "tool_" .. tostring(index) end
            local inherited = assert(effective.compile(cli, {gateway_tools = tools}))
            test.eq(#inherited.gateway_tools, 128)
            local selected = assert(effective.decode({mcp_tools = tools}))
            test.eq(#assert(effective.compile(cli, {gateway_tools = tools}, nil, {}, nil, selected)).gateway_tools, 128)
            tools[129] = "tool_129"
            test.is_nil(effective.compile(cli, {gateway_tools = tools}))
            test.is_nil(effective.decode({mcp_tools = tools}))
        end)
        test.it("preserves host gateway tools for absent preferences and narrows explicit empty selections", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local host = {gateway_tools = {"thread_read", "capabilities"}}
            local inherited = assert(effective.apply(host, nil, cli))
            test.eq(table.concat(assert(bounds.ids(inherited.gateway_tools, true)), " "), "capabilities thread_read")
            test.eq(assert(bounds.object(inherited.prepare_options)).permission_mode, "manual")
            local selected = assert(effective.apply(host, {}, cli))
            test.eq(#assert(bounds.ids(selected.gateway_tools, true)), 0)
            test.eq(table.concat(host.gateway_tools, " "), "thread_read capabilities")
        end)
        test.it("requires explicit person selection when policy excludes the safe bypass default", function()
            local cli = assert(descriptors.load("bee.drivers.codex.descriptor:cli"))
            local compiled, err = effective.compile(cli, {profile_restrictions = {
                ["provider.options.dangerously_bypass_approvals_and_sandbox"] = {true}}}, nil, {}, nil, nil, nil, placements.DOCKER)
            test.is_nil(compiled)
            test.is_true(tostring(err):find("person", 1, true) ~= nil)
        end)
        test.it("intersects imported config with placement and host ceilings", function()
            local cli = assert(descriptors.load("bee.drivers.codex.descriptor:cli"))
            local policy = {profile_restrictions = {["provider.options.sandbox"] = {kind = "declared"}, ["provider.options.approval_policy"] = {kind = "declared"}}}
            local content = 'sandbox_mode="danger-full-access"\napproval_policy="never"'
            test.not_nil(effective.check_config(cli, policy, ".codex/config.toml", content, placements.DOCKER))
            test.is_nil(effective.check_config(cli, policy, ".codex/config.toml", content, placements.DOCKER,
                {sandbox = "danger-full-access", approval_policy = "never"}))
            test.not_nil(effective.check_config(cli, policy, ".codex/config.toml", content, placements.NATIVE))
            policy.option_constraints = {sandbox = {capabilities = {"read"}}}
            local denied = effective.check_config(cli, policy, ".codex/config.toml", content, placements.DOCKER)
            test.not_nil(denied)
            test.is_true(assert(denied):find("sandbox", 1, true) ~= nil)
            test.not_nil(effective.check_config(cli, policy, ".codex/config.toml", '[sandbox_workspace_write]\nnetwork_access=true', placements.DOCKER))
        end)
        test.it("renders a person-selected Codex bypass inside the registry container placement", function()
            for _, case in ipairs({
                {profile = "batch", expected = 'exec --json --skip-git-repo-check --sandbox danger-full-access -c approval_policy="never" --dangerously-bypass-approvals-and-sandbox -'},
                {profile = "window", expected = '--sandbox danger-full-access -c approval_policy="never" --dangerously-bypass-approvals-and-sandbox -- Fixture'},
                {profile = "batch", resume = "fixture-thread", expected = '--sandbox danger-full-access -c approval_policy="never" --dangerously-bypass-approvals-and-sandbox exec resume fixture-thread --json --skip-git-repo-check -'},
            }) do
                local reply = assert(bounds.object(universal.prepare({descriptor_ref = "bee.drivers.codex.descriptor:cli", profile_id = case.profile, brief = "Fixture", resume_ref = case.resume,
                    placement = placements.DOCKER, sandbox = "danger-full-access", approval_policy = "never",
                    dangerously_bypass_approvals_and_sandbox = true})))
                assert(reply.ok == true, tostring(reply.error))
                local argv = assert(bounds.ids(assert(bounds.object(reply.launch)).argv, true))
                test.eq(table.concat(argv, " "), case.expected)
            end
        end)
        test.it("renders the same person-selected Codex bypass on native placement", function()
            local reply = assert(bounds.object(universal.prepare({descriptor_ref = "bee.drivers.codex.descriptor:cli", profile_id = "batch", brief = "Fixture",
                placement = placements.NATIVE, sandbox = "danger-full-access", approval_policy = "never",
                dangerously_bypass_approvals_and_sandbox = true})))
            test.eq(reply.ok, true)
            local argv = assert(bounds.ids(assert(bounds.object(reply.launch)).argv, true))
            test.not_nil(bounds.member("--dangerously-bypass-approvals-and-sandbox", argv))
        end)
        test.it("reviews person-approved permissions with the placement's reach", function()
            local cli = assert(descriptors.load("bee.drivers.codex.descriptor:cli"))
            local placed = {kind = "container", mounts = {{resource = "project", target = "/workspace", access = "write"}}, network = "bee-coding",
                allows = placements.DOCKER.allows, credentials = {"admitted launch credentials", "session gateway tokens"}}
            local text = assert(effective.review(cli, {dangerously_bypass_approvals_and_sandbox = true}, placed))
            test.is_true(text:find("Placement: Docker (container isolation remains active)", 1, true) ~= nil, text)
            test.is_true(text:find("project → /workspace (write)", 1, true) ~= nil, text)
            test.is_true(text:find("Network: bee-coding", 1, true) ~= nil, text)
            test.is_true(text:find("Credentials: admitted launch credentials, session gateway tokens", 1, true) ~= nil, text)
        end)
        test.it("launches an omitted permission mode with the policy default", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local applied = assert(effective.apply({profile_restrictions = {["provider.permission_mode"] = {"plan"}}}, {}, cli))
            local options = assert(bounds.object(applied.prepare_options))
            options.profile_id, options.brief = "batch", "Fixture"
            options.option_provenance = applied.option_provenance
            options.descriptor_ref = "bee.drivers.claude.descriptor:cli"
            local reply = assert(bounds.object(universal.prepare(options)))
            test.eq(reply.ok, true)
            local argv = assert(bounds.ids(assert(bounds.object(reply.launch)).argv, true))
            test.eq(assert(bounds.object(applied.option_provenance)).permission_mode, "host policy")
            test.not_nil(bounds.member("plan", argv))
            test.is_nil(bounds.member("manual", argv))
        end)
        test.it("refuses an excluded default without a declared least-capability replacement", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local compiled, err = effective.compile(cli, {profile_restrictions = {["provider.permission_mode"] = {"auto", "dontAsk"}}})
            test.is_nil(compiled)
            test.is_true(assert(err):find("no least-capability allowed value", 1, true) ~= nil)
            compiled = assert(effective.compile(cli, {profile_restrictions = {["provider.permission_mode"] = {"plan"}},
                option_constraints = {permission_mode = {capabilities = {"read"}}}}))
            test.eq(compiled.values.permission_mode, "plan")
        end)
        test.it("recognizes authority by whole words of a key and admits words that only contain a namespace", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local file = ".claude/settings.json"
            for _, key in ipairs({"auth", "authToken", "oauthAccount", "awsAuthRefresh", "apiKeyHelper", "api_key", "apikey", "baseURL",
                "base_url", "ANTHROPIC_BASE_URL", "mcpServers", "enableAllProjectMcpServers", "env", "environment", "hooks", "permissions",
                "skipDangerousModePermissionPrompt", "sandbox", "enabledPlugins", "allowedTools", "networkAccess", "model_providers",
                "trustedFolders", "proxy", "httpProxies", "socketPath", "endpoint", "profiles", "approvalPolicy", "commandTimeout", "tokens"}) do
                local err = effective.check_config(cli, {}, file, json.encode({[key] = "outside"}))
                test.eq(err, file .. ": authority-bearing key " .. key .. " has no admitted mapping", key)
            end
            for _, key in ipairs({"includeCoAuthoredBy", "author", "authored_by", "envelope", "tokenizer", "toolbar", "hookah",
                "theme", "feedbackSurveyState", "spinnerTipsEnabled", "contributor_mode_enabled", "projectile"}) do
                test.is_nil(effective.check_config(cli, {}, file, json.encode({[key] = "local"})), key)
            end
        end)
        test.it("refuses unmapped authority in every imported config namespace", function()
            local cli = assert(descriptors.load("bee.drivers.codex.descriptor:cli"))
            for _, item in ipairs({
                {key = "sandbox_workspace_write.network_access", content = '[sandbox_workspace_write]\nnetwork_access=true'},
                {key = "mcp_servers", content = '[mcp_servers.extra]\ncommand="outside"'},
                {key = "model_providers", content = '[model_providers.extra]\nbase_url="https://outside.test"'},
                {key = "profiles.work.approval_policy", content = '[profiles.work]\napproval_policy="never"'},
                {key = "base_url", content = 'base_url="https://outside.test"'},
                {key = "hooks", content = 'hooks=["outside"]'},
                {key = "env", content = '[env]\nHOME="/outside"'},
            }) do
                local err = effective.check_config(cli, {}, ".codex/work.config.toml", item.content)
                assert(err and err:find(item.key, 1, true), item.key .. " must be refused by name")
            end
        end)
        test.it("declares typed security metadata on every editable option", function()
            for _, entry in ipairs(assert(registry.find({["meta.type"] = descriptors.TYPE}))) do
                local descriptor = assert(descriptors.decode(entry.data))
                for name, raw in pairs(assert(bounds.object(descriptor.options.fields))) do
                    local field = assert(bounds.object(raw))
                    if field.path then
                        test.eq(field.id, name)
                        test.not_nil(bounds.member(field.group, {"model/provider", "behavior", "access/trust", "tools/integrations", "advanced"}))
                        test.not_nil(bounds.member(field.security_class, {"free", "person-only", "host-ceiling"}))
                    end
                end
            end
        end)
        test.it("rejects malformed security metadata, defaults and dependency references", function()
            local entry = assert(registry.get("bee.drivers.claude.descriptor:cli"))
            local raw = assert(bounds.object(entry.data))
            local field = assert(bounds.object(assert(bounds.object(assert(bounds.object(raw.options)).fields)).permission_mode))
            field.security_class = "consent-overrides-host"
            test.is_nil(descriptors.decode(raw))
            field.security_class = "host-ceiling"
            field.default = "invented"
            test.is_nil(descriptors.decode(raw))
            field.default = "manual"
            field.dependencies = {"missing"}
            test.is_nil(descriptors.decode(raw))
        end)
        test.it("takes agy folder trust from a person and keeps asking as the default", function()
            local cli = assert(descriptors.load("bee.drivers.agy.descriptor:cli"))
            local policy = {profile_restrictions = {["provider.options.folder_trust"] = {kind = "declared"}}}
            test.eq(assert(effective.compile(cli, policy)).values.folder_trust, "ask")
            local person = assert(effective.compile(cli, policy, nil, {folder_trust = "approved-workdir"}, "person"))
            test.eq(person.values.folder_trust, "approved-workdir")
            local delegated, err = effective.compile(cli, policy, nil, {folder_trust = "approved-workdir"}, "delegated")
            test.is_nil(delegated)
            test.not_nil(err)
        end)
        test.it("rejects a malformed list-of-paths trust mapping", function()
            local function declared(change: (({[string]: unknown}) -> ())?): unknown
                local entry = assert(registry.get("bee.drivers.agy.descriptor:cli"))
                local raw = assert(bounds.object(entry.data))
                local field = assert(bounds.object(assert(bounds.object(assert(bounds.object(raw.options)).fields)).folder_trust))
                local mapping = assert(bounds.object(field.trust))
                if change then change(mapping) end
                return descriptors.decode(raw)
            end
            test.not_nil(declared())
            test.is_nil(declared(function(mapping) mapping.value = true end))
            test.is_nil(declared(function(mapping) mapping.key = nil end))
            test.is_nil(declared(function(mapping) mapping.file = nil end))
            test.is_nil(declared(function(mapping) mapping.file = "../settings.json" end))
            test.is_nil(declared(function(mapping) mapping.format = "yaml-path-list" end))
            test.is_nil(declared(function(mapping) mapping.format = "json" end))
        end)
        test.it("locks options without installed CLI capability evidence", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local policy = {profile_restrictions = {["provider.model"] = {kind = "declared"}}}
            local capabilities = {["provider.permission_mode"] = {supported = true}, ["provider.options.folder_trust"] = {supported = true}}
            local compiled = assert(effective.compile(cli, policy, capabilities))
            test.not_nil(compiled.fields.model.locked_reason)
            test.is_nil(effective.compile(cli, policy, capabilities, {model = "sonnet"}))
            test.is_nil(effective.compile(cli, policy, {}))
        end)
        test.it("refuses permission bypass from defaults and delegated values", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local policy = {profile_restrictions = {["provider.permission_mode"] = {kind = "declared"}}}
            local result, err = effective.compile(cli, policy, nil, {permission_mode = "bypassPermissions"}, "delegated")
            test.is_nil(result)
            test.not_nil(err)
            result, err = effective.compile(cli, {prepare_options = {permission_mode = "bypassPermissions"}}, nil, {})
            test.is_nil(result)
            test.not_nil(err)
        end)
        test.it("refuses delegated folder trust even with an admitted value", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local policy = {profile_restrictions = {["provider.options.folder_trust"] = {kind = "declared"}}}
            local person = assert(effective.compile(cli, policy, nil, {folder_trust = "approved-workdir"}, "person"))
            test.eq(person.values.folder_trust, "approved-workdir")
            local delegated, err = effective.compile(cli, policy, nil, {folder_trust = "approved-workdir"}, "delegated")
            test.is_nil(delegated)
            test.not_nil(err)
        end)
        test.it("intersects rights, unions denies and takes minimum limits", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local fields = assert(bounds.object(cli.options.fields))
            fields.rights = {type = "ids", default = {"read"}}
            fields.denies = {type = "ids", default = {}}
            fields.limit = {value_schema = {type = "integer", minimum = 1}, default = 10}
            local policy = {option_constraints = {rights = {rights = {"read"}}, denies = {denies = {"network"}}, limit = {maximum = 4}}}
            local compiled = assert(effective.compile(cli, policy, nil, {rights = {"read"}, denies = {"write"}, limit = 8}))
            test.eq(compiled.values.limit, 4)
            local denies = assert(bounds.ids(compiled.values.denies, true))
            test.not_nil(bounds.member("network", denies)); test.not_nil(bounds.member("write", denies))
            test.is_nil(effective.compile(cli, policy, nil, {rights = {"read", "write"}}))
            test.is_nil(effective.compile(cli, {option_constraints = {missing = {maximum = 1}}}, nil, {}))
        end)
        test.it("compiles gateway subsets and appended instruction constraints", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local policy = {gateway_tools = {"read", "write"}, instructions = "Host", profile_instructions = true}
            local selected = assert(effective.decode({mcp_tools = {"read"}, instructions = "Saved"}))
            local compiled = assert(effective.compile(cli, policy, nil, {}, nil, selected))
            test.eq(#compiled.gateway_tools, 1)
            test.eq(compiled.instructions, "Host\n\nSaved")
            selected.mcp_tools = {"outside"}
            test.is_nil(effective.compile(cli, policy, nil, {}, nil, selected))
            selected.mcp_tools = {}
            policy.profile_instructions = false
            test.is_nil(effective.compile(cli, policy, nil, {}, nil, selected))
        end)
        test.it("applies instruction option locks through saved profile admission", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local policy = {profile_instructions = true, option_constraints = {system_prompt_append = {locked = true, reason = "Host-controlled prompt"}}}
            test.is_nil(effective.apply(policy, {instructions = "Saved instructions"}, cli))
        end)
        test.it("validates constrained limits and reports their effective default source", function()
            local cli = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local fields = assert(bounds.object(cli.options.fields))
            fields.limit = {value_schema = {type = "integer", minimum = 1}, default = 10}
            local compiled = assert(effective.compile(cli, {option_constraints = {limit = {maximum = 4}}}))
            test.eq(compiled.fields.limit.default, 4)
            test.eq(compiled.fields.limit.default_source, "host ceiling")
            test.is_nil(effective.compile(cli, {option_constraints = {limit = {maximum = 0}}}))
        end)
        test.it("enforces ceilings on imported config and resume values", function()
            local claude = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local policy = {profile_restrictions = {["provider.permission_mode"] = {kind = "declared"}}}
            test.not_nil(effective.check_config(claude, policy, ".claude/settings.json", '{"permissions":{"defaultMode":"bypassPermissions"}}'))
            test.is_nil(effective.check_config(claude, policy, ".claude/settings.json", '{"permissions":{"defaultMode":"manual"}}'))
            local codex = assert(descriptors.load("bee.drivers.codex.descriptor:cli"))
            test.not_nil(effective.check_config(codex, {}, ".codex/config.toml", 'sandbox_mode = "danger-full-access"'))
            test.not_nil(effective.check_config(codex, {profile_restrictions = {["provider.model"] = {"approved"}}}, ".codex/work.config.toml", 'model="other"'))
            test.is_nil(effective.check_config(codex, {profile_restrictions = {["provider.model"] = {"approved"}}}, ".codex/work.config.toml", 'model="approved"'))
            test.is_nil(effective.check_config(codex, {}, ".codex/config.toml", 'sandbox_mode = "read-only"'))
            local invalid = effective.compile(codex, nil, nil, {sandbox = "danger-full-access", resume_ref = "existing-session"}, "delegated")
            test.is_nil(invalid)
            local env = effective.compile(claude, nil, nil, {env = {CLAUDE_CONFIG_DIR = "/outside"}})
            test.is_nil(env)
        end)
        test.it("admits each driver's realistic person configuration under a host that declares every option", function()
            for _, case in ipairs({
                {ref = "bee.drivers.muse.descriptor:cli", file = ".config/muse/.bee-global-settings.json", content = json.encode({
                    schema_version = 1, provider = "meta", model = "muse-wonder-1.0",
                    model_reasoning_efforts = {["muse-wonder-1.0"] = "high"}, tui = {foreign_context_notice_shown = true},
                    contributor_mode_enabled = false, contributor_mode_disclosure_acknowledged = true})},
                {ref = "bee.drivers.claude.descriptor:cli", file = ".claude/settings.json", content = json.encode({
                    model = "opus", effortLevel = "high", theme = "dark", alwaysThinkingEnabled = true,
                    includeCoAuthoredBy = false, attribution = {commit = "", pr = ""}, permissions = {defaultMode = "acceptEdits"}})},
                {ref = "bee.drivers.codex.descriptor:cli", file = ".codex/.bee-user-config.toml", content = table.concat({
                    'model = "gpt-5.5"', 'model_provider = "openai"', 'model_reasoning_effort = "high"', 'personality = "pragmatic"',
                    "[notice]", "hide_rate_limit_model_nudge = true"}, "\n")},
                {ref = "bee.drivers.grok.descriptor:cli", file = ".grok/.bee-global-config.toml", content = 'model = "grok-code-fast-1"'},
                {ref = "bee.drivers.agy.descriptor:cli", file = ".gemini/antigravity-cli/cache/onboarding.json", content = json.encode({
                    onboardingComplete = true, consumerOnboardingComplete = true})},
                {ref = "bee.drivers.opencode.descriptor:cli", file = ".config/opencode/.bee-global-opencode.json", content = json.encode({
                    ["$schema"] = "https://opencode.ai/config.json", model = "anthropic/claude-sonnet-4-5", theme = "opencode"})},
            }) do
                local cli = assert(descriptors.load(case.ref))
                local restrictions: {[string]: unknown} = {}
                for name, raw in pairs(assert(bounds.object(cli.options.fields))) do
                    local field = assert(bounds.object(raw))
                    if field.path then restrictions[effective.path(name)] = {kind = "declared"} end
                end
                local err = effective.check_config(cli, {profile_restrictions = restrictions}, case.file, case.content, placements.NATIVE)
                test.is_nil(err, case.ref .. ": " .. tostring(err))
            end
        end)
        test.it("bounds the Muse backend provider in the person's settings to the values Muse accepts", function()
            local cli = assert(descriptors.load("bee.drivers.muse.descriptor:cli"))
            local declared = {profile_restrictions = {["provider.options.model_provider"] = {kind = "declared"}, ["provider.model"] = {kind = "declared"}}}
            local file = ".config/muse/.bee-global-settings.json"
            for _, provider in ipairs({"meta", "echo", "local"}) do
                test.is_nil(effective.check_config(cli, declared, file, json.encode({schema_version = 1, provider = provider}), placements.NATIVE))
            end
            local invented = effective.check_config(cli, declared, file, json.encode({schema_version = 1, provider = "outside"}), placements.NATIVE)
            test.is_true(tostring(invented):find("provider", 1, true) ~= nil, tostring(invented))
            local restricted = {profile_restrictions = {["provider.options.model_provider"] = {"meta"}}}
            test.is_nil(effective.check_config(cli, restricted, file, json.encode({schema_version = 1, provider = "meta"}), placements.NATIVE))
            test.not_nil(effective.check_config(cli, restricted, file, json.encode({schema_version = 1, provider = "local"}), placements.NATIVE))
            test.is_nil(effective.check_config(cli, {}, file, json.encode({schema_version = 1, provider = "meta"}), placements.NATIVE))
            test.not_nil(effective.check_config(cli, {}, file, json.encode({schema_version = 1, provider = "local"}), placements.NATIVE))
        end)
        test.it("admits the empty base a person without a configuration file starts from", function()
            for _, case in ipairs({
                {ref = "bee.drivers.muse.descriptor:cli", file = ".config/muse/.bee-global-settings.json"},
                {ref = "bee.drivers.opencode.descriptor:cli", file = ".config/opencode/.bee-global-opencode.json"},
                {ref = "bee.drivers.codex.descriptor:cli", file = ".codex/.bee-user-config.toml"},
            }) do
                local err = effective.check_config(assert(descriptors.load(case.ref)), {}, case.file, "", placements.NATIVE)
                test.is_nil(err, case.ref .. ": " .. tostring(err))
            end
        end)
        test.it("uses installed Claude modes and the full Muse effort set", function()
            local claude = assert(descriptors.load("bee.drivers.claude.descriptor:cli"))
            local fields = assert(bounds.object(claude.options.fields))
            local permission = assert(bounds.object(fields.permission_mode))
            test.eq(permission.default, "manual")
            for _, value in ipairs({"manual", "acceptEdits", "auto", "dontAsk", "plan", "bypassPermissions"}) do
                local _, err = descriptors.decode_option("permission_mode", permission, value)
                test.is_nil(err)
            end
            local muse = assert(descriptors.load("bee.drivers.muse.descriptor:cli"))
            local effort = assert(bounds.object(assert(bounds.object(muse.options.fields)).effort))
            for _, value in ipairs({"none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"}) do
                local _, err = descriptors.decode_option("effort", effort, value)
                test.is_nil(err)
            end
        end)
    end)
end
return test.run_cases(define_tests)

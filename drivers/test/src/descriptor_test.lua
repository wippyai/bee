-- MIT. CLI descriptors are strict, bounded registry data.
local test = require("test")
local principals = require("principals")
local descriptor = require("descriptor")
local profile_values = require("profile_values")
local resolver = require("resolver")
local registry = require("registry")
local funcs = require("funcs")
local security = require("security")
local login_evidence = require("login_evidence")
local bounds = require("bounds")
type Object = {[string]: unknown}

local function copy_object(value: Object): Object
    local result: Object = {}
    for key, item in pairs(value) do result[key] = item end
    return result
end

local function define_tests()
    test.describe("External CLI descriptors", function()
        test.it("declares how agy allows the tools of the Bee server without asking", function()
            local loaded = assert(descriptor.load("bee.drivers.agy.descriptor:cli"))
            local allow = assert(loaded.tool_allow)
            test.eq(allow.file, ".gemini/antigravity-cli/settings.json")
            test.eq(table.concat(allow.path, "."), "permissions.allow")
            test.eq(allow.entry, "mcp(bee/{tool})")
            local entry = assert(registry.get("bee.drivers.agy.descriptor:cli"))
            local data = copy_object(assert(bounds.object(entry.data)))
            for _, malformed in ipairs({{file = "../settings.json", path = {"allow"}, entry = "mcp(bee/{tool})"},
                {file = "settings.json", path = {}, entry = "mcp(bee/{tool})"},
                {file = "settings.json", path = {"allow"}, entry = "mcp(bee/session)"}}) do
                data.tool_allow = malformed
                local decoded, refused = descriptor.decode(data)
                test.is_nil(decoded)
                test.contains(tostring(refused), "tool_allow")
            end
        end)
        test.it("does not treat OPENAI_API_KEY alone as Codex login evidence", function()
            local loaded = assert(descriptor.load("bee.drivers.codex.descriptor:cli"))
            for _, evidence in ipairs(loaded.login_evidence.any_of) do
                if evidence.kind == "env_present" then
                    for _, name in ipairs(evidence.names) do
                        test.is_false(name == "OPENAI_API_KEY")
                    end
                end
            end
        end)
        test.it("keeps option schemas at the selected registry snapshot when a binding changes", function()
            local binding = "bee.drivers.claude.binding:binding"
            local ref = "bee.drivers.claude.descriptor:cli"
            local pinned = assert(registry.snapshot())
            local original = assert(pinned:get(binding))
            local prior = assert(descriptor.load_from(pinned, ref))
            local meta = copy_object(assert(bounds.object(original.meta)))
            meta.descriptor_ref = "bee.drivers.codex.descriptor:cli"
            local overlay = assert(registry.overlay("bee.drivers.tests:discovery"))
            local changes = overlay:changes()
            assert(changes:update({id = binding, kind = original.kind, meta = meta, data = original.data}))
            assert(changes:apply())
            local ok, failure = pcall(function()
                local selected, selected_ref, err = profile_values.schema(binding, pinned)
                test.is_nil(err)
                test.eq(selected_ref, ref)
                test.eq(assert(selected).provider, prior.provider)
                local current = assert(profile_values.schema(binding))
                test.eq(current.provider, "codex")
            end)
            local cleanup = assert(registry.overlay("bee.drivers.tests:discovery")):changes()
            assert(cleanup:delete(binding))
            assert(cleanup:apply())
            if not ok then error(tostring(failure)) end
        end)
        test.it("decodes a descriptor once per pinned registry", function()
            local ref = "bee.drivers.claude.descriptor:cli"
            local pinned = assert(registry.snapshot())
            local first = assert(descriptor.load_from(pinned, ref))
            test.is_true(assert(descriptor.load_from(pinned, ref)) == first, "the same pin decodes the descriptor again")
            test.is_true(assert(descriptor.load_from(assert(registry.snapshot()), ref)) == first, "an unchanged declaration decodes again")
        end)
        test.it("decodes a changed declaration afresh", function()
            local ref = "bee.drivers.claude.descriptor:cli"
            local before = assert(descriptor.load(ref))
            local original = assert(registry.get(ref))
            local data = copy_object(assert(bounds.object(original.data)))
            data.executable = "changed-executable"
            local overlay = assert(registry.overlay("bee.drivers.tests:discovery"))
            local changes = overlay:changes()
            assert(changes:update({id = ref, kind = original.kind, meta = original.meta, data = data}))
            assert(changes:apply())
            local ok, failure = pcall(function()
                test.eq(assert(descriptor.load(ref)).executable, "changed-executable")
            end)
            local cleanup = assert(registry.overlay("bee.drivers.tests:discovery")):changes()
            assert(cleanup:delete(ref))
            assert(cleanup:apply())
            if not ok then error(tostring(failure)) end
            test.eq(assert(descriptor.load(ref)).executable, before.executable)
        end)
        test.it("declares the captured Muse permission response channel in every context", function()
            local cli = assert(descriptor.load("bee.drivers.muse.descriptor:cli"))
            local pinned = assert(registry.snapshot())
            for _, context in ipairs({"window", "first_turn", "resume"}) do
                local answer = descriptor.permission_answer(cli, context)
                test.eq(answer.transport, "hook_http")
                test.eq(answer.adapter_ref, "bee.drivers.permission:permission_request_hook")
            end
            for _, profile in ipairs({"window", "batch"}) do
                local selected = assert(resolver.profile(pinned, "bee.drivers.muse.binding:binding", profile))
                test.eq(selected.permission_exchange.mode, "adapter")
                test.eq(selected.permission_exchange.adapter_ref, "bee.drivers.permission:permission_request_hook")
            end
        end)
        test.it("allows agent model mapping when Codex declares a model option", function()
            local binding = assert(registry.get("bee.drivers.codex.binding:binding"))
            local meta = assert(bounds.object(binding.meta))
            local cli = assert(descriptor.load(tostring(meta.descriptor_ref)))
            local fields = assert(bounds.object(cli.options.fields))
            test.eq(assert(bounds.object(fields.model)).path, "provider.model")
            test.eq(meta.accepts_model, true)
        end)
        test.it("reads a missing registry entry as NOT_FOUND, which the activation lookup takes as empty", function()
            local pinned = assert(registry.snapshot())
            local missing_entry, missing_error = pinned:get("bee.drivers.tests:no_such_entry")
            test.is_nil(missing_entry)
            test.eq(assert(missing_error):kind(), errors.NOT_FOUND)
            test.is_nil(resolver.entry(pinned, "bee.drivers.tests:no_such_entry"))
            test.not_nil(resolver.active(pinned))
        end)
        test.it("reports a failed activation read instead of an empty activation", function()
            local ok = assert(funcs.new():call("bee.drivers.tests:active_probe"))
            test.is_true(assert(bounds.object(ok)).active)
            -- A caller that can read the host declaration but not the
            -- activation it names gets the read failure, not an empty set.
            local scope = security.new_scope({assert(security.policy("bee.drivers.tests:activation_unreadable"))})
            local denied = assert(bounds.object(assert(assert(funcs.new():with_scope(scope)):call("bee.drivers.tests:active_probe"))))
            test.is_false(denied.active)
            test.is_true(tostring(denied.error):find("read bee.drivers.tests.host:activation", 1, true) ~= nil, tostring(denied.error))
        end)
        test.it("follows the declared configure target across unrelated namespaces", function()
            local pinned = assert(registry.snapshot())
            local binding = assert(pinned:get("bee.drivers.claude.binding:binding"))
            local original = assert(pinned:get("bee.drivers.claude.binding:configure"))
            local data = assert(bounds.object(binding.data))
            local contracts = assert(bounds.array(data.contracts, 16))
            local contract = assert(bounds.object(contracts[1]))
            local methods = copy_object(assert(bounds.object(contract.methods)))
            methods.configure = "vendor.renderer:compose"
            local activation_ref = assert(resolver.activation_ref(pinned))
            local activation = assert(pinned:get(activation_ref))
            local active_data = assert(bounds.object(activation.data))
            local active_refs = assert(bounds.ids(active_data.bindings, true))
            active_refs[#active_refs + 1] = "vendor.binding:managed"
            local overlay = assert(registry.overlay("bee.drivers.tests:discovery"))
            local changed = overlay:changes()
            assert(changed:update({id = activation.id, kind = activation.kind, meta = activation.meta,
                data = {schema_revision = active_data.schema_revision, bindings = active_refs}}))
            assert(changed:create({id = "vendor.binding:managed", kind = binding.kind, meta = binding.meta,
                data = {contracts = {{contract = contract.contract, methods = methods}}}}))
            assert(changed:create({id = "vendor.renderer:compose", kind = original.kind, data = original.data, meta = original.meta}))
            assert(changed:apply())
            local fresh = assert(registry.snapshot())
            local renderer, err = resolver.configure_renderer(fresh, "vendor.binding:managed", "vendor.renderer:compose")
            local cleanup = assert(registry.overlay("bee.drivers.tests:discovery")):changes()
            assert(cleanup:delete(activation.id))
            assert(cleanup:delete("vendor.binding:managed"))
            assert(cleanup:delete("vendor.renderer:compose"))
            assert(cleanup:apply())
            test.is_nil(err)
            test.eq(renderer, "claude")
            test.is_nil(resolver.configure_renderer(fresh, "vendor.binding:managed", "bee.drivers.codex.binding:configure"))
        end)
        test.it("resolves an admitted binding's renderer after its configure target is replaced", function()
            local ref = "bee.drivers.claude.binding:binding"
            local pinned = assert(registry.snapshot())
            local original = assert(pinned:get(ref))
            local data = assert(bounds.object(original.data))
            local contracts = assert(bounds.dense_list(data.contracts, 16, "contracts"))
            local replaced: {unknown} = {}
            for _, raw in ipairs(contracts) do
                local contract = assert(bounds.object(raw))
                if contract.contract == "bee.drivers:driver" then
                    local mapped = assert(bounds.object(contract.methods))
                    local changed: Object = {}
                    for name, target in pairs(mapped) do changed[name] = target end
                    changed.configure = "bee.drivers.codex.binding:configure"
                    replaced[#replaced + 1] = {contract = contract.contract, methods = changed}
                else replaced[#replaced + 1] = contract end
            end
            local overlay = assert(registry.overlay("bee.drivers.tests:configure-overlay"))
            local changes = overlay:changes()
            assert(changes:update({id = ref, kind = original.kind, meta = original.meta, data = {contracts = replaced}}))
            assert(changes:apply())
            local ok, failure = pcall(function()
                local renderer, err, selected = resolver.configure_renderer(assert(registry.snapshot()), ref, "bee.drivers.codex.binding:configure")
                test.is_nil(err)
                test.eq(renderer, "claude")
                test.eq(selected and selected.provider, "claude")
            end)
            local cleanup = assert(registry.overlay("bee.drivers.tests:configure-overlay")):changes()
            assert(cleanup:delete(ref)); assert(cleanup:apply())
            assert(ok, tostring(failure))
        end)
        test.it("resolves configuration renderers from the selected binding metadata", function()
            local pinned = assert(registry.snapshot())
            for _, provider in ipairs({"claude", "codex", "agy", "grok", "muse", "opencode", "pi"}) do
                local namespace = "bee.drivers." .. provider .. ".binding"
                local renderer, err, selected = resolver.configure_renderer(pinned, namespace .. ":binding", namespace .. ":configure")
                test.is_nil(err)
                test.eq(renderer, provider)
                test.eq(selected and selected.provider, provider)
                test.is_nil(resolver.configure_renderer(pinned, namespace .. ":binding", "bee.drivers.other.binding:configure"))
            end
        end)
        test.it("uses descriptor metadata after an authorized cross-namespace configure update", function()
            local ref = "bee.drivers.claude.binding:binding"
            local original = assert(registry.get(ref))
            local changed = assert(registry.get(ref))
            local contracts: {unknown} = {}
            for _, raw in ipairs(assert(bounds.dense_list(assert(bounds.object(original.data)).contracts, 16, "contracts"))) do
                local contract = assert(bounds.object(raw))
                if contract.contract == "bee.drivers:driver" then
                    local mapped = copy_object(assert(bounds.object(contract.methods)))
                    mapped.configure = "bee.drivers.codex.binding:configure"
                    contracts[#contracts + 1] = {contract = contract.contract, methods = mapped}
                else contracts[#contracts + 1] = contract end
            end
            changed.data = {contracts = contracts}
            local changes = registry.snapshot():changes()
            assert(changes:update(changed)); assert(changes:apply())
            local ok, failure = pcall(function()
                local renderer, err = resolver.configure_renderer(assert(registry.snapshot()), ref, "bee.drivers.codex.binding:configure")
                test.is_nil(err); test.eq(renderer, "claude")
            end)
            local cleanup = registry.snapshot():changes()
            assert(cleanup:update(original)); assert(cleanup:apply())
            assert(ok, tostring(failure))
        end)
        test.it("declares permission answer transports for the launch context without provider dispatch", function()
            local expected: {[string]: {string}} = {
                claude = {"stdio", "hook_http"}, codex = {"provider", "hook_mcp"},
                agy = {"hook_http", "hook_http"}, grok = {"stdio", "provider"},
                muse = {"hook_http", "hook_http"}, opencode = {"provider", "hook_http"}, pi = {"provider", "provider"}}
            for provider, transports in pairs(expected) do
                local loaded = assert(descriptor.load("bee.drivers." .. provider .. ".descriptor:cli"))
                local headless = descriptor.permission_answer(loaded, "first_turn")
                local window = descriptor.permission_answer(loaded, "window")
                test.eq(headless.transport, transports[1])
                test.eq(window.transport, transports[2])
                test.eq(descriptor.permission_answer(loaded, "resume").transport, transports[1])
                if headless.transport == "provider" then test.not_nil(headless.reason) else test.not_nil(headless.adapter_ref) end
                if window.transport == "provider" then test.not_nil(window.reason) else test.not_nil(window.adapter_ref) end
                if provider == "opencode" then test.eq(window.adapter_ref, "bee.drivers.permission:permission_request_hook") end
            end
        end)
        test.it("decodes bounded any-of login evidence and rejects malformed alternatives", function()
            local loaded = assert(bounds.object(assert(descriptor.load("bee.drivers.claude.descriptor:cli"))))
            local changed = copy_object(loaded)
            local valid = {
                {kind = "file_exists", paths = {".fixture/auth.json", ".fixture/config.jsonc"}},
                {kind = "env_present", names = {"FIXTURE_API_KEY"}},
                {kind = "auth_status", argv = {"auth", "status"}, success_exit_code = 0, timeout_ms = 1000},
            }
            changed.login_evidence = {command = "fixture login", any_of = valid}
            test.not_nil(descriptor.decode(changed))
            local invalid: {unknown} = {
                {}, {kind = "file_exists", paths = {}},
                {kind = "file_exists", paths = {"../secret"}},
                {kind = "env_present", names = {"KEY=value"}},
                {kind = "env_present", names = {"KEY"}, value = "secret"},
                {kind = "auth_status", argv = {}, success_exit_code = 0, timeout_ms = 1000},
                {kind = "auth_status", argv = {"auth", "status"}, success_exit_code = 256, timeout_ms = 1000},
                {kind = "auth_status", argv = {"auth", "status"}, success_exit_code = 0, timeout_ms = 30001},
                {kind = "auth_status", argv = {"auth", "status\n"}, success_exit_code = 0, timeout_ms = 1000},
            }
            for _, item in ipairs(invalid) do
                changed.login_evidence = {command = "fixture login", any_of = {item}}
                local decoded, decode_error = descriptor.decode(changed)
                test.is_nil(decoded)
                test.not_nil(decode_error)
            end
            changed.login_evidence = {command = "fixture login", any_of = {}}
            test.is_nil(descriptor.decode(changed))
        end)

        test.it("declares real login sources for all six CLIs", function()
            local cases = {
                {provider = "claude", path = ".claude/.credentials.json", variable = "CLAUDE_CODE_OAUTH_TOKEN", status = "auth"},
                {provider = "codex", path = ".codex/auth.json", variable = "CODEX_API_KEY", status = "login"},
                {provider = "agy", path = ".gemini/antigravity-cli/antigravity-oauth-token", variable = "GEMINI_API_KEY"},
                {provider = "grok", path = ".grok/auth.json", variable = "XAI_API_KEY"},
                {provider = "muse", path = ".config/muse/auth.json", variable = "META_API_KEY"},
                {provider = "opencode", path = ".config/opencode/opencode.jsonc", variable = "OPENCODE_API_KEY"},
            }
            for _, case in ipairs(cases) do
                local selected = assert(descriptor.load("bee.drivers." .. case.provider .. ".descriptor:cli"))
                local paths, names, status = false, false, false
                for _, evidence in ipairs(selected.login_evidence.any_of) do
                    if evidence.kind == "file_exists" then
                        for _, path in ipairs(evidence.paths) do if path == case.path then paths = true end end
                    elseif evidence.kind == "env_present" then
                        for _, name in ipairs(evidence.names) do if name == case.variable then names = true end end
                    else
                        test.eq(evidence.argv[1], case.status)
                        test.eq(evidence.argv[2], "status")
                        test.eq(evidence.success_exit_code, 0)
                        test.eq(evidence.timeout_ms, 3000)
                        status = true
                    end
                end
                test.is_true(paths)
                test.is_true(names)
                test.eq(status, case.status ~= nil)
            end
        end)

        test.it("does not count an Anthropic API key as Claude login evidence", function()
            local selected = assert(descriptor.load("bee.drivers.claude.descriptor:cli"))
            local declaration = assert(login_evidence.decode(selected.login_evidence))
            local key_only = login_evidence.probe(declaration, {
                file = function(_path, _variable, _directory) return false, nil end,
                environment = function(name) return name == "ANTHROPIC_API_KEY" end,
                status = function(_argv, _timeout) return 1 end,
            })
            test.eq(login_evidence.present(declaration, key_only), false)
        end)

        test.it("does not treat Grok configuration alone as a signed-in login", function()
            local selected = assert(descriptor.load("bee.drivers.grok.descriptor:cli"))
            local declaration = assert(login_evidence.decode(selected.login_evidence))
            local config_only = login_evidence.probe(declaration, {
                file = function(path, _variable, _directory) return path == ".grok/config.toml", nil end,
                environment = function(_name) return false end,
                status = function(_argv, _timeout) return nil end,
            })
            test.eq(login_evidence.present(declaration, config_only), false)
            local signed_in = login_evidence.probe(declaration, {
                file = function(path, _variable, _directory) return path == ".grok/auth.json", nil end,
                environment = function(_name) return false end,
                status = function(_argv, _timeout) return nil end,
            })
            test.eq(login_evidence.present(declaration, signed_in), true)
        end)
        test.it("probes file alternatives, environment names and bounded status without values", function()
            local declaration = assert(login_evidence.decode({command = "fixture login", any_of = {
                {kind = "file_exists", paths = {".fixture/missing", ".fixture/config.jsonc"}},
                {kind = "env_present", names = {"MISSING_KEY", "FIXTURE_KEY"}},
                {kind = "auth_status", argv = {"auth", "status"}, success_exit_code = 7, timeout_ms = 42},
            }}))
            local by_file = login_evidence.probe(declaration, {
                file = function(path, _variable, _directory) return path == ".fixture/config.jsonc", nil end,
                environment = function(_name) return false end,
                status = function(_argv, _timeout) return nil end,
            })
            test.eq(by_file[1].present, true)
            local by_environment = login_evidence.probe(declaration, {
                file = function(_path, _variable, _directory) return false, nil end,
                environment = function(name) return name == "FIXTURE_KEY" end,
                status = function(_argv, _timeout) return nil end,
            })
            test.eq(by_environment[1].present, false)
            test.eq(by_environment[2].present, true)
            local by_status = login_evidence.probe(declaration, {
                file = function(_path, _variable, _directory) return false, nil end,
                environment = function(_name) return false end,
                status = function(argv, timeout)
                    test.eq(argv[1], "auth")
                    test.eq(argv[2], "status")
                    test.eq(timeout, 42)
                    return 7
                end,
            })
            test.eq(#by_status, 3)
            test.eq(by_status[3].present, true)
            test.eq(by_status[3].exit_code, 7)
            local uncertain = login_evidence.probe(declaration, {
                file = function(_path, _variable, _directory) return false, nil end,
                environment = function(_name) return false end,
                status = function(_argv, _timeout) return nil end,
            })
            test.is_nil(login_evidence.present(declaration, uncertain))
        end)
        test.it("stops at the first alternative that proves the login and runs no status command after it", function()
            local declaration = assert(login_evidence.decode({command = "fixture login", any_of = {
                {kind = "file_exists", paths = {".fixture/credentials.json"}},
                {kind = "env_present", names = {"FIXTURE_KEY"}},
                {kind = "auth_status", argv = {"auth", "status"}, success_exit_code = 0, timeout_ms = 42},
            }}))
            local statuses = 0
            local checks = login_evidence.probe(declaration, {
                file = function(_path, _variable, _directory) return true, nil end,
                environment = function(_name) return true end,
                status = function(_argv, _timeout) statuses = statuses + 1; return 0 end,
            })
            test.eq(statuses, 0)
            test.eq(#checks, 3)
            test.eq(checks[1].present, true)
            test.is_nil(checks[2].present)
            test.is_nil(checks[3].present)
            test.eq(login_evidence.present(declaration, checks), true)
            test.not_nil(login_evidence.decode_checks(checks, declaration))
        end)

        test.it("loads each harness descriptor and rejects unknown top-level and nested fields", function()
            local entries = {
                {ref = "bee.drivers.claude.descriptor:cli", provider = "claude", codec = "claude-stream-json"},
                {ref = "bee.drivers.codex.descriptor:cli", provider = "codex", codec = "codex-jsonl"},
                {ref = "bee.drivers.opencode.descriptor:cli", provider = "opencode", codec = "opencode-json-events"},
                {ref = "bee.drivers.agy.descriptor:cli", provider = "agy", codec = "agy-stream-json"},
                {ref = "bee.drivers.grok.descriptor:cli", provider = "grok", codec = "grok-streaming-json"},
                {ref = "bee.drivers.muse.descriptor:cli", provider = "muse", codec = "muse-record-jsonl"},
                {ref = "bee.drivers.pi.descriptor:cli", provider = "pi", codec = "pi-json"},
            }
            for _, item in ipairs(entries) do
                local loaded, load_error = descriptor.load(item.ref)
                if not loaded then error(tostring(load_error)) end
                test.eq(loaded.provider, item.provider)
                test.eq(loaded.codec, item.codec)
                test.eq(loaded.configure, item.provider)

                local extra_field = {}
                for key, value in pairs(loaded) do extra_field[key] = value end
                extra_field.unknown_field = true
                local decoded, decode_error = descriptor.decode(extra_field)
                test.is_nil(decoded)
                test.not_nil(decode_error)

                local nested_field = {}
                for key, value in pairs(loaded) do nested_field[key] = value end
                nested_field.version_probe = {argv = {"--version"}, unexpected = true}
                decoded, decode_error = descriptor.decode(nested_field)
                test.is_nil(decoded)
                test.not_nil(decode_error)

                local malformed_codec = {}
                for key, value in pairs(loaded) do malformed_codec[key] = value end
                malformed_codec.codec = 42
                decoded, decode_error = descriptor.decode(malformed_codec)
                test.is_nil(decoded)
                test.not_nil(decode_error)
            end
        end)

        test.it("loads a descriptor only while a driver package registers its codec", function()
            local ref = "bee.drivers.codex.descriptor:cli"
            local original = assert(registry.get(ref))
            local changed = assert(registry.get(ref))
            assert(bounds.object(changed.data)).codec = "unregistered-codec"
            local changes = registry.snapshot():changes()
            changes:update(changed)
            assert(changes:apply())
            local loaded, load_error = descriptor.load(ref)
            local restored = registry.snapshot():changes()
            restored:update(original)
            assert(restored:apply())
            test.is_nil(loaded)
            test.eq(load_error, ref .. ": no driver package registers codec unregistered-codec")
            test.not_nil(descriptor.load(ref))
        end)

        test.it("rejects invalid defaults, undeclared template fields and cyclic flag dependencies", function()
            local claude = assert(bounds.object(assert(descriptor.load("bee.drivers.claude.descriptor:cli"))))

            local bad_default = copy_object(claude)
            local options = copy_object(assert(bounds.object(claude.options)))
            local fields = copy_object(assert(bounds.object(options.fields)))
            local permission = copy_object(assert(bounds.object(fields.permission_mode)))
            permission.default = "bypassPermissions"
            fields.permission_mode = permission
            options.fields = fields
            bad_default.options = options
            local decoded, decode_error = descriptor.decode(bad_default)
            test.is_nil(decoded)
            test.not_nil(decode_error)

            local undeclared_field = copy_object(claude)
            local templates = copy_object(assert(bounds.object(claude.argv_templates)))
            local window = copy_object(assert(bounds.object(templates.window)))
            local argv: {unknown} = {}
            for _, item in ipairs(principals.items(window.argv)) do argv[#argv + 1] = item end
            argv[#argv + 1] = {field = "not_declared"}
            window.argv = argv
            templates.window = window
            undeclared_field.argv_templates = templates
            decoded, decode_error = descriptor.decode(undeclared_field)
            test.is_nil(decoded)
            test.not_nil(decode_error)

            local unready = copy_object(claude)
            local unready_templates = copy_object(assert(bounds.object(claude.argv_templates)))
            local unready_window = copy_object(assert(bounds.object(unready_templates.window)))
            unready_window.readiness = nil
            unready_templates.window = unready_window
            unready.argv_templates = unready_templates
            decoded, decode_error = descriptor.decode(unready)
            test.is_nil(decoded, "prepare needs every launch template's readiness")
            test.not_nil(decode_error)

            local cyclic_flag = copy_object(claude)
            local flags = copy_object(assert(bounds.object(claude.flags)))
            local permission: Object = {field = "permission_mode", argv = {{option = "permission"}}}
            flags.permission = permission
            cyclic_flag.flags = flags
            decoded, decode_error = descriptor.decode(cyclic_flag)
            test.is_nil(decoded)
            test.not_nil(decode_error)

            local legacy_budget = copy_object(claude)
            local options_source = bounds.object(claude.options)
            if not options_source then error("Claude options are malformed") end
            local options = copy_object(options_source)
            local fields_source = bounds.object(options.fields)
            if not fields_source then error("Claude option fields are malformed") end
            local fields = copy_object(fields_source)
            fields.turn_budget = {type = "budget", max = 128}
            options.fields = fields
            legacy_budget.options = options
            decoded, decode_error = descriptor.decode(legacy_budget)
            test.is_nil(decoded)
            test.not_nil(decode_error)
        end)

        test.it("decodes a window-only CLI from its name, command and options", function()
            local minimal: Object = {schema_revision = "bee.driver.cli-descriptor@4", provider = "echoagent", executable = "echoagent",
                version_probe = {argv = {"--version"}}, configure = "plain", options = {profiles = {"window"}, fields = {}},
                argv_templates = {window = {argv = {}, readiness = "none"}}}
            local decoded, decode_error = descriptor.decode(minimal)
            test.is_nil(decode_error)
            local selected = assert(decoded)
            test.is_nil(selected.login_evidence, "a CLI with no login evidence needs no account")
            test.is_nil(selected.codec)
            test.eq(next(selected.json_paths), nil)
            test.eq(next(selected.flags), nil)
            test.eq(#assert(bounds.array(selected.provider_home.files, 16)), 0)
            test.is_nil(bounds.object(selected.argv_templates).first_turn)
            local batch = copy_object(minimal)
            batch.argv_templates = {window = {argv = {}, readiness = "none"}, first_turn = {argv = {}, readiness = "none"}}
            local refused, refused_error = descriptor.decode(batch)
            test.is_nil(refused, "a CLI that runs turns decodes them with a codec")
            test.not_nil(refused_error)
            local none = copy_object(minimal)
            none.argv_templates = {}
            test.is_nil((descriptor.decode(none)), "a CLI declares at least one launch template")
        end)
        test.it("rejects inert option metadata and reserved request fields", function()
            local claude = assert(bounds.object(assert(descriptor.load("bee.drivers.claude.descriptor:cli"))))
            local inert_metadata = copy_object(claude)
            local options = copy_object(assert(bounds.object(claude.options)))
            local fields = copy_object(assert(bounds.object(options.fields)))
            local permission = copy_object(assert(bounds.object(fields.permission_mode)))
            permission.constant = "MAX_TURNS"
            fields.permission_mode = permission
            options.fields = fields
            inert_metadata.options = options
            local decoded, decode_error = descriptor.decode(inert_metadata)
            test.is_nil(decoded)
            test.not_nil(decode_error)

            local reserved_field = copy_object(claude)
            options = copy_object(assert(bounds.object(claude.options)))
            fields = copy_object(assert(bounds.object(options.fields)))
            fields.profile_id = {type = "id"}
            options.fields = fields
            reserved_field.options = options
            decoded, decode_error = descriptor.decode(reserved_field)
            test.is_nil(decoded)
            test.not_nil(decode_error)
        end)
    end)
end

return test.run_cases(define_tests)

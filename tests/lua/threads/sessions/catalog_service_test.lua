-- MIT. The Sessions catalog delegates route availability to host driver locate.
local test = require("test")
local principals = require("principals")
local bounds = require("bounds")
local catalog = require("catalog")
local registry = require("registry")
local funcs = require("funcs")
local machine = require("machine")
local launch_checks = require("launch_checks")
local json = require("json")
local env = require("env")
local point_count = require("point_count")

type Object = {[string]: unknown}
type Candidate = {ref: string, kind: string, status: string, reasons: {string}, features: {string},
    hook_capabilities: {{point: string, supported: boolean, allowed_results: {string}, reason: string}}?}
type Page = {items: {Candidate}, next: string?, complete: boolean, unavailable_count: integer,
    diagnostics: {Object}}

local function listed(include_unavailable: boolean?): Page
    local merged: Page? = nil
    local cursor: string? = nil
    repeat
        local page, failure = catalog.list({kind = "definition", include_unavailable = include_unavailable, cursor = cursor}, "catalog-test-workspace")
        if not page then error(failure and failure.message or "Sessions catalog returned no page") end
        if merged then
            for _, candidate in ipairs(page.items) do merged.items[#merged.items + 1] = candidate end
            merged.complete = page.complete
        else merged = page end
        cursor = page.next
    until cursor == nil
    return assert(merged)
end

local function define_tests()
    test.describe("Sessions catalog route readiness", function()
        test.it("marks a definition whose window driver cannot receive delivered work", function()
            local page, failure = catalog.list({kind = "definition", include_unavailable = true}, "receive-workspace")
            if not page then error(failure and failure.message or "catalog unavailable") end
            local marked: {[string]: boolean} = {}
            for _, candidate in ipairs(page.items) do
                for _, feature in ipairs(candidate.features) do
                    if feature == catalog.RECEIVES_NONE then marked[candidate.ref] = true end
                end
            end
            test.is_true(marked["bee.driver.pi.profiles:default_window"] == true)
            test.is_true(marked["bee.driver.claude.profiles:default_window"] ~= true)
        end)
        test.it("keeps the host's registry wording out of a diagnostic refusal", function()
            local workspace = "diagnostic-workspace"
            local saved = assert(bounds.object(assert(funcs.call("bee.harness.binding:call", {
                operation = "put", workspace_id = workspace, profile_id = "diagnostic-profile",
                expected_revision = 0, idempotency_key = "diagnostic-profile",
                profile = {schema_revision = "bee.agent-profile@3", name = "Diagnostic",
                    definition_ref = "bee.driver.claude.profiles:default_window",
                    driver_binding_ref = "bee.drivers.claude.binding:binding",
                    provider = {model = "sonnet", effort = "high"},
                    bee = {permission_answers = "provider"}, placement = {kind = "native", home = "machine"}},
            }))))
            test.eq(saved.ok, true)
            local page, failure = catalog.list({include_unavailable = true}, workspace)
            if not page then error(failure and failure.message or "catalog unavailable") end
            local seen = false
            for _, candidate in ipairs(page.items) do
                for _, feature in ipairs(candidate.features) do
                    if feature == "reason:diagnostic" then
                        seen = true
                        test.eq(candidate.reasons[1], catalog.DIAGNOSTIC_REASON)
                    end
                end
            end
            test.is_true(seen)
        end)
        test.it("explains unsupported permission transport and admits provider answers", function()
            local workspace = "edited-profile-workspace"
            local saved = assert(bounds.object(assert(funcs.call("bee.harness.binding:call", {
                operation = "put", workspace_id = workspace, profile_id = "edited-profile",
                expected_revision = 0, idempotency_key = "edited-profile",
                profile = {schema_revision = "bee.agent-profile@3", name = "UX Claude",
                    definition_ref = "bee.driver.claude.profiles:default_window",
                    driver_binding_ref = "bee.drivers.claude.binding:binding",
                    provider = {model = "sonnet", effort = "high", system_prompt_append = "Use concise responses."},
                    bee = {permission_answers = "ask"}, placement = {kind = "native", home = "machine"}},
            }))))
            test.eq(saved.ok, true,assert(json.encode(saved)))
            local page, failure = catalog.list({kind = "profile", include_unavailable = true}, workspace)
            if not page then error(failure and failure.message or "catalog unavailable") end
            local found = false
            for _, candidate in ipairs(page.items) do
                if candidate.ref == "edited-profile" then
                    test.eq(candidate.status, "incompatible", table.concat(candidate.reasons, "; "))
                    test.eq(candidate.reasons[1], "Permission answers: ask requires a host-accepted permission transport")
                    for _, feature in ipairs(candidate.features) do test.neq(feature, "reason:diagnostic", "the refusal is the person's to act on") end
                    found = true
                end
            end
            test.is_true(found)
            local value = assert(bounds.object(saved.value))
            local profile = assert(bounds.object(value.profile))
            profile.bee = {permission_answers = "provider"}
            local changed = assert(bounds.object(assert(funcs.call("bee.harness.binding:call", {
                operation = "put", workspace_id = workspace, profile_id = "edited-profile",
                expected_revision = 1, idempotency_key = "edited-profile-provider", profile = profile,
            }))))
            test.eq(changed.ok, true)
            local ready, ready_error = catalog.list({kind = "profile"}, workspace)
            if not ready then error(ready_error and ready_error.message or "catalog unavailable") end
            test.eq(#ready.items, 1)
            test.eq(ready.items[1].status, "ready")
            test.eq(#assert(ready.items[1].hook_capabilities), 4)
            local capability = assert(ready.items[1].hook_capabilities)[3]
            test.eq(capability.point, "tool.before")
            test.is_true(capability.supported)
            test.eq(table.concat(capability.allowed_results, ","), "pass,add_context,change,deny")
        end)
        test.it("probes each driver readiness once per catalog read however many saved profiles share it", function()
            local workspace = "shared-probe-workspace"
            for index = 1, 3 do
                local id = "shared-probe-" .. tostring(index)
                local saved = assert(bounds.object(assert(funcs.call("bee.harness.binding:call", {
                    operation = "put", workspace_id = workspace, profile_id = id, expected_revision = 0, idempotency_key = id,
                    profile = {schema_revision = "bee.agent-profile@3", name = "Shared " .. tostring(index),
                        definition_ref = "bee.driver.claude.profiles:default_window",
                        driver_binding_ref = "bee.drivers.claude.binding:binding",
                        provider = {model = "sonnet", effort = "high"},
                        bee = {permission_answers = "provider"}, placement = {kind = "native", home = "machine"}},
                }))))
                test.eq(saved.ok, true, assert(json.encode(saved)))
            end
            local probes = point_count.open("bee.test.readiness.probed")
            probes:count()
            local page, failure = catalog.list({include_unavailable = true}, workspace)
            if not page then error(failure and failure.message or "catalog unavailable") end
            local probed = probes:count()
            probes:close()
            local claude = 0
            for _, candidate in ipairs(page.items) do
                for _, feature in ipairs(candidate.features) do if feature == "driver:claude" then claude = claude + 1 end end
            end
            test.is_true(claude >= 4, "the definition and the three saved profiles are listed")
            test.is_true(probed < claude, "each listed claude route probed the driver again: " .. tostring(probed) .. " probes for " .. tostring(claude) .. " routes")
        end)
        test.it("retains a saved profile's identity and title beside its definition", function()
            local saved = assert(funcs.call("bee.harness.binding:call", {operation = "put", workspace_id = "saved-profile-workspace",
                profile_id = "catalog-saved-selection", expected_revision = 0, idempotency_key = "catalog-saved-selection",
                profile = {schema_revision = "bee.agent-profile@3", name = "Selected container profile", definition_ref = "bee.driver.claude.profiles:default_window", driver_binding_ref = "bee.drivers.claude.binding:binding", provider = {}, bee = {mcp = {}}}}))
            test.is_true((assert(bounds.object(saved))).ok == true,assert(json.encode(saved)))
            local found = false
            local cursor: string? = nil
            repeat
                local page, page_fault = catalog.list({include_unavailable = true, cursor = cursor}, "saved-profile-workspace")
                if not page then error(page_fault and page_fault.message or "catalog list failed") end
                for _, candidate in ipairs(page.items) do
                    if candidate.kind == "profile" and candidate.title == "Selected container profile" then
                        test.eq(candidate.ref, "catalog-saved-selection")
                        test.eq(candidate.title, "Selected container profile")
                        found = true
                    end
                end
                cursor = page.next
            until cursor == nil
            test.is_true(found)
        end)
        test.it("registers every operation of the host-selected Threads journal", function()
            local binding = assert(registry.get("bee.threads.binding:journal_local"))
            local data = assert(bounds.object(binding.data))
            for _, contract in ipairs(principals.objects(data.contracts)) do
                if contract.contract == "bee.threads:journal" then
                    for name, target in pairs(assert(bounds.object(contract.methods))) do
                        assert(type(target) == "string")
                        local entry = registry.get(target)
                        if not entry then error("journal operation is missing: " .. name) end
                        test.eq(entry.kind, "function.lua")
                    end
                end
            end
        end)
        test.it("offers installed interactive drivers and options before login", function()
            local ref = "bee.drivers.claude.descriptor:cli"
            local original = assert(registry.get(ref))
            local edited = assert(registry.get(ref))
            local data = assert(bounds.object(edited.data))
            data.login_evidence = {command = "fixture login", any_of = {{kind = "file_exists", paths = {".fixture-no-login"}}}}
            local options = assert(bounds.object(data.options))
            local fields = assert(bounds.object(options.fields))
            local model = assert(bounds.object(fields.model))
            model.support = {config_schema_ref = "fixture:model"}
            local changes = assert(registry.snapshot()):changes()
            changes:update(edited)
            assert(changes:apply())
            local ok, failure = pcall(function()
                local probe = assert(bounds.object(assert(funcs.call("bee.harness.binding:locate_probe",
                    {binding_ref = "bee.drivers.claude.binding:binding", profile_id = "window"}))))
                local result = assert(bounds.object(probe.result))
                test.eq(result.status, "unconfigured")
                local capabilities = assert(bounds.object(result.capabilities))
                local model_capability = assert(bounds.object(capabilities["provider.model"]))
                test.eq(model_capability.supported, true)
                local found = false
                for _, candidate in ipairs(listed(false).items) do
                    if candidate.ref == "bee.driver.claude.profiles:default_window" then
                        test.eq(candidate.status, "ready")
                        found = true
                    end
                end
                test.is_true(found, "installed signed-out interactive driver is hidden")
            end)
            local restore = assert(registry.snapshot()):changes()
            restore:update(original)
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end)
        test.it("leaves PTY authentication to the CLI and probes headless login", function()
            local ref = "bee.drivers.claude.descriptor:cli"
            local original = assert(registry.get(ref))
            local edited = assert(registry.get(ref))
            local data = assert(bounds.object(edited.data))
            data.login_evidence = {command = "fixture login", any_of = {{kind = "auth_status",
                argv = {"--version"}, success_exit_code = 0, timeout_ms = 3000}}}
            local changes = assert(registry.snapshot()):changes()
            changes:update(edited)
            assert(changes:apply())
            local ok, failure = pcall(function()
                local function login(profile: string): Object
                    local probe = assert(bounds.object(assert(funcs.call("bee.harness.binding:locate_probe",
                        {binding_ref = "bee.drivers.claude.binding:binding", profile_id = profile}))))
                    return assert(bounds.object(assert(bounds.object(probe.result)).login))
                end
                test.is_nil(login("window").exists)
                test.eq(login("session").exists, true)
            end)
            local restore = assert(registry.snapshot()):changes()
            restore:update(original)
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end)
        test.it("keeps an existing machine login ready in the default launch home", function()
            local found: Candidate? = nil
            for _, candidate in ipairs(listed(true).items) do
                if candidate.ref == "bee.driver.claude.profiles:default_window" then found = candidate end
            end
            test.not_nil(found)
            if found and found.status ~= "ready" then error(table.concat(found.reasons, "; ")) end
            test.eq(found and found.status, "ready")
            local entry = assert(registry.get("bee.driver.claude.profiles:default_window"))
            local definition = assert(bounds.object(entry.data))
            assert(type(definition.binding_ref) == "string" and type(definition.profile_id) == "string" and type(definition.policy_ref) == "string")
            local request: machine.Request = {thread_id = "catalog-login-thread", action_id = "catalog-login-action",
                attempt_id = "catalog-login-attempt", owner_id = "bee.test.catalog-login", owner_incarnation = 1,
                binding_ref = definition.binding_ref, profile_id = definition.profile_id, policy_ref = definition.policy_ref,
                brief = "", resources = {}, environment = {}}
            local plan, plan_error = machine.plan({
                call = function(target: string, input: unknown): (unknown, string?)
                    local reply, err = funcs.call(target, input)
                    return reply, err and tostring(err) or nil
                end,
                send = function(_target: string, _topic: string, _input: unknown) end,
                self_pid = function(): string return "catalog-login-test" end,
                now_ms = function(): integer return 0 end,
                key = function(): string return "catalog-login-key" end,
            }, request)
            if not plan then error(tostring(plan_error)) end
            test.eq(plan.placement_request.environment_refs.HOME, "bee.env:machine_home")
            test.is_nil(launch_checks.prepare_login_notice(plan.placement_request, "/unused-private-home"))
        end)
        test.it("lists a driver declared by its descriptor, launch definition and policy alone ready, with no hook points", function()
            local namespace = "bee.tests.threads.sessions.solo"
            local descriptor = namespace .. ".descriptor:cli"
            local activation_ref = "bee.harness.launch:harness_activation"
            local original = assert(registry.get(activation_ref))
            local activation = assert(registry.get(activation_ref))
            local activation_data = assert(bounds.object(activation.data))
            local bindings = assert(bounds.array(activation_data.bindings))
            bindings[#bindings + 1] = descriptor
            activation_data.bindings = bindings
            local search = assert(env.get("bee.placement.native.env:placement_path"))
            local fixture_bin = assert(tostring(search):match("([^:]+/harness/bin)"))
            local declared = assert(registry.snapshot()):changes()
            declared:create({id = descriptor, kind = "registry.entry", meta = {type = "bee.driver.cli_descriptor"}, data = {
                schema_revision = "bee.driver.cli-descriptor@4", provider = "solo", executable = "opencode",
                version_probe = {argv = {"--version"}}, configure = "plain", options = {profiles = {"window"}, fields = {}},
                argv_templates = {window = {argv = {}, readiness = "none"}}}})
            declared:create({id = namespace .. ".profiles:window", kind = "registry.entry", meta = {type = "bee.launch_definition"}, data = {
                title = "Solo agent", binding_ref = descriptor, profile_id = "window", default_mode = "window",
                policy_ref = namespace .. ".security:window", workdir_policy = {kind = "declared_resource", resource_ref = "project"}}})
            declared:create({id = namespace .. ".security:window", kind = "registry.entry", meta = {type = "bee.launch_policy"},
                data = {executables = {opencode = fixture_bin .. "/opencode"}}})
            declared:update(activation)
            assert(declared:apply())
            local ok, failure = pcall(function()
                local found: Candidate? = nil
                for _, candidate in ipairs(listed(true).items) do
                    if candidate.ref == namespace .. ".profiles:window" then found = candidate end
                end
                local solo = assert(found, "the declaration-only driver is not listed")
                test.eq(solo.status, "ready", table.concat(solo.reasons, "; "))
                local capabilities = assert(solo.hook_capabilities)
                test.eq(#capabilities, 4)
                for _, capability in ipairs(capabilities) do test.is_false(capability.supported) end
            end)
            local restore = assert(registry.snapshot()):changes()
            restore:delete(descriptor)
            restore:delete(namespace .. ".profiles:window")
            restore:delete(namespace .. ".security:window")
            restore:update(original)
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end)
        local function with_paging_definitions(body: ({string}) -> ())
            local added: {string} = {}
            local declared = assert(registry.snapshot()):changes()
            for index = 1, 36 do
                local data = assert(bounds.object(assert(registry.get("bee.driver.claude.profiles:default_window")).data))
                data.launch_id = "paging-" .. tostring(index)
                data.title = "Paging agent " .. string.format("%02d", index)
                local id = "bee.tests.threads.sessions.paging.profiles:agent_" .. tostring(index)
                declared:create({id = id, kind = "registry.entry", meta = {type = "bee.launch_definition"}, data = data})
                added[#added + 1] = id
            end
            assert(declared:apply())
            local ok, failure = pcall(body, added)
            local restore = assert(registry.snapshot()):changes()
            for _, id in ipairs(added) do restore:delete(id) end
            assert(restore:apply())
            if not ok then error(tostring(failure)) end
        end
        test.it("pages by encoded size so a catalog of many drivers stays under the value bound", function()
            local bound = 65536
            with_paging_definitions(function(added: {string})
                local seen: {[string]: boolean} = {}
                local cursor: string? = nil
                local pages = 0
                local previous_size: integer? = nil
                repeat
                    local page, page_error = catalog.list({kind = "definition", include_unavailable = true, cursor = cursor}, "catalog-test-workspace")
                    if not page then error(page_error and page_error.message or "catalog page unavailable") end
                    -- The previous page took every row that fit: its size plus the
                    -- next row and a separator reaches the bound, within the few
                    -- bytes the cursor and counters change.
                    if previous_size then
                        local next_row = #assert(json.encode(page.items[1]))
                        test.is_true(previous_size + next_row + 1 > bound - 16, "a page stopped short of the value bound")
                    end
                    previous_size = #assert(json.encode(page))
                    test.is_true(previous_size <= bound, "a catalog page exceeds the value bound")
                    for _, candidate in ipairs(page.items) do seen[candidate.ref] = true end
                    pages = pages + 1
                    cursor = page.next
                until cursor == nil or pages > 64
                for _, id in ipairs(added) do test.is_true(seen[id] == true, id .. " is on no page") end
            end)
        end)
        test.it("measures only the candidates a page needs and visits every definition once across hidden rows", function()
            with_paging_definitions(function(added: {string})
                local measurements = point_count.open("bee.test.catalog.measured")
                local function walk(include_unavailable: boolean): ({[string]: integer}, integer)
                    measurements:count()
                    local seen: {[string]: integer} = {}
                    local cursor: string? = nil
                    local pages = 0
                    repeat
                        local page, page_error = catalog.list({kind = "definition", include_unavailable = include_unavailable, cursor = cursor}, "catalog-test-workspace")
                        if not page then error(page_error and page_error.message or "catalog page unavailable") end
                        local measured = measurements:count()
                        test.is_true(measured >= #page.items, "a page returned rows it did not measure")
                        test.is_true(measured <= #page.items + 1 + (include_unavailable and 0 or page.unavailable_count),
                            "a page measured candidates beyond its rows and the one that did not fit")
                        for _, candidate in ipairs(page.items) do
                            seen[candidate.ref] = (seen[candidate.ref] or 0) + 1
                            if not include_unavailable then test.eq(candidate.status, "ready") end
                        end
                        pages = pages + 1
                        cursor = page.next
                    until cursor == nil or pages > 64
                    return seen, pages
                end
                local everything, pages = walk(true)
                test.is_true(pages > 1, "the catalog fits one page")
                for ref, count in pairs(everything) do test.eq(count, 1, ref .. " is on more than one page") end
                for _, id in ipairs(added) do test.eq(everything[id], 1, id .. " is not on exactly one page") end
                local ready = walk(false)
                for ref, count in pairs(ready) do
                    test.eq(count, 1, ref .. " is on more than one page")
                    test.not_nil(everything[ref])
                end
                for _, id in ipairs(added) do test.eq(ready[id], 1, id .. " is hidden or repeated") end
                measurements:close()
            end)
        end)
        test.it("hides unavailable definitions by default and explains them when requested", function()
            local ready = listed(nil)
            local explicitly_ready = listed(false)
            test.eq(#ready.items, #explicitly_ready.items)
            for _, candidate in ipairs(ready.items) do test.eq(candidate.status, "ready") end

            local all = listed(true)
            local claude: Candidate? = nil
            local unavailable = 0
            for _, candidate in ipairs(all.items) do
                if candidate.ref == "bee.driver.claude.profiles:default_window" then claude = candidate end
                if candidate.status ~= "ready" then
                    unavailable = unavailable + 1
                    test.is_true(#candidate.reasons > 0)
                end
            end
            test.not_nil(claude)
            test.eq(all.unavailable_count, unavailable)
            test.is_true(#all.items >= #ready.items)
        end)
    end)
end

return test.run_cases(define_tests)

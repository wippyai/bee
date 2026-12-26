-- MIT. Exercise form input, confirmation and bounded hit regions.
local test = require("test")
local view = require("view")
local editor = require("editor")
local appearance = require("appearance")
local caller = require("caller")
local canonical = require("canonical")
local confirmation = require("confirmation")
local confirmation_fixture = require("confirmation_fixture")
local confirmations = confirmation_fixture.new()
type Object = {[string]: unknown}
local function ok(value: unknown): caller.Reply
    return {ok = true, error = nil, value = value, replayed = false}
end
-- The owner calls the folder and thread choosers make, answered in place.
local calls: {string} = {}
local function ask(target: string, request: Object): caller.Reply
    local approval = confirmation_fixture.ask(confirmations, target, request)
    if approval then return approval end
    calls[#calls + 1] = target
    if target == "bee.node.binding:roots" then return ok({roots = {{root_ref = "bee.env:workspace_root", access = "write"}}}) end
    if target == "bee.node.binding:folders" then
        local path = tostring(request.path)
        local folders = path == "" and {{name = "legacy"}} or {}
        return ok({root_ref = request.root_ref, path = path, access = "write", folders = folders})
    end
    if target == "bee.threads.binding:list" then
        return ok({threads = {{thread_id = "thread-1", title = "Earlier work"}, {thread_id = "bad\27id", title = "x"}}})
    end
    return {ok = false, error = {code = "NOT_FOUND", message = target}, value = nil, replayed = false}
end
local function state(): view.State
    local draft, err = editor.new({schema_revision = "bee.agent-profile@3", name = "Agent", definition_ref = "host:agent", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {system_prompt_append = ""}, bee = {mcp = {{tool = "thread_read", scope = {}}}}}, {options = {}, mcp_tools = {"thread_read"}, instructions = true})
    if not draft then error(tostring(err)) end
    return view.new({workspace_id = "workspace", profile_id = "profile", revision = 1, draft = draft, save_key = "save", remove_key = "remove"}, ask)
end
local function text_state(): view.State
    local draft, err = editor.new({schema_revision = "bee.agent-profile@3", name = "Agent", definition_ref = "host:agent", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {label = "fixture-profile"}, system_prompt_append = "Keep changes small."}, bee = {mcp = {{tool = "thread_read", scope = {}}}}},
        {options = {label = {kind = "text", max_bytes = 64}}, mcp_tools = {"thread_read"}, instructions = true})
    if not draft then error(tostring(err)) end
    return view.new({workspace_id = "workspace", profile_id = "agent", revision = 1, draft = draft,
        fields = {label = {label = "Label", section = "basic", order = 1, group = "behavior"}},
        save_key = "save-agent", remove_key = "remove-agent"}, ask)
end
local function launch_state(workdir: boolean, thread: boolean): view.State
    local draft, err = editor.new({schema_revision = "bee.agent-profile@3", name = "Agent", definition_ref = "host:agent", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {system_prompt_append = ""}, bee = {mcp = {}}}, {options = {}, mcp_tools = {}, instructions = false, workdir = workdir, thread = thread})
    if not draft then error(tostring(err)) end
    return view.new({workspace_id = "workspace", profile_id = "profile", revision = 1, draft = draft, save_key = "save", remove_key = "remove"}, ask)
end
local function consent_state(tools: {{tool: string, scope: unknown}}, requestable: {string}): view.State
    local draft, err = editor.new({schema_revision = "bee.agent-profile@3", name = "Agent", definition_ref = "host:agent", driver_binding_ref = "bee.drivers.codex.binding:binding",
        provider = {system_prompt_append = ""}, requestable = requestable, bee = {mcp = tools}},
        {options = {}, mcp_tools = {"thread_read", "hub_install"}, consent = {hub_install = "bee.hub:library"}, instructions = true})
    if not draft then error(tostring(err)) end
    return view.new({workspace_id = "workspace", profile_id = "profile", revision = 1, draft = draft, save_key = "save", remove_key = "remove",
        traits = {{id = "bee.hub:library", title = "Hub and Library", gated = true}}}, ask)
end
local function plain(state: view.State): string
    return (table.concat(view.draw(120, 45, appearance.defaults(), state).rows, "\n"):gsub("\27%[[0-9;]*m", ""))
end
-- typed is the text a person typed into a form row.
local function typed(value: string) return {value = value, cursor = #value, selected = false, placeholder = "", max_length = 65536, masked = false} end
local function key(name: string, rune: string?)
    return {type = "key", action = "press", key = rune or "", key_type = name, ctrl = false, alt = false, shift = false}
end
local function focus(state: view.State): string
    local shown = view.draw(120, 45, appearance.defaults(), state)
    for _, row in ipairs(shown.rows) do
        local selected = row:gsub("\27%[[0-9;]*m", ""):match("›(.*)")
        if selected then return selected:gsub("^%[[x ]%]%s*", ""):match("^[^:]+") or "" end
    end
    return ""
end
local function select_field(state: view.State, label: string)
    for _ = 1, 24 do
        if focus(state):find(label, 1, true) then return end
        view.input(state, key("tab"), view.draw(120, 45, appearance.defaults(), state))
    end
    error("Profile field is missing: " .. label)
end
local function define_tests()
    test.describe("Agent profile form input", function()
        test.it("selects private home without granting machine home", function()
            local s = state()
            s.fields.advanced = true
            select_field(s, "Native home")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.eq(s.fields.form.draft.placement and s.fields.form.draft.placement.home, "private")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.is_nil(s.fields.form.draft.placement)
        end)
        test.it("toggles dedicated git worktree in Advanced view", function()
            local s = state()
            s.fields.advanced = true
            select_field(s, "Worktree")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.eq(s.fields.form.draft.worktree, "dedicated")
            test.contains(plain(s), "Worktree: Dedicated git worktree")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.is_nil(s.fields.form.draft.worktree)
            test.contains(plain(s), "Worktree: Workspace folder")
        end)
        test.it("reviews container bypass and its reach before saving the profile", function()
            local draft = assert(editor.new({schema_revision = "bee.agent-profile@3", name = "Container Codex",
                definition_ref = "bee.driver.codex.profiles:research_batch", driver_binding_ref = "bee.drivers.codex.binding:binding",
                placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"},
                provider = {options = {sandbox = "danger-full-access", approval_policy = "never", dangerously_bypass_approvals_and_sandbox = true}}, bee = {}},
                {options = {sandbox = {"danger-full-access"}, approval_policy = {"never"}, dangerously_bypass_approvals_and_sandbox = {true}},
                    placements = {"bee.placement.docker.profiles:coding"}, mcp_tools = {}, instructions = false}))
            local prompt = ""
            local s = view.new({workspace_id = "workspace", profile_id = "container", revision = 0, draft = draft, save_key = "save", remove_key = "remove"},
                function(target: string, request: Object): caller.Reply
                    local card = request.prompt
                    if type(card) == "table" then prompt = tostring(card.text) end
                    return ask(target, request)
                end)
            test.is_true(table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n"):find("All allowed", 1, true) ~= nil)
            test.is_nil(view.action(s, "save"))
            for _, phrase in ipairs({"All allowed", "project", "/workspace", "write", "bee-coding", "credentials", "gateway", "codex_login", "codex_api_key"}) do
                test.is_true(prompt:find(phrase, 1, true) ~= nil, phrase .. " is absent from the approval card")
            end
            local rendered = table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n")
            test.is_true(rendered:find("All allowed", 1, true) ~= nil)
            test.is_true(rendered:find("/workspace", 1, true) ~= nil)
            test.eq(view.action(s, "save", "enter"), "save")
        end)
        test.it("keeps provider answers when the host has no accepted transport", function()
            local s = state()
            view.action(s, "advanced")
            select_field(s, "Permission answers")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.eq(s.fields.form.draft.bee.permission_answers, "provider")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.eq(s.fields.form.draft.bee.permission_answers, "provider")
            local rendered = table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n")
            test.is_true(rendered:find("host transport unavailable", 1, true) ~= nil)
        end)
        test.it("offers ask and deny when the host declares an accepted transport", function()
            local s = state()
            s.fields.form.permission_transport = true
            s.fields.form.draft.bee.permission_answers = "provider"
            view.action(s, "advanced")
            select_field(s, "Permission answers")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.eq(s.fields.form.draft.bee.permission_answers, "ask")
            view.input(s, key("enter"), view.draw(120, 45, appearance.defaults(), s))
            test.eq(s.fields.form.draft.bee.permission_answers, "deny")
        end)
        test.it("gives adjacent credential fields distinct visible names", function()
            local s: view.State = state()
            s.fields.form.credentials = {"custom_login", "custom_api_key"}
            view.action(s, "advanced")
            select_field(s, "Credential custom_login")
            local first = focus(s)
            view.input(s, key("tab"), view.draw(120, 45, appearance.defaults(), s))
            test.neq(focus(s), first)
            test.is_true(focus(s):find("Credential custom_api_key", 1, true) ~= nil)
        end)
        test.it("masks entered credentials and sends them only to credential setup", function()
            local s = state()
            s.fields.form.credentials = {"custom_api_key"}
            s.fields.form.credential_keys = {custom_api_key = true}
            s.fields.form.definition_digest = string.rep("a", 64)
            local entered = "fixture-person-entered-key"
            local stored = false
            s.ask = function(target: string, request: Object): caller.Reply
                test.eq(target, "bee.harness.binding:set_credential")
                test.eq(request.name, "custom_api_key")
                test.eq(request.value, entered)
                test.eq(request.definition_ref, "host:agent")
                test.eq(request.expected_definition_digest, string.rep("a", 64))
                stored = true
                return ok({present = true})
            end
            view.action(s, "advanced")
            local drawn = view.draw(120, 45, appearance.defaults(), s)
            select_field(s, "API key (stored encrypted)")
            view.input(s, {type = "paste", text = entered}, drawn)
            test.eq(assert(s.fields.text["key.custom_api_key"]).value, entered)
            local rendered = table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n")
            test.is_nil((rendered:find(entered, 1, true)))
            test.is_true(rendered:find("API key (stored encrypted)", 1, true) ~= nil)
            local profile = assert(editor.result(s.fields.form.draft))
            test.is_nil((assert(canonical.encode(profile)):find(entered, 1, true)))
            test.eq(view.action(s, "save"), "save")
            test.is_true(stored)
            test.is_nil(s.fields.text["key.custom_api_key"])
            test.eq(s.fields.form.credential_set.custom_api_key, true)
        end)
        test.it("moves past a text field on Enter without inserting text", function()
            local s = state()
            s.fields.form.credentials = {"custom_api_key"}
            s.fields.form.credential_keys = {custom_api_key = true}
            s.fields.form.credential_set = {custom_api_key = false}
            view.action(s, "advanced")
            select_field(s, "API key (stored encrypted)")
            local at = s.selected
            local drawn = view.draw(120, 45, appearance.defaults(), s)
            for _, char in ipairs({"a", "b"}) do
                view.input(s, {type = "key", action = "press", key = char, key_type = "runes", ctrl = false, alt = false, shift = false}, drawn)
            end
            view.input(s, key("enter", "enter"), drawn)
            test.eq(assert(s.fields.text["key.custom_api_key"]).value, "ab")
            test.neq(s.selected, at)
            view.input(s, key("home", "home"), drawn)
            test.eq(assert(s.fields.text["key.custom_api_key"]).value, "ab")
        end)
        test.it("lists the API key row under the provider heading before the credential choices", function()
            local s = state()
            s.fields.form.credentials = {"custom_api_key"}
            s.fields.form.credential_keys = {custom_api_key = true}
            s.fields.form.credential_set = {custom_api_key = false}
            view.action(s, "advanced")
            local rows = view.draw(120, 45, appearance.defaults(), s).rows
            local function at(needle: string): integer
                for index, row in ipairs(rows) do if row:find(needle, 1, true) then return index end end
                return 0
            end
            test.is_true(at("MODEL/PROVIDER") > 0)
            test.is_true(at("API key (stored encrypted)") > at("MODEL/PROVIDER"))
            test.is_true(at("API key (stored encrypted)") < at("Credential custom_api_key"))
        end)
        test.it("labels several API keys by provider and never shows a credential name", function()
            local s = state()
            s.fields.form.credentials = {"pi_anthropic_key", "pi_openai_key"}
            s.fields.form.credential_keys = {pi_anthropic_key = true, pi_openai_key = true}
            s.fields.form.credential_set = {pi_anthropic_key = false, pi_openai_key = true}
            view.action(s, "advanced")
            local rendered = table.concat(view.draw(140, 45, appearance.defaults(), s).rows, "\n")
            test.contains(rendered, "API key (stored encrypted) · anthropic: key not set")
            test.contains(rendered, "API key (stored encrypted) · openai: set")
            for line in rendered:gmatch("[^\n]+") do
                if line:find("API key", 1, true) then test.is_nil((line:find("pi_", 1, true))) end
            end
        end)
        test.it("shows whether an API key is set and clears it when saved empty", function()
            local s = state()
            s.fields.form.credentials = {"custom_api_key"}
            s.fields.form.credential_keys = {custom_api_key = true}
            s.fields.form.credential_set = {custom_api_key = false}
            s.fields.form.definition_digest = string.rep("a", 64)
            local requests: {Object} = {}
            s.ask = function(target: string, request: Object): caller.Reply
                requests[#requests + 1] = request
                return ok({present = false})
            end
            view.action(s, "advanced")
            local function label(): string return table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n") end
            test.is_true(label():find("key not set", 1, true) ~= nil)
            s.fields.form.credential_set.custom_api_key = true
            test.is_true(label():find("API key (stored encrypted): set", 1, true) ~= nil)
            select_field(s, "API key (stored encrypted)")
            view.input(s, {type = "key", action = "press", key = "u", key_type = "rune", ctrl = true, alt = false, shift = false}, view.draw(120, 45, appearance.defaults(), s))
            test.is_true(label():find("will be cleared on save", 1, true) ~= nil)
            test.eq(view.action(s, "save"), "save")
            test.eq(#requests, 1)
            test.eq(requests[1].value, "")
            test.eq(s.fields.form.credential_set.custom_api_key, false)
            test.is_true(label():find("key not set", 1, true) ~= nil)
        end)
        test.it("offers no presentation, budget or stall fields in either view", function()
            local s = state()
            for _, advanced in ipairs({false, true}) do
                s.fields.advanced = advanced
                local rendered = table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n")
                for _, label in ipairs({"Presentation", "Time limit", "Token limit", "Cost limit", "Stall", "When stalled"}) do
                    test.is_nil((rendered:find(label, 1, true)))
                end
            end
            test.eq(view.action(s, "save"), "save")
        end)
        test.it("edits Docker limits with units and preserves unrelated Docker requests", function()
            local s = state()
            s.fields.form.draft._allowed.placements = {"bee.placement.docker.profiles:coding"}
            s.fields.form.draft.placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding", overrides = {user = "1000:1000"}}
            s.fields.text["docker.memory_bytes"] = typed("33554432")
            s.fields.text["docker.pids"] = typed("64")
            view.action(s, "advanced")
            local rendered = table.concat(view.draw(120, 45, appearance.defaults(), s).rows, "\n")
            test.is_true(rendered:find("Docker memory (bytes)", 1, true) ~= nil)
            test.is_false(rendered:find("JSON", 1, true) ~= nil)
            test.eq(view.action(s, "save"), "save")
            local placement = s.fields.form.draft.placement
            local overrides = placement and placement.kind == "docker" and placement.overrides or {}
            local limits = overrides.limits or {}
            test.eq(overrides.user, "1000:1000")
            test.eq(limits.memory_bytes, 33554432)
            test.eq(limits.pids, 64)
            s.fields.text["docker.pids"] = typed("2.5")
            test.is_nil(view.action(s, "save"))
            test.is_true(s.status:find("whole number", 1, true) ~= nil)
            test.eq(limits.pids, 64)
            s.fields.text["docker.memory_bytes"] = typed("")
            s.fields.text["docker.pids"] = typed("")
            test.eq(view.action(s, "save"), "save")
            placement = s.fields.form.draft.placement
            overrides = placement and placement.kind == "docker" and placement.overrides or {}
            test.is_nil(overrides.limits)
            test.eq(overrides.user, "1000:1000")
        end)
        test.it("describes the basic fields that this agent supports", function()
            local shown = view.draw(80, 24, appearance.defaults(), state())
            test.is_nil((shown.rows[1]:find("model", 1, true)))
        end)

        test.it("shows Docker revoke under Advanced at both frame sizes", function()
            local current = state()
            current.fields.form.draft.placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}
            current.fields.advanced = true
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local shown = view.draw(size[1], size[2], appearance.defaults(), current)
                test.contains(shown.rows[math.floor(size[2])], "Revoke Docker access")
            end
            view.action(current, "revoke_docker")
            test.is_true(confirmation.matches(current.confirmation, "docker.revoke"))
        end)

        test.it("confirms a saved Docker home reset before submitting its fenced identity", function()
            local s = state()
            s.fields.form.draft.placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}
            local resets = 0
            s.ask = function(target: string, request: Object): caller.Reply
                local approval = confirmation_fixture.ask(confirmations, target, request)
                if approval then return approval end
                test.eq(target, "bee.harness.binding:call")
                test.eq(request.operation, "reset_home")
                test.eq(request.profile_id, "profile")
                test.eq(request.expected_revision, 1)
                test.eq(request.workspace_id, "workspace")
                resets = resets + 1
                return ok({})
            end
            local drawn = view.draw(100, 24, appearance.defaults(), s)
            test.contains(drawn.rows[24], "Reset agent home")
            view.action(s, "reset_home")
            test.eq(resets, 0)
            view.action(s, "cancel")
            test.eq(resets, 0)
            view.action(s, "reset_home")
            test.eq(view.input(s, key("enter"), drawn), "reload")
            test.eq(resets, 1)
        end)

        test.it("requires confirmation before the person revokes Docker access", function()
            local s = state()
            local before = #confirmations.decisions
            local withdrawals = confirmations.withdrawals
            s.fields.form.draft.placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}
            local revocations: {Object} = {}
            s.ask = function(target: string, request: Object): caller.Reply
                local approval = confirmation_fixture.ask(confirmations, target, request)
                if approval then return approval end
                test.eq(target, "bee.placement.docker.binding:prepare_environment")
                test.eq(request.revoke, true)
                test.eq(request.workspace_id, "workspace")
                revocations[#revocations + 1] = request; return ok({address = "revoked"})
            end
            view.action(s, "advanced")
            view.action(s, "revoke_docker")
            test.is_true(confirmation.matches(s.confirmation, "docker.revoke"))
            test.eq(#revocations, 0)
            view.action(s, "cancel")
            test.is_false(confirmation.matches(s.confirmation, "docker.revoke"))
            test.eq(#confirmations.decisions, before)
            test.eq(confirmations.withdrawals, withdrawals + 1)
            view.action(s, "revoke_docker")
            local drawn = view.draw(90, 20, appearance.defaults(), s)
            view.input(s, key("enter"), drawn)
            test.eq(#revocations, 1)
            test.eq(#confirmations.decisions, before + 1)
            test.eq(confirmation_fixture.gesture(confirmations, before + 1), "enter")
            view.input(s, key("enter"), drawn)
            test.eq(#confirmations.decisions, before + 1)
            test.eq(#revocations, 1)
            test.is_true(s.status:find("revoked", 1, true) ~= nil)
        end)
        test.it("decodes owner replies only when their exact result shape is consistent", function()
            local success = caller.decode({ok = true, value = false, replayed = false})
            test.not_nil(success)
            test.is_true(success ~= nil and success.ok)

            local refusal = caller.decode({ok = false, value = nil, error = {code = "DENIED", message = "revoked"}})
            test.not_nil(refusal)
            test.is_true(refusal ~= nil and not refusal.ok)
            local retryable = caller.decode({ok = false, value = nil, error = {code = "BUSY", message = "retry later", retryable = true}})
            test.not_nil(retryable)
            test.is_true(retryable ~= nil and not retryable.ok and retryable.error ~= nil and retryable.error.retryable == true)
            test.is_nil(caller.decode({ok = true, value = {}, error = {code = "DENIED", message = "mixed"}}))
            test.is_nil(caller.decode({ok = true, value = nil}))
            test.is_nil(caller.decode({ok = false, value = {}, error = {code = "DENIED", message = "mixed"}}))
            test.is_nil(caller.decode({ok = false, value = nil, error = {code = 4, message = "bad"}}))
            test.is_nil(caller.decode({ok = false, value = nil, error = {code = "DENIED", message = 4}}))
            test.is_nil(caller.decode({ok = false, value = nil,
                error = {code = "DENIED", message = "bad", unexpected = true}}))
            test.is_nil(caller.decode({ok = false, value = nil, error = {code = "BUSY", message = "retry later", retryable = "yes"}}))
            test.is_nil(caller.decode({ok = true, value = {}, replayed = "yes"}))
            test.is_nil(caller.decode({ok = true, value = {}, unexpected = true}))
        end)
        test.it("picks a folder under an admitted root and an existing thread only where the launch allows them", function()
            local s: view.State = launch_state(true, true)
            view.action(s, "advanced")
            local drawn = view.draw(60, 16, appearance.defaults(), s)
            test.is_true(table.concat(drawn.rows, "\n"):find("Folder: Definition folder", 1, true) ~= nil)
            test.is_true(table.concat(drawn.rows, "\n"):find("Thread: New thread", 1, true) ~= nil)
            for _, hit in ipairs(drawn.hits) do
                if hit.kind == "field" and drawn.rows[hit.y]:find("Folder:", 1, true) then s.selected = hit.index end
            end
            view.input(s, key("enter"), drawn)
            test.not_nil(s.browsing)
            drawn = view.draw(60, 16, appearance.defaults(), s)
            test.is_true(table.concat(drawn.rows, "\n"):find("Workspace root", 1, true) ~= nil)
            view.input(s, key("enter"), drawn)
            view.input(s, key("enter"), drawn)
            test.eq(s.browsing and s.browsing.path, "legacy")
            view.input(s, key("rune", "u"), drawn)
            test.is_nil(s.browsing)
            test.eq(s.fields.form.draft.workdir and s.fields.form.draft.workdir.path, "legacy")
            test.eq(s.fields.form.draft.workdir and s.fields.form.draft.workdir.root_ref, "bee.env:workspace_root")
            drawn = view.draw(60, 16, appearance.defaults(), s)
            for _, hit in ipairs(drawn.hits) do
                if hit.kind == "field" and drawn.rows[hit.y]:find("Thread:", 1, true) then s.selected = hit.index end
            end
            view.input(s, key("enter"), drawn)
            local threads = s.threads
            if not threads then error("thread chooser did not open") end
            test.eq(#threads.items, 2)
            view.input(s, key("down"), drawn)
            view.input(s, key("enter"), drawn)
            test.eq(s.fields.form.draft.thread and s.fields.form.draft.thread.thread_id, "thread-1")
            drawn = view.draw(60, 16, appearance.defaults(), s)
            test.is_true(table.concat(drawn.rows, "\n"):find("Thread: Earlier work", 1, true) ~= nil)
            test.eq(view.action(s, "save"), "save")
            local result = editor.result(s.fields.form.draft)
            test.eq(result and result.workdir and result.workdir.path, "legacy")
            test.eq(result and result.thread and result.thread.thread_id, "thread-1")
            for _, hit in ipairs(drawn.hits) do
                if hit.kind == "field" and drawn.rows[hit.y]:find("Folder:", 1, true) then s.selected = hit.index end
            end
            view.input(s, key("enter"), drawn)
            view.input(s, key("rune", "d"), drawn)
            test.is_nil(s.fields.form.draft.workdir)
            local closed = launch_state(false, false)
            local closed_rows = table.concat(view.draw(60, 16, appearance.defaults(), closed).rows, "\n")
            test.is_nil((closed_rows:find("Folder:", 1, true)))
            test.is_nil((closed_rows:find("Thread:", 1, true)))
        end)
        test.it("edits text, preserves UTF-8 on backspace and prepares a save without I/O", function()
            local s = state()
            view.action(s, "advanced")
            local frame = view.draw(60, 16, appearance.defaults(), s)
            view.input(s, {type = "key", action = "press", key = "u", key_type = "rune", ctrl = true, alt = false, shift = false}, frame)
            view.input(s, {type = "paste", text = "Bee 🐝"}, frame)
            view.input(s, {type = "key", action = "press", key = "", key_type = "backspace", ctrl = false, alt = false, shift = false}, frame)
            test.eq(assert(s.fields.text.name).value, "Bee ")
            view.input(s, {type = "key", action = "press", key = "space", key_type = "space", ctrl = false, alt = false, shift = false}, frame)
            test.eq(assert(s.fields.text.name).value, "Bee  ")
            select_field(s, "System prompt")
            view.input(s, {type = "paste", text = "Use small changes.\nVerify them."}, frame)
            test.eq(view.action(s, "save"), "save")
            test.eq(s.fields.form.draft.provider.system_prompt_append, "Use small changes.\nVerify them.")
            test.is_nil(s.fields.form.pending)
        end)
        test.it("saves no instructions for a driver that declares none", function()
            local draft, err = editor.new({schema_revision = "bee.agent-profile@3", name = "Agent", definition_ref = "host:agent",
                driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {}, bee = {mcp = {}}},
                {options = {}, mcp_tools = {}, instructions = false})
            if not draft then error(tostring(err)) end
            local s = view.new({workspace_id = "workspace", profile_id = "profile", revision = 1, draft = draft, save_key = "save", remove_key = "remove"}, ask)
            test.eq(view.action(s, "save"), "save", tostring(s.status))
            test.is_nil(s.fields.form.draft.provider.system_prompt_append)
        end)
        test.it("requires confirmation for removal and keeps submitted values frozen", function()
            local s = state()
            test.is_nil(view.action(s, "remove"))
            test.is_nil(view.action(s, "save"))
            test.is_nil(view.action(s, "cancel"))
            test.is_false(confirmation.matches(s.confirmation, "profile.remove"))
            view.action(s, "remove")
            local before = #confirmations.decisions
            test.eq(view.input(s, key("enter"), view.draw(90, 20, appearance.defaults(), s)), "remove")
            test.eq(#confirmations.decisions, before + 1)
            test.eq(confirmation_fixture.gesture(confirmations, before + 1), "enter")
            view.input(s, key("enter"), view.draw(90, 20, appearance.defaults(), s))
            test.eq(#confirmations.decisions, before + 1)
            confirmation.cancel(s.confirmation)
            s.fields.form.pending = "save"
            local frame = view.draw(60, 16, appearance.defaults(), s)
            view.input(s, {type = "paste", text = "Cannot append"}, frame)
            test.is_nil(s.fields.text.name)
            test.eq(view.action(s, "save"), "save")
        end)
        test.it("edits a bounded text option from its own value", function()
            local s = text_state()
            view.action(s, "advanced")
            local frame = view.draw(60, 16, appearance.defaults(), s)
            select_field(s, "Label")
            view.input(s, {type = "key", action = "press", key = "", key_type = "backspace",
                ctrl = false, alt = false, shift = false}, frame)
            view.input(s, {type = "paste", text = "h"}, frame)
            view.input(s, {type = "paste", text = string.rep("x", 64)}, frame)
            test.contains(s.status, "exceeds 64 bytes")
            test.eq(assert(s.fields.text["option.label"]).value, "fixture-profilh")
            test.eq(view.action(s, "save"), "save")
            test.eq(s.fields.form.draft.provider.options.label, "fixture-profilh")
            test.eq(s.fields.form.draft.provider.system_prompt_append, "Keep changes small.")
        end)
        test.it("ticks a consent tool together with its trait so the saved profile offers it", function()
            local s = consent_state({{tool = "thread_read", scope = {}}}, {})
            view.action(s, "advanced")
            test.contains(plain(s), "Traits: [off] Hub and Library")
            select_field(s, "Request app installation and removal")
            view.input(s, key("space"), view.draw(120, 45, appearance.defaults(), s))
            local shown = plain(s)
            test.contains(shown, "[x] Request app installation and removal")
            test.contains(shown, "Traits: [requestable] Hub and Library")
            test.eq(view.action(s, "save"), "save", tostring(s.status))
            local saved = assert(editor.result(s.fields.form.draft))
            test.eq(#(saved.requestable or {}), 1)
            test.eq((saved.requestable or {})[1], "bee.hub:library")
        end)
        test.it("refuses to save a consent tool whose trait is off and marks the tool unavailable", function()
            local s = consent_state({{tool = "hub_install", scope = {}}}, {"bee.hub:library"})
            view.action(s, "advanced")
            select_field(s, "Traits")
            view.input(s, key("space"), view.draw(120, 45, appearance.defaults(), s))
            local shown = plain(s)
            test.contains(shown, "Traits: [off] Hub and Library")
            test.contains(shown, "[x] Request app installation and removal · unavailable until Hub and Library is on")
            test.is_nil(view.action(s, "save"))
            test.contains(tostring(s.status), "bee.hub:library")
            test.is_nil(s.fields.form.pending)
            test.contains(plain(s), tostring(s.status))
        end)
        test.it("keeps rows and mouse targets within compact terminal sizes", function()
            for _, size in ipairs({{1, 1}, {12, 4}, {30, 8}, {60, 16}}) do
                local frame = view.draw(size[1], size[2], appearance.defaults(), state())
                test.eq(#frame.rows, size[2])
                for _, hit in ipairs(frame.hits) do
                    test.is_true(hit.x >= 1 and hit.y >= 1 and hit.y <= size[2])
                    test.is_true(hit.width >= 0 and hit.x + hit.width - 1 <= size[1])
                end
            end
        end)
        test.it("hides technical grants until Advanced and preserves help at both sizes", function()
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local s = state()
                s.status = "Name is required"
                local shown = view.draw(size[1], size[2], appearance.defaults(), s)
                local plain = table.concat(shown.rows, "\n"):gsub("\27%[[0-9;]*m", "")
                test.is_nil((plain:find("thread_read", 1, true)))
                test.is_true(plain:find("Advanced", 1, true) ~= nil)
                test.contains(shown.rows[math.floor(size[2])], "Ctrl+S Save")
                test.is_true(shown.rows[math.floor(size[2])]:find("? help", 1, true) ~= nil)
                view.action(s, "advanced")
                plain = table.concat(view.draw(size[1], size[2], appearance.defaults(), s).rows, "\n")
                test.is_true(plain:find("Read conversation history", 1, true) ~= nil)
                test.is_nil((plain:find("thread_read", 1, true)))
            end
        end)
        test.it("shows only actions that the current profile state accepts", function()
            local s = state()
            s.fields.form.pending = "save"
            local pending = view.draw(60, 16, appearance.defaults(), s)
            local actions: {[string]: boolean} = {}
            for _, hit in ipairs(pending.hits) do actions[hit.kind] = true end
            test.is_true(actions.save)
            test.is_nil(actions.remove)
            test.is_true(actions.cancel)
            s.fields.form.pending = nil
            view.action(s, "remove")
            local confirming = view.draw(60, 16, appearance.defaults(), s)
            actions = {}
            for _, hit in ipairs(confirming.hits) do actions[hit.kind] = true end
            test.is_nil(actions.save)
            test.is_true(actions.remove)
            test.is_true(actions.cancel)
            test.is_true(table.concat(confirming.rows, "\n"):find("Confirm", 1, true) ~= nil)
        end)
    end)
end
return test.run_cases(define_tests)

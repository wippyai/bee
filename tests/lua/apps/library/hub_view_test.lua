-- MIT. The Hub package screens scale down without allowing package text to escape the canvas.
local test = require("test")
local tty = require("tty")
local appearance = require("appearance")
local model = require("model")
local view = require("view")
local contents = require("contents")

local CHROME = {tabs = {{kind = "tab_installed", label = "Installed", short = "I"},
    {kind = "tab_shared", label = "Shared", short = "S"}, {kind = "tab_history", label = "History", short = "H"}},
    active = "tab_shared", technical = false}

local function draw(width: integer, height: integer, state: model.State, offset: integer, status: string, reading: boolean?,
    editor: {field: string, buffer: string, name: string?}?, content: contents.State?)
    return view.draw(width, height, appearance.defaults(), state, offset, status, reading, editor, content, CHROME)
end

local function define_tests()
    test.describe("Library package screens", function()
        test.it("reviews only update effects and keeps carried definitions in Details", function()
            for _, policy in ipairs({"none", "up"}) do
                local state = model.new()
                model.select(state, "bee/example")
                model.select_version(state, "2.0.0")
                model.apply_installed(state, {ok = true, replayed = false, value = {modules = {}, roots = {}}})
                model.set_action(state, "update")
                model.set_policy(state, policy)
                model.apply_plan(state, {ok = true, replayed = false, value = {
                    digest = string.rep("a", 64), ready = true, base_revision = 1,
                    modules = {{component = "bee/example", previous_version = "1.0.0", version = "2.0.0", change = "update", entries = 400}},
                    missing = {}, migrations = {{id = "example:already-applied", target_db = "example:db"},
                        {id = "example:new-migration", target_db = "example:db"}},
                    migration_runs = policy == "up" and {{id = "example:new-migration", target_db = "example:db"}} or {},
                    starts = {"example:worker"}, capabilities = {"example:unchanged-policy", "example:changed-policy"},
                    policy_changes = {{id = "example:changed-policy", change = "update", actions = {"read"}, resources = {"example:*"},
                        groups = {"example:readers"}}},
                    other_entries = 397,
                    request = {action = "update", component = "bee/example", version = "2.0.0", parameters = {}, migration_policy = policy},
                }})
                local shown = draw(120, 30, state, 0, "")
                local text = tty.text.plain(table.concat(shown.rows, "\n"))
                test.contains(text, "1.0.0 → 2.0.0")
                test.contains(text, "397 other updated entries")
                test.contains(text, "example:changed-policy")
                test.contains(text, "Groups: example:readers")
                test.is_nil((text:find("example:unchanged-policy", 1, true)))
                test.is_nil((text:find("example:already-applied", 1, true)))
                if policy == "none" then test.contains(text, "None"); test.is_nil((text:find("example:new-migration", 1, true)))
                else test.contains(text, "example:new-migration") end
                local details = false
                for _, button in ipairs(assert(shown.controls).buttons) do
                    if button.kind == "technical" and button.label == "Details" then details = true end
                end
                test.is_true(details)
                local full = tty.text.plain(table.concat(view.draw(120, 40, appearance.defaults(), state, 0, "", false, nil, nil,
                    {tabs = CHROME.tabs, active = CHROME.active, technical = true}).rows, "\n"))
                test.contains(full, "example:already-applied")
                test.contains(full, "example:unchanged-policy")
                test.is_nil(model.confirm(state))
                test.eq(assert(model.confirm_intent(state)).expected_digest, string.rep("a", 64))
            end
        end)
        test.it("lists broad authority in plain groups with each part in Details, and refuses a plan whose list it cannot read", function()
            local function planned(broad: unknown): model.State
                local state = model.new()
                model.select(state, "acme/lib")
                model.select_version(state, "1.0.0")
                model.apply_installed(state, {ok = true, replayed = false, value = {modules = {}, roots = {}}})
                model.set_action(state, "install")
                model.set_policy(state, "up")
                model.apply_plan(state, {ok = true, replayed = false, value = {digest = string.rep("a", 64), ready = true, base_revision = 1,
                    modules = {{component = "acme/lib", version = "1.0.0", change = "install", entries = 1}}, missing = {},
                    migrations = {{id = "acme.data:first", target_db = "bee.gov.grants:database.a"}},
                    databases = {{component = "acme/lib", id = "bee.gov.grants:database.a", migrations = {"acme.data:first"}}},
                    starts = {}, capabilities = {}, policy_changes = {}, broad = broad,
                    request = {action = "install", component = "acme/lib", version = "1.0.0", parameters = {}, migration_policy = "up"}}})
                return state
            end
            local verbs = string.rep("acme.verb, ", 30) .. "acme.last on everything"
            local state = planned({{entry = "acme.lib:rules", kind = "security.policy", power = "allows", of = verbs},
                {entry = "acme.lib:one", kind = "function.lua", power = "self_grant"}, {entry = "acme.lib:two", kind = "library.lua", power = "self_grant"},
                {entry = "acme.lib:one", kind = "function.lua", power = "causes"}})
            local text = tty.text.plain(table.concat(draw(100, 40, state, 0, "").rows, "")):gsub("%s+", "")
            test.contains(text, "BROADAUTHORITYYOUAPPROVECangrantitselfanypermission(2parts)Canreadtherawtextoffailureskeptonthisnode(1part)Isallowed" .. verbs:gsub("%s+", "") .. "(1rule)")
            test.is_nil((text:find("acme.lib:", 1, true)))
            local named = tty.text.plain(table.concat(view.draw(100, 50, appearance.defaults(), state, 0, "", false, nil, nil,
                {tabs = CHROME.tabs, active = CHROME.active, technical = true}).rows, "")):gsub("%s+", "")
            for _, entry in ipairs({"rulesisallowed", "onecangrantitself", "twocangrantitself"}) do test.contains(named, "acme.lib:" .. entry) end
            test.contains(text, "DATAKeepsitsowndatabase,whichstaysafterremoval(1migration)")
            test.contains(text, "acme.data:first→itsowndatabase")
            test.is_nil((text:find("bee.gov.grants:", 1, true)))
            test.contains(named, "bee.gov.grants:database.a")
            local unreadable = planned({count = 1})
            test.is_nil(unreadable.plan)
            test.neq(unreadable.notice, "")
        end)
        test.it("shows registry-protected packages as updates with Bee without update controls", function()
            local state = model.new()
            model.apply_installed(state, {ok = true, replayed = false, value = {roots = {}, modules = {
                {component = "custom/runtime", version = "1.0.0", source = "hub", direct = true, used_by = {},
                    update_reason = "protected boot/installer component cannot be updated independently: custom/runtime; required by custom.boot:runtime"},
            }}})
            model.select(state, "custom/runtime")
            model.apply_details(state, {ok = true, replayed = false, value = {component = "custom/runtime", title = "Runtime",
                description = "", readme = "", versions = {{version = "2.0.0", yanked = false}}, page = 1, total_versions = 1}})
            for _, reading in ipairs({false, true}) do
                local shown = draw(160, 24, state, 0, "", reading)
                test.is_true(table.concat(shown.rows, "\n"):find("updates with Bee", 1, true) ~= nil)
                for _, button in ipairs(assert(shown.controls).buttons) do
                    test.is_false(button.kind == "update" or button.kind == "plan" or button.kind == "uninstall")
                end
            end
            model.set_action(state, "update")
            local intent, problem = model.plan_intent(state)
            test.is_nil(intent)
            test.is_true(tostring(problem):find("required by custom.boot:runtime", 1, true) ~= nil)
        end)
        test.it("makes the complete long failure scrollable in Technical", function()
            local state = model.new()
            state.phase = "plan"
            local reason = "INVALID: " .. string.rep("dependency ", 100) .. "\nreason-end"
            model.apply_plan(state, {ok = false, replayed = false, code = "INVALID", message = reason, value = nil})
            test.is_true(state.notice:find("reason-end", 1, true) ~= nil)
            local shown = view.draw(40, 18, appearance.defaults(), state, 999, state.notice, false, nil, nil,
                {tabs = CHROME.tabs, active = CHROME.active, technical = true, fault = state.notice})
            test.is_true(table.concat(shown.rows, "\n"):find("reason-end", 1, true) ~= nil)
            test.is_true(shown.offset > 0)
        end)
        test.it("uses shared footer controls for configuration at every size", function()
            for _, width in ipairs({12, 27, 40, 80, 160}) do
                local shown = draw(width, 18, model.new(), 0, "Invalid value", false,
                    {field = "configuration", name = "enabled", buffer = "false"})
                test.not_nil(shown.controls)
                if shown.controls then
                    test.eq(#shown.controls.buttons, 2)
                    test.eq(shown.controls.buttons[1].kind, "save_editor")
                    test.eq(shown.controls.buttons[2].kind, "cancel_editor")
                    test.eq(shown.controls.status, "Invalid value")
                end
                for _, hit in ipairs(shown.hits) do test.eq(hit.y, 18) end
                if width >= 40 then
                    test.is_true(shown.rows[18]:find("Enter Save", 1, true) ~= nil)
                    test.is_nil((table.concat(shown.rows, "\n", 1, 17):find("Enter Save", 1, true)))
                end
            end
        end)

        test.it("uses shared actions for governed review and missing plans", function()
            for _, width in ipairs({40, 80, 160}) do
                local state = model.new()
                state.phase = "plan"
                for _, reviewed in ipairs({false, true}) do
                    local shown = view.draw(width, 24, appearance.defaults(), state, 0, "Unavailable", false, nil, nil,
                        {tabs = CHROME.tabs, active = CHROME.active, technical = false,
                            review = reviewed and {{text = "Changes", heading = true}} or nil, ready = true})
                    test.not_nil(shown.controls)
                    if shown.controls then
                        local actions = 0
                        for _, button in ipairs(shown.controls.buttons) do
                            if button.kind == "install_governed" or button.kind == "refresh_plan" or button.kind == "back" then actions = actions + 1 end
                        end
                        test.eq(actions, 2)
                    end
                    for _, hit in ipairs(shown.hits) do
                        if hit.kind == "install_governed" or hit.kind == "refresh_plan" or hit.kind == "back" then test.eq(hit.y, 24) end
                    end
                end
            end
        end)
        test.it("keeps package actions on the footer after a short resize", function()
            local state = model.new()
            model.select(state, "bee/example")
            model.apply_details(state, {ok = true, replayed = false, value = {component = "bee/example", title = "Example",
                description = "Package", readme = "Guide", versions = {{version = "1.0.0", yanked = false}}, page = 1, total_versions = 1}})
            for _, height in ipairs({6, 7, 12, 24}) do
                local shown = draw(160, height, state, 0, "")
                for _, hit in ipairs(shown.hits) do
                    if hit.kind == "install" or hit.kind == "update" or hit.kind == "uninstall" or hit.kind == "plan"
                        or hit.kind == "parameter" or hit.kind == "policy_none" or hit.kind == "policy_up" then
                        test.eq(hit.y, height)
                    end
                end
            end
        end)

        test.it("keeps recovery actions visible when package details cannot load", function()
            local state = model.new()
            state.phase, state.notice = "details", "Hub is unavailable"
            local shown = draw(160, 45, state, 0, state.notice)
            local recovery = false
            for _, hit in ipairs(shown.hits) do
                if hit.kind == "back" or hit.kind == "refresh_details" then recovery = true end
            end
            test.is_true(recovery)
            test.is_true(table.concat(shown.rows, "\n"):find(state.notice, 1, true) ~= nil)
        end)
        test.it("shows the Technical failure on README and Configure screens", function()
            local state = model.new()
            model.select(state, "bee/example")
            model.apply_details(state, {ok = true, replayed = false, value = {component = "bee/example", title = "Example",
                description = "Package", readme = "Guide", versions = {{version = "1.0.0", yanked = false}}, page = 1, total_versions = 1}})
            for _, configuring in ipairs({false, true}) do
                state.requirements_open = configuring
                local shown = view.draw(160, 45, appearance.defaults(), state, 0, "BLOCKED: schema field is missing", true, nil, nil,
                    {tabs = CHROME.tabs, active = CHROME.active, technical = true, fault = "BLOCKED: schema field is missing"})
                test.is_true(table.concat(shown.rows, "\n"):find("Last result: BLOCKED: schema field is missing", 1, true) ~= nil)
                test.is_true(#shown.hits > 3)
            end
        end)

        test.it("advertises Technical on every package phase", function()
            local state = model.new()
            for _, phase in ipairs({"details", "plan", "confirm", "result"}) do
                state.phase = phase
                local shown = draw(160, 45, state, 0, "FAILED: package unavailable")
                test.is_true(table.concat(shown.rows, "\n"):find("T technical", 1, true) ~= nil)
            end
        end)

        test.it("keeps configuration dialogs inside the canvas and captures clicks", function()
            for _, width in ipairs({28, 40, 100}) do
                local frame = draw(width, 18, model.new(), 0, "", false,
                    {field = "parameter_value", name = "example:enabled", buffer = "false"})
                local rendered = table.concat(frame.rows, "\n")
                test.is_true(rendered:find("Configure package", 1, true) ~= nil)
                test.is_true(rendered:find("false", 1, true) ~= nil)
                for _, hit in ipairs(frame.hits) do
                    test.is_true(hit.kind == "save_editor" or hit.kind == "cancel_editor" or hit.kind == "frame_help" or hit.kind == "frame_more")
                    test.eq(hit.y, 18)
                    test.is_true(hit.x + hit.width - 1 <= width and hit.y + hit.height - 1 <= 18)
                end
            end
        end)
        test.it("keeps an active editor visible and modal after a compact resize", function()
            for _, size in ipairs({{1, 1}, {12, 8}, {27, 13}}) do
                local frame = draw(size[1], size[2], model.new(), 0, "", false,
                    {field = "parameter_value", name = "example:enabled", buffer = "false"})
                test.eq(#frame.rows, size[2])
                for _, row in ipairs(frame.rows) do test.eq(tty.text.width(row), size[1]) end
                local rendered = table.concat(frame.rows, "\n")
                if size[1] >= 12 then
                    test.is_true(rendered:find("EDIT", 1, true) ~= nil)
                    test.is_true(rendered:find("false", 1, true) ~= nil)
                end
                for _, hit in ipairs(frame.hits) do
                    test.is_true(hit.kind == "save_editor" or hit.kind == "cancel_editor" or hit.kind == "frame_help" or hit.kind == "frame_more")
                    test.eq(hit.y, size[2])
                    test.is_true(hit.x >= 1 and hit.y >= 1)
                    test.is_true(hit.x + hit.width - 1 <= size[1] and hit.y + hit.height - 1 <= size[2])
                end
            end
        end)
        test.it("keeps package browsing within narrow and short canvases", function()
            local state, content = model.new(), contents.new()
            model.select(state, "bee/example")
            model.apply_details(state, {ok = true, replayed = false, value = {component = "bee/example", title = "Example", description = "Package",
                readme = "Guide", versions = {{version = "1.0.0", yanked = false}}, page = 1, total_versions = 1}})
            contents.start(content, "bee/example", "1.0.0")
            contents.apply(content, "state", {ok = true, replayed = false, value = {component = "bee/example", version = "1.0.0", digest = string.rep("a", 64),
                entries = {{id = "example:main", kind = "function.lua"}}, resources = {}}})
            for _, width in ipairs({1, 12, 40, 100}) do
                for _, height in ipairs({1, 8, 18}) do
                    local frame = draw(width, height, state, 0, "", false, nil, content)
                    test.eq(#frame.rows, height)
                    for _, row in ipairs(frame.rows) do test.eq(tty.text.width(row), width) end
                    for _, hit in ipairs(frame.hits) do test.is_true(hit.x >= 1 and hit.y >= 1 and hit.x + hit.width - 1 <= width and hit.y + hit.height - 1 <= height) end
                end
            end
        end)
        test.it("renders multiline package documentation", function()
            local state = model.new()
            model.select(state, "bee/example")
            model.apply_details(state, {ok = true, code = nil, message = nil, replayed = false, value = {
                component = "bee/example", title = "Example", description = "Package", readme = "# Guide\nUsage instructions\n```lua\n    enabled = false\n```",
                versions = {{version = "1.0.0", yanked = false}}, page = 1, total_versions = 1,
            }})
            local frame = draw(80, 24, state, 0, "", true)
            test.is_true(table.concat(frame.rows, "\n"):find("Usage instructions", 1, true) ~= nil)
            test.is_true(table.concat(frame.rows, "\n"):find("    enabled = false", 1, true) ~= nil)
        end)
        test.it("says why a package README is unavailable and still offers its versions", function()
            local state = model.new()
            model.select(state, "bee/example")
            model.apply_details(state, {ok = true, code = nil, message = nil, replayed = false, value = {
                component = "bee/example", title = "Example", description = "Package", readme = "",
                readme_error = "internal: failed to get readme",
                versions = {{version = "1.0.0", yanked = false}}, page = 1, total_versions = 1,
            }})
            test.eq(state.phase, "details")
            test.eq(state.selected_version, "1.0.0")
            local frame = draw(100, 24, state, 0, "", true)
            test.is_true(table.concat(frame.rows, "\n"):find("README unavailable: internal: failed to get readme", 1, true) ~= nil)
            local retry, configure = false, false
            for _, button in ipairs(assert(frame.controls).buttons) do
                if button.kind == "details" and button.enabled then retry = true end
                if button.kind == "requirements" and button.enabled then configure = true end
            end
            test.is_true(retry)
            test.is_true(configure)
            local _, copies = table.concat(frame.rows, "\n"):gsub("README unavailable", "")
            test.eq(copies, 1)
        end)
        test.it("shows why Update Bee retains a selected component", function()
            local state = model.new()
            model.select(state, "bee/bee")
            model.select_version(state, "2.0.0")
            model.apply_installed(state, {ok = true, replayed = false, value = {modules = {}, roots = {}}})
            model.set_action(state, "update")
            model.apply_plan(state, {ok = true, replayed = false, value = {
                digest = string.rep("a", 64), ready = true, base_revision = 1,
                modules = {{component = "bee/bee", version = "2.0.0", change = "update"},
                    {component = "bee/settings", version = "1.0.0", change = "keep", reason = "pinned by acme/app"}},
                missing = {}, migrations = {}, starts = {}, capabilities = {},
                request = {action = "update", component = "bee/bee", version = "2.0.0", parameters = {}, migration_policy = "none"},
            }})
            local summary = tty.text.plain(table.concat(draw(120, 28, state, 0, "").rows, "\n"))
            test.is_nil((summary:find("pinned by acme/app", 1, true)))
            local drawn = view.draw(120, 28, appearance.defaults(), state, 0, "", false, nil, nil,
                {tabs = CHROME.tabs, active = CHROME.active, technical = true})
            local shown = table.concat(drawn.rows, "\n")
            test.is_true(shown:find("bee/settings", 1, true) ~= nil)
            test.is_true(shown:find("pinned by acme/app", 1, true) ~= nil)
            test.is_nil(model.confirm(state))
            local intent = model.confirm_intent(state)
            test.not_nil(intent)
            if intent then test.eq(intent.expected_digest, string.rep("a", 64)) end
        end)
        test.it("scrolls every change without changing confirmation", function()
            local state = model.new()
            model.select(state, "bee/example")
            model.select_version(state, "1.0.0")
            local modules: {{[string]: unknown}} = {}
            for index = 1, 30 do modules[index] = {change = "install", component = "acme/package" .. tostring(index), version = "1.0.0"} end
            model.apply_plan(state, {ok = true, code = nil, message = nil, replayed = false, value = {
                digest = string.rep("a", 64), ready = true, base_revision = 1, modules = modules, missing = {},
                migrations = {{id = "acme:migrate", target_db = "acme:db"}}, starts = {"acme:service"}, capabilities = {"acme:capability"},
                request = {action = "install", component = "bee/example", version = "1.0.0", parameters = {}, migration_policy = "none"},
            }})
            local first = draw(70, 18, state, 0, "")
            test.is_true(table.concat(first.rows, "\n"):find("acme/package1", 1, true) ~= nil)
            test.is_true(table.concat(first.rows, "\n"):find("acme:capability", 1, true) == nil)
            test.is_nil(model.confirm(state))
            local last = draw(70, 18, state, 999, "")
            test.is_true(table.concat(last.rows, "\n"):find("Applies once", 1, true) ~= nil)
            test.is_true(table.concat(last.rows, "\n"):find("acme:capability", 1, true) ~= nil)
            test.is_true(table.concat(last.rows, "\n"):find("acme:migrate", 1, true) ~= nil)
            test.eq(state.phase, "confirm")
            test.not_nil(model.confirm_intent(state))
        end)
        test.it("shows the plan digest only in the details view", function()
            local state = model.new()
            model.select(state, "bee/example")
            model.select_version(state, "1.0.0")
            model.apply_plan(state, {ok = true, replayed = false, value = {
                digest = string.rep("a", 64), ready = true, base_revision = 1, modules = {}, missing = {},
                migrations = {}, starts = {}, capabilities = {},
                request = {action = "install", component = "bee/example", version = "1.0.0", parameters = {}, migration_policy = "none"},
            }})
            local person = table.concat(draw(100, 24, state, 0, "").rows, "\n")
            test.is_true(person:find("aaaaaaaaaaaa", 1, true) == nil)
            test.is_true(person:find("Changes this package makes", 1, true) ~= nil)
            local technical = table.concat(view.draw(100, 24, appearance.defaults(), state, 0, "", false, nil, nil,
                {tabs = CHROME.tabs, active = CHROME.active, technical = true}).rows, "\n")
            test.is_true(technical:find("Plan aaaaaaaaaaaa", 1, true) ~= nil)
        end)
        test.it("shows a failed operation's whole reason above its state", function()
            local state = model.new()
            local reason = "failed to expand changeset: dependency resolution failed: bee/application@0.1.0-dev: module not found"
            model.apply_result(state, {ok = false, code = "FAILED", message = reason, replayed = false, value = {state = "failed"}})
            local frame = draw(64, 22, state, 0, "")
            local body = ""
            for _, row in ipairs(frame.rows) do
                local plain = row:gsub("\27%[[0-9;]*m", "")
                body = body .. plain:sub(2, 63)
            end
            local status_at = body:find("Not completed: FAILED", 1, true)
            local reason_at = body:find(reason, 1, true)
            local state_at = body:find("State: failed", 1, true)
            test.not_nil(status_at)
            test.not_nil(reason_at)
            test.not_nil(state_at)
            test.is_true(status_at < reason_at and reason_at < state_at)
        end)
        test.it("lists a recorded change's receipt lines and keeps the digest for details", function()
            local state = model.new()
            model.apply_history(state, {ok = true, code = nil, message = nil, replayed = false, value = {
                page = 1, total = 1, page_size = 25, operations = {{digest = string.rep("f", 64), component = "bee/recover", action = "update",
                    state = "recovery_required", message = "migration paused", baseline_revision = 8,
                    request = {action = "update", component = "bee/recover", version = "2.0.0", parameters = {}, migration_policy = "up"},
                    migration_work = {rows = {{id = "bee.recover:01", target_db = "app:db", module = "bee/recover", status = "applied"}}}}},
            }})
            local operation = state.operations[1]
            local person = table.concat(view.receipt_lines(operation, false), "\n")
            test.is_true(person:find("bee/recover", 1, true) ~= nil)
            test.is_true(person:find("migration paused", 1, true) ~= nil)
            test.is_true(person:find("ffffffffffffffff", 1, true) == nil)
            local technical = table.concat(view.receipt_lines(operation, true), "\n")
            test.is_true(technical:find("ffffffffffffffff", 1, true) ~= nil)
            test.is_true(technical:find("bee.recover:01", 1, true) ~= nil)
            test.is_true(technical:find("version 2.0.0", 1, true) ~= nil)
        end)
        test.it("reviews a recovery with the recorded change and no digest until details", function()
            local state = model.new()
            model.apply_history(state, {ok = true, code = nil, message = nil, replayed = false, value = {
                page = 1, total = 1, page_size = 25, operations = {{digest = string.rep("f", 64), component = "bee/recover", action = "update",
                    state = "recovery_required", message = "migration paused", baseline_revision = 8,
                    request = {action = "update", component = "bee/recover", version = "2.0.0", parameters = {}, migration_policy = "up"},
                    migration_work = {rows = {{id = "bee.recover:01", target_db = "app:db", module = "bee/recover", status = "applied"}}}}},
            }})
            local selected, problem = model.select_operation(state, string.rep("f", 64))
            test.not_nil(selected)
            test.is_nil(problem)
            test.is_nil(model.recover(state))
            local review = table.concat(draw(100, 24, state, 0, "").rows, "\n")
            test.is_true(review:find("Finish an interrupted change", 1, true) ~= nil)
            test.is_true(review:find("repeats exactly the recorded change", 1, true) ~= nil)
            test.is_true(review:find("bee.recover:01", 1, true) ~= nil)
            test.is_true(review:find(string.rep("f", 64), 1, true) == nil)
        end)
    end)
end
return test.run_cases(define_tests)

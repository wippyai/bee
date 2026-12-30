-- SPDX-License-Identifier: MIT
local test = require("test")
local tty = require("tty")
local model = require("model")
local governed = require("governed")
local hub = require("hub")
local view = require("view")
local contents = require("contents")
local appearance = require("appearance")

local WORKSPACE = "workspace-destination"
local NODE = "node-destination"
local DIGEST = string.rep("a", 64)
local DIGEST_B = string.rep("b", 64)

local function reply(value: unknown): governed.Reply
    local result = governed.reply({ok = true, value = value})
    if not result then error("valid fixture reply was rejected") end
    return result
end

local function hub_reply(value: unknown): hub.Reply
    return {ok = true, code = nil, message = nil, value = value, replayed = false}
end

local function ui(offset: integer?): view.Ui
    return {offset = offset or 0, status = "", reading = false, editor = nil, content = contents.new()}
end

local function plain(rows: {string}): {string}
    local result: {string} = {}
    for index, row in ipairs(rows) do result[index] = row:gsub("\27%[[0-9;]*m", "") end
    return result
end

-- Every read of the Library answered with nothing.
local function answer(state: model.State)
    test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {}})))
    test.is_true(governed.apply_available(state.governed, reply({owner_node = NODE, versions = {}})))
    hub.apply_history(state.hub, hub_reply({page = 1, total = 0, page_size = 25, operations = {}}))
    hub.apply_installed(state.hub, hub_reply({roots = {}, modules = {}}))
    hub.apply_catalog(state.hub, hub_reply({total = 0, items = {}}))
end

local function fresh(): model.State
    local state = model.new(WORKSPACE)
    state.machines = {["node-laptop"] = "laptop"}
    answer(state)
    return state
end

local function version(slot: string, release: string, owner: string, opts: {[string]: unknown}?): {[string]: unknown}
    local o = opts or {}
    return {
        digest = DIGEST, title = o.title, version_key = "key-" .. slot .. "-" .. release,
        descriptor_digest = DIGEST_B,
        origin = {node = owner, component = "app." .. slot, version = release, maker = o.author or ""},
    }
end

local function install_row(slot: string, release: string, phase: string, source_node: string?, opts: {[string]: unknown}?): {[string]: unknown}
    local row: {[string]: unknown} = {
        workspace = WORKSPACE, slot = slot, generation = 3, phase = phase,
        title = "", version = release, source_node = source_node or NODE, component = "app." .. slot,
        maker = "", follow = false,
    }
    for k, v in pairs(opts or {}) do row[k] = v end
    return row
end

type frame_button = {kind: string, enabled: boolean, primary: boolean?}

local function kinds(hits: {{kind: string}}): {[string]: boolean}
    local found: {[string]: boolean} = {}
    for _, hit in ipairs(hits) do found[hit.kind] = true end
    return found
end

local function define_tests()
    test.describe("Library frame", function()
        test.it("states that a list is empty only once its reads answered", function()
            local state = model.new(WORKSPACE)
            local claims = {installed = "Nothing installed yet", shared = "Nothing is shared with this bee", history = "No history yet"}
            local reading = {installed = "Reading what is installed", shared = "Reading what is shared", history = "Reading history"}
            for _, tab in ipairs({"installed", "shared", "history"}) do
                model.show_tab(state, assert(view.tab_of("tab_" .. tab)))
                local text = table.concat(plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows), "\n")
                test.contains(text, reading[tab])
                test.is_nil((text:find(claims[tab], 1, true)))
                test.is_nil((text:find("0 installed", 1, true)))
                test.is_nil((text:find("0 shared", 1, true)))
            end
            answer(state)
            for _, tab in ipairs({"installed", "shared", "history"}) do
                model.show_tab(state, assert(view.tab_of("tab_" .. tab)))
                test.contains(table.concat(plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows), "\n"), claims[tab])
            end
            hub.apply_history(state.hub, {ok = false, code = "UNAVAILABLE", message = "no history", value = nil, replayed = false})
            local failed = table.concat(plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows), "\n")
            test.contains(failed, "This list could not be read")
            test.is_nil((failed:find(claims.history, 1, true)))
        end)

        test.it("shows an app refusal and its complete next step without Technical", function()
            local state = fresh()
            local remedy = string.rep("repair the reference ", 10) .. "use-owner-operation"
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("dx", "1", "left out", NODE, {
                    problem = {code = "DANGLING_REFERENCE", target = "demo:run", message = "missing target demo:absent", remedy = remedy},
                }),
            }})))
            model.show_tab(state, "installed")
            model.show_version(state, true)
            local screens: {string} = {}
            for offset = 0, 30 do
                local rendered = view.draw(40, 18, appearance.defaults(), state, ui(offset))
                screens[#screens + 1] = table.concat(plain(rendered.rows), "\n")
            end
            local shown = table.concat(screens, "\n"):gsub("%s", "")
            test.is_true(shown:find("demo:absent", 1, true) ~= nil, "refusal: " .. shown:sub(1, 1000))
            test.is_true(shown:find("Next", 1, true) ~= nil)
            test.is_true(shown:find("use-owner-operation", 1, true) ~= nil, "next step: " .. shown:sub(-1000))
            test.is_false(state.governed.technical)
        end)

        test.it("scrolls the entire catalog failure in Technical", function()
            local state = fresh()
            state.governed.technical = true
            state.governed.fault = string.rep("unavailable ", 100) .. "\nreason-end"
            local shown = view.draw(40, 18, appearance.defaults(), state, ui(999))
            test.is_true(table.concat(shown.rows, "\n"):find("reason-end", 1, true) ~= nil)
            test.is_true(shown.offset > 0)
        end)

        test.it("shows an empty list's failure in Technical with available actions", function()
            local state = fresh()
            state.governed.technical, state.governed.fault = true, "UNAVAILABLE: owner call failed"
            state.notice = state.governed.fault
            local shown = view.draw(160, 45, appearance.defaults(), state, ui())
            test.is_true(table.concat(shown.rows, "\n"):find("Last result: UNAVAILABLE: owner call failed", 1, true) ~= nil)
            test.is_true(#shown.hits > 3)
        end)

        test.it("keeps internal workflow words off a shared version's Details until Technical", function()
            local state = fresh()
            test.is_true(governed.apply_available(state.governed, reply({owner_node = NODE,
                versions = {version("tally", "2.0.0", "node-laptop")}})))
            model.show_tab(state, "shared")
            model.show_version(state, true)
            local rendered = table.concat(plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows), "\n")
            for _, internal in ipairs({"Accept", "Reject", "Select", "Prepare", "staged", "Apply", "Recover"}) do
                test.is_false(rendered:find(internal, 1, true) ~= nil, internal)
            end
            test.is_true(rendered:find("Install", 1, true) ~= nil)
            test.is_true(rendered:find("Technical", 1, true) ~= nil)
        end)

        test.it("shows Bee's full version in the Installed table", function()
            local state = fresh()
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "bee/bee", version = "0.2.0-alpha.8", source = "hub", direct = true, used_by = {}}}, roots = {}}))
            local rendered = table.concat(plain(view.draw(100, 18, appearance.defaults(), state, ui()).rows), "\n")
            test.is_true(rendered:find("0.2.0-alpha.8", 1, true) ~= nil)
            test.is_false(rendered:find("…", 1, true) ~= nil)
        end)

        test.it("shows a shared version as shared and never as installed", function()
            local state = fresh()
            test.is_true(governed.apply_available(state.governed, reply({owner_node = NODE,
                versions = {version("tally", "2.0.0", "node-laptop")}})))
            model.show_tab(state, "shared")
            local rendered = table.concat(view.draw(90, 18, appearance.defaults(), state, ui()).rows, "\n")
            test.is_true(rendered:find("Tally", 1, true) ~= nil)
            test.is_true(rendered:find("2.0.0", 1, true) ~= nil)
            test.is_true(rendered:find("Shared", 1, true) ~= nil)
            test.is_true(rendered:find("from laptop", 1, true) ~= nil)
            test.is_true(rendered:find("Installed  ", 1, true) == nil)
            test.is_true(rendered:find("staged", 1, true) == nil)
        end)

        test.it("keeps Help visible at 80 columns and names an empty tab's next action once", function()
            local state = fresh()
            local drawn = view.draw(80, 24, appearance.defaults(), state, ui())
            local rows = plain(drawn.rows)
            test.is_true(rows[1]:find("LIBRARY", 1, true) ~= nil)
            test.is_true(rows[1]:find("0 installed · 0 shared", 1, true) ~= nil)
            test.is_true(rows[2]:find("Installed", 1, true) ~= nil and rows[2]:find("Shared", 1, true) ~= nil and rows[2]:find("History", 1, true) ~= nil)
            test.is_true(rows[4]:find("Nothing installed yet", 1, true) ~= nil)
            test.is_true(rows[5]:find("Install something from Shared", 1, true) ~= nil)
            test.contains(view.draw(160, 24, appearance.defaults(), state, ui()).rows[24], "Tab view · ↑↓ select · Esc close")
            local hinted: {[string]: boolean} = {}
            for _, hint in ipairs(assert(drawn.controls).hints) do hinted[hint.key] = true end
            test.is_true(hinted.Tab and hinted["↑↓"] and hinted.Esc)
            test.is_true(rows[24]:find("? help", 1, true) ~= nil)
            local tabs = 0
            for _, hit in ipairs(drawn.hits) do if view.tab_of(hit.kind) then tabs = tabs + 1 end end
            test.eq(tabs, 3)
        end)

        test.it("offers Install on a shared version and Update on an installed one", function()
            local state = fresh()
            test.is_true(governed.apply_available(state.governed, reply({owner_node = NODE,
                versions = {version("tally", "2.0.0", "node-laptop"), version("todo", "1.0.1", "node-laptop")}})))
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("todo", "1.0.0", "installed", "node-laptop"),
            }})))
            model.show_tab(state, "shared")
            local shared = view.draw(90, 18, appearance.defaults(), state, ui())
            test.is_true(kinds(shared.hits).install)
            model.show_tab(state, "installed")
            local installed = view.draw(90, 18, appearance.defaults(), state, ui())
            local rendered = table.concat(plain(installed.rows), "\n")
            test.is_true(rendered:find("Update available 1.0.1", 1, true) ~= nil)
            test.is_true(rendered:find("from laptop", 1, true) ~= nil)
            test.is_true(kinds(installed.hits).update)
            test.is_false(kinds(installed.hits).install == true)
        end)

        test.it("fills every compact canvas without leaking control text", function()
            local state = fresh()
            state.notice = "unsafe \27[31m notice \7"
            test.is_true(governed.apply_available(state.governed, reply({owner_node = NODE,
                versions = {version("tally", "2.0.0", "node-laptop")}})))
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "acme/app", version = "1.0.0", source = "hub", direct = true, used_by = {}}}, roots = {}}))
            hub.apply_catalog(state.hub, hub_reply({total = 1, items = {
                {component = "userspace/docker", title = "Docker \27[31m", description = "container \7b", latest_version = "0.5.12"}}}))
            for _, tab in ipairs({"installed", "shared", "history"}) do
                model.show_tab(state, tab :: model.Tab)
                for _, width in ipairs({1, 12, 40, 80, 100, 120}) do
                    for _, height in ipairs({1, 3, 8, 24, 36}) do
                        local frame = view.draw(width, height, appearance.defaults(), state, ui())
                        test.eq(#frame.rows, height)
                        for _, row in ipairs(frame.rows) do
                            test.eq(tty.text.width(row), width)
                            test.is_nil((row:find("\27[31m", 1, true)))
                            test.is_nil((row:find("\7", 1, true)))
                        end
                        for _, hit in ipairs(frame.hits) do
                            test.is_true(hit.x >= 1 and hit.y >= 1)
                            test.is_true(hit.x + hit.width - 1 <= width)
                            test.is_true(hit.y + hit.height - 1 <= height)
                        end
                    end
                end
            end
        end)

        test.it("shows an application left out for a missing folder with Recover as its next move", function()
            local state = fresh()
            local reason = "folder cmd/ is missing; restore it or remove the grant"
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("dirmap", "1.0.1", "left out", NODE, {
                    problem = {code = "MISSING_FOLDER", message = reason, remedy = "restore folder cmd/"},
                }),
            }})))
            local rows = model.rows(state, "installed")
            test.eq(rows[1].status, model.STATUS_LEFT_OUT)
            test.eq(rows[1].note, reason)
            model.select(state, rows[1].key)
            model.show_version(state, true)
            local primary = view.actions(state, model.selected_row(state))[1]
            test.eq(primary.kind, "recover")
            test.is_true(primary.primary == true and primary.enabled)
            local text = table.concat(plain(view.draw(140, 30, appearance.defaults(), state, ui()).rows), "\n")
            test.is_true(text:find(reason, 1, true) ~= nil)
            test.is_true(text:find("Once the folder is back", 1, true) ~= nil)
        end)

        test.it("opens an installed application where it can and removes it only with an earlier version", function()
            local state = fresh()
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("notes", "1.0.1", "installed", NODE, {application = "app.notes:main", previous_version = "1.0.0"}),
            }})))
            local function buttons(): {[string]: frame_button}
                local found: {[string]: frame_button} = {}
                for _, button in ipairs(view.actions(state, model.selected_row(state))) do found[button.kind] = button end
                return found
            end
            test.is_false(buttons().launch.enabled)
            state.can_open = true
            local ready = buttons()
            test.is_true(ready.launch.enabled and ready.launch.primary == true)
            test.is_true(ready.remove.enabled and ready.go_back.enabled and ready.open.enabled)
            test.is_true(kinds(view.draw(100, 24, appearance.defaults(), state, ui()).hits).launch)
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("notes", "1.0.1", "installed", NODE, {application = "app.notes:main"}),
            }})))
            local first_version = buttons()
            test.is_true(first_version.remove.enabled)
            test.is_false(first_version.go_back.enabled)
        end)

        test.it("asks before removing, names what goes and what stays, and takes every click", function()
            local state = fresh()
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("notes", "1.0.1", "installed", NODE, {previous_version = "1.0.0"}),
            }})))
            test.is_true(model.ask_remove(state, model.selected_row(state), "back"))
            for _, size in ipairs({{100, 24}, {60, 16}, {30, 12}}) do
                local drawn = view.draw(size[1], size[2], appearance.defaults(), state, ui())
                test.not_nil(drawn.controls)
                if drawn.controls then
                    test.eq(#drawn.controls.buttons, 2)
                    test.eq(drawn.controls.buttons[1].kind, "confirm_remove")
                    test.eq(drawn.controls.buttons[2].kind, "cancel_remove")
                end
                test.eq(#drawn.rows, size[2])
                for _, row in ipairs(drawn.rows) do test.eq(tty.text.width(row), size[1]) end
                for _, hit in ipairs(drawn.hits) do
                    test.is_true(hit.kind == "confirm_remove" or hit.kind == "cancel_remove" or hit.kind == "frame_help" or hit.kind == "frame_more")
                    test.eq(hit.y, size[2])
                    test.is_true(hit.x + hit.width - 1 <= size[1] and hit.y + hit.height - 1 <= size[2])
                end
            end
            local drawn = view.draw(100, 24, appearance.defaults(), state, ui())
            local text = table.concat(plain(drawn.rows), "\n")
            test.is_true(text:find("Go back to Notes 1.0.0?", 1, true) ~= nil)
            test.is_true(text:find("goes back to 1.0.0", 1, true) ~= nil)
            test.is_true(text:find("saved stays", 1, true) ~= nil)
            local found = kinds(drawn.hits)
            test.is_true(found.confirm_remove and found.cancel_remove)
            model.cancel_remove(state)
            test.is_true(model.ask_remove(state, model.selected_row(state), "remove"))
            local removing = table.concat(plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows), "\n")
            test.is_true(removing:find("Remove Notes 1.0.1?", 1, true) ~= nil)
            test.is_true(removing:find("nothing is deleted", 1, true) ~= nil)
            model.cancel_remove(state)
            test.is_false(kinds(view.draw(100, 24, appearance.defaults(), state, ui()).hits).confirm_remove == true)
        end)

        test.it("draws each row's kind and status as glyphs and the platform as one row", function()
            local state = fresh()
            test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {
                install_row("notes", "1.0.1", "installed", NODE, {title = "Notes"}),
                install_row("driver.stub", "0.2.0", "waiting for you", NODE, {title = "Driver stub"}),
            }})))
            local modules: {{[string]: unknown}} = {{component = "bee/bee", version = "0.2.0-dev", source = "hub", direct = true, used_by = {}}}
            for _, name in ipairs({"bootloader", "migration", "security", "terminal", "test"}) do
                modules[#modules + 1] = {component = "wippy/" .. name, version = "1.0.0", source = "hub", direct = false, used_by = {"bee/bee"}}
            end
            hub.apply_installed(state.hub, hub_reply({modules = modules, roots = {}}))
            local text = table.concat(plain(view.draw(120, 36, appearance.defaults(), state, ui()).rows), "\n")
            test.is_true(text:find("▣ Notes", 1, true) ~= nil, text)
            test.is_true(text:find("✓ Installed", 1, true) ~= nil)
            test.is_true(text:find("⌁ Driver stub", 1, true) ~= nil)
            test.is_true(text:find("◷ Waiting for your approval", 1, true) ~= nil)
            test.is_true(text:find("◫ Bee", 1, true) ~= nil)
            test.is_true(text:find("0.2.0-dev", 1, true) ~= nil)
            test.is_true(text:find("built in · 6 packages", 1, true) ~= nil)
            for _, word in ipairs({"wippy/bootloader", "wippy/migration", "wippy/security", "wippy/terminal", "wippy/test", "needed by"}) do
                test.is_true(text:find(word, 1, true) == nil, word)
            end
            test.is_true(model.rows(state, "installed")[3].kind == "platform")
        end)

        test.it("opens the platform on its own screen and never offers to remove it", function()
            local state = fresh()
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "bee/bee", version = "0.2.0-dev", source = "hub", direct = true, used_by = {}},
                {component = "wippy/bootloader", version = "1.0.0", source = "hub", direct = false, used_by = {"bee/bee"}},
                {component = "userspace/editor", version = "1.0.0", source = "hub", direct = true, used_by = {"userspace/suite"}},
                {component = "userspace/calc", version = "1.0.0", source = "hub", direct = true, used_by = {}}}, roots = {}}))
            local function remove_enabled(): boolean
                for _, button in ipairs(view.actions(state, model.selected_row(state))) do
                    if button.kind == "remove" and button.enabled then return true end
                end
                return false
            end
            local rows = model.rows(state, "installed")
            model.select(state, rows[1].key)
            test.is_true(remove_enabled())
            model.select(state, rows[2].key)
            test.is_false(remove_enabled())
            model.select(state, rows[3].key)
            test.eq(rows[3].kind, "platform")
            test.is_false(remove_enabled())
            local primary = view.actions(state, model.selected_row(state))[1]
            test.eq(primary.kind, "platform")
            model.show_platform(state, true)
            test.eq(view.screen(state), "platform")
            local screen = table.concat(plain(view.draw(120, 36, appearance.defaults(), state, ui()).rows), "\n")
            test.is_true(screen:find("LIBRARY  BEE", 1, true) ~= nil)
            test.is_true(screen:find("◫ wippy/bootloader", 1, true) ~= nil)
            test.is_true(screen:find("◫ bee/bee", 1, true) ~= nil)
            test.is_true(screen:find("userspace/calc", 1, true) == nil)
            model.show_platform(state, false)
            test.eq(view.screen(state), "list")
        end)

        test.it("shows a Hub application directly with its description and Install action", function()
            local state = fresh()
            hub.apply_catalog(state.hub, hub_reply({total = 45, items = {
                {component = "example/inbox", title = "Example Inbox", description = "Inbox application", latest_version = "0.1.126", application = true}}}))
            model.show_tab(state, "shared")
            local rows = model.rows(state, "shared")
            test.eq(#rows, 1)
            test.eq(rows[1].kind, "app")
            local primary = view.actions(state, rows[1])[1]
            test.eq(primary.kind, "install")
            local text = table.concat(plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows), "\n")
            test.is_true(text:find("Inbox application", 1, true) ~= nil)
            test.is_true(text:find("0.1.126", 1, true) ~= nil)
            test.is_true(text:find("Example Inbox", 1, true) ~= nil)
        end)

        test.it("opens the package screens inside the Library tabs", function()
            local state = fresh()
            hub.select(state.hub, "bee/example")
            hub.apply_details(state.hub, hub_reply({component = "bee/example", title = "Example", description = "Package",
                readme = "Guide", versions = {{version = "1.0.0", yanked = false}}, page = 1, total_versions = 1}))
            test.eq(view.screen(state), "package")
            local rows = plain(view.draw(100, 24, appearance.defaults(), state, ui()).rows)
            test.is_true(rows[1]:find("LIBRARY  PACKAGE", 1, true) ~= nil)
            test.is_true(rows[2]:find("Installed", 1, true) ~= nil)
            hub.begin_plan(state.hub)
            test.is_true(governed.set_hub_review(state.governed, reply({
                workspace = WORKSPACE, slot = "hub:bee/example", component = "bee/example", version = "1.0.0",
                title = "Example", artifact_digest = DIGEST, ready = true, diagnostics = {},
                migrations = {{id = "app.example:m1", database = "example", ordinal = 1}},
                pending_migrations = 1, capabilities = {}, applications = {"app.example:app"},
            })))
            local review_frame = view.draw(100, 24, appearance.defaults(), state, ui())
            local review_text = table.concat(plain(review_frame.rows), "\n")
            test.is_true(review_text:find("Verdict ready", 1, true) ~= nil)
            test.is_true(review_text:find("pending migrations 1", 1, true) ~= nil)
            test.is_true(kinds(review_frame.hits).install_governed)
        end)
    end)
end

return test.run_cases(define_tests)

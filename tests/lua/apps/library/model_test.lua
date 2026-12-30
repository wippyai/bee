-- SPDX-License-Identifier: MIT
local test = require("test")
local model = require("model")
local governed = require("governed")
local hub = require("hub")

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

local function fresh(): model.State
    local state = model.new(WORKSPACE)
    state.machines = {["node-laptop"] = "laptop"}
    test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = {}})))
    return state
end

local function load(state: model.State, available: {unknown}, installs: {unknown})
    test.is_true(governed.apply_available(state.governed, reply({owner_node = NODE, versions = available})))
    test.is_true(governed.apply_list(state.governed, reply({owner_node = NODE, installs = installs})))
    -- The Hub reads a test has not answered answer with nothing.
    if state.hub.installed_read ~= "ready" then hub.apply_installed(state.hub, hub_reply({roots = {}, modules = {}})) end
    if state.hub.catalog_read ~= "ready" then hub.apply_catalog(state.hub, hub_reply({total = 0, items = {}})) end
end

local function define_tests()
    test.describe("Library model", function()
        test.it("shows following state for a remote source", function()
            local state = fresh()
            local item = install_row("notes", "1.0.1", "installed", "source-bee", {component = "shared/notes", follow = true})
            load(state, {}, {item})
            local row = model.rows(state, "installed")[1]
            test.eq(row.follow_state, "following")
            test.eq(row.component, "shared/notes")
            local lines = model.version_lines(state, row)
            local following = false
            for _, line in ipairs(lines) do
                if line.label == "Updates" and line.value == "Following source" then following = true end
            end
            test.is_true(following)
            item.follow = false
            load(state, {}, {item})
            test.eq(model.rows(state, "installed")[1].follow_state, "off")
        end)

        test.it("speaks only the person-facing status words", function()
            test.eq(model.STATUS_SHARED, "Shared")
            test.eq(model.STATUS_WAITING, "Waiting for your approval")
            test.eq(model.STATUS_INSTALLING, "Installing")
            test.eq(model.STATUS_INSTALLED, "Installed")
            test.eq(model.STATUS_UPDATE, "Update available")
            test.eq(model.STATUS_REPLACED, "Replaced")
            test.eq(model.STATUS_REMOVED, "Removed")
        end)

        test.it("lists an installed application made on this bee", function()
            local state = fresh()
            load(state, {}, {install_row("notes", "1.0.1", "installed")})
            local rows = model.rows(state, "installed")
            test.eq(#rows, 1)
            test.eq(rows[1].name, "Notes")
            test.eq(rows[1].version, "1.0.1")
            test.eq(rows[1].status, "Installed")
            test.eq(rows[1].source, "made on this bee")
            test.eq(model.summary(state), "1 installed · 0 shared")
        end)

        test.it("keeps a governed Hub application in Installed with Hub provenance", function()
            local state = fresh()
            load(state, {}, {install_row("hub:bee/progress", "1.0.0", "installed", NODE, {title = "Progress"})})
            hub.apply_catalog(state.hub, hub_reply({total = 1, items = {
                {component = "bee/progress", title = "Progress", latest_version = "1.0.0", description = "Tasks", type = "application"}}}))
            state.hub_open = true
            local rows = model.rows(state, "installed")
            test.eq(#rows, 1)
            test.eq(rows[1].source, "from Hub")
            test.is_false(rows[1].made_here)
            test.eq(#model.rows(state, "shared"), 0)
            test.eq(model.rows(state, "history")[1].source, "from Hub")
        end)

        test.it("offers the newer shared version of an installed application as an update", function()
            local state = fresh()
            load(state, {version("todo", "1.0.1", "node-laptop"), version("todo", "0.9.0", "node-laptop")},
                {install_row("todo", "1.0.0", "installed", "node-laptop")})
            local rows = model.rows(state, "installed")
            test.eq(#rows, 1)
            test.eq(rows[1].status, "Update available")
            test.eq(rows[1].update, "1.0.1")
            test.eq(rows[1].source, "from laptop")
            test.eq(#model.rows(state, "shared"), 0)
        end)

        test.it("says an install is waiting for approval", function()
            local state = fresh()
            load(state, {version("tally", "1.0.0", "node-laptop")}, {install_row("tally", "1.0.0", "waiting for you", "node-laptop")})
            local rows = model.rows(state, "installed")
            test.eq(#rows, 1)
            test.eq(rows[1].status, "Waiting for your approval")
            test.eq(#model.rows(state, "shared"), 0)
        end)

        test.it("shares a version another bee made as a row from that bee", function()
            local state = fresh()
            load(state, {version("tally", "1.0.0", "node-laptop"), version("tally", "1.1.0", "node-laptop")}, {})
            local rows = model.rows(state, "shared")
            test.eq(#rows, 1)
            test.eq(rows[1].name, "Tally")
            test.eq(rows[1].version, "1.1.0")
            test.eq(rows[1].status, "Shared")
            test.eq(rows[1].source, "from laptop")
            test.eq(model.summary(state), "0 installed · 1 shared")
        end)

        test.it("names a shared version by the title its application declares, as Needs you does", function()
            local state = fresh()
            load(state, {version("hivetasks", "1.0.0", "node-laptop", {title = "Hive Tasks"}), version("tally", "1.0.0", "node-laptop")}, {})
            local names: {string} = {}
            for _, row in ipairs(model.rows(state, "shared")) do names[#names + 1] = row.name end
            table.sort(names)
            test.eq(table.concat(names, ","), "Hive Tasks,Tally")
        end)

        test.it("counts only installed versions in the header", function()
            local state = fresh()
            load(state, {}, {install_row("tally", "1.0.0", "waiting for you", "node-laptop"),
                install_row("notes", "1.0.1", "installed")})
            test.eq(#model.rows(state, "installed"), 2)
            test.eq(model.summary(state), "1 installed · 0 shared")
        end)

        test.it("lists what the person uses and folds Bee's platform into one row", function()
            local state = fresh()
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "bee/bee", version = "0.2.0-dev", source = "hub", direct = true, used_by = {}},
                {component = "wippy/bootloader", version = "1.0.0", source = "hub", direct = false, used_by = {"bee/bee"}},
                {component = "wippy/terminal", version = "1.0.0", source = "hub", direct = false, used_by = {"wippy/bootloader", "bee/bee"}},
                {component = "bee/terminal", version = "0.4.6", source = "builtin", direct = true, used_by = {}},
                {component = "userspace/calc", version = "1.0.0", source = "hub", direct = true, used_by = {}},
                {component = "userspace/lib", version = "1.0.0", source = "hub", direct = false, used_by = {"userspace/calc"}},
                {component = "userspace/shared", version = "1.0.0", source = "hub", direct = false, used_by = {"userspace/calc", "bee/bee"}},
            }, roots = {}}))
            hub.apply_updates(state.hub, hub_reply({modules = {
                {component = "userspace/calc", installed_version = "1.0.0", available_version = "1.2.0", update_available = true}},
                bee_update = {installed_version = "1.0.0", available_version = "1.0.0", update_available = false,
                    needs_new_binary = false, reason = ""}, catalog_error = ""}))
            local rows = model.rows(state, "installed")
            test.eq(#rows, 2)
            test.eq(rows[1].name, "userspace/calc")
            test.eq(rows[1].kind, "package")
            test.eq(rows[1].status, "Update available")
            test.eq(rows[1].update, "1.2.0")
            test.eq(rows[1].source, "from Hub")
            test.is_true(model.can_remove_package(rows[1]))
            test.eq(rows[2].kind, "platform")
            test.eq(rows[2].name, "Bee")
            test.eq(rows[2].version, "0.2.0-dev")
            test.eq(rows[2].source, "built in · 4 packages")
            test.is_false(model.can_remove_package(rows[2]))
            local names: {string} = {}
            for _, row in ipairs(model.platform(state)) do names[#names + 1] = row.name end
            test.eq(table.concat(names, ","), "bee/bee,bee/terminal,wippy/bootloader,wippy/terminal")
        end)

        test.it("names an application by its title and a package by its Hub title once the catalog is known", function()
            local state = fresh()
            load(state, {}, {install_row("notes_app", "1.0.0", "installed", NODE, {title = "Notes"})})
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "userspace/calc", version = "1.0.0", source = "hub", direct = true, used_by = {}}}, roots = {}}))
            test.eq(model.rows(state, "installed")[1].name, "Notes")
            test.eq(model.rows(state, "installed")[2].name, "userspace/calc")
            hub.apply_catalog(state.hub, hub_reply({total = 1, items = {
                {component = "userspace/calc", title = "Calculator", description = "App", latest_version = "1.0.0"}}}))
            test.eq(model.rows(state, "installed")[2].name, "Calculator")
        end)

        test.it("marks a driver and keeps a package other things need out of removal", function()
            local state = fresh()
            load(state, {}, {install_row("driver.stub", "1.0.0", "installed", NODE)})
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "userspace/editor", version = "1.0.0", source = "hub", direct = true, used_by = {"userspace/suite"}}}, roots = {}}))
            local rows = model.rows(state, "installed")
            test.eq(rows[1].kind, "driver")
            test.eq(rows[2].component, "userspace/editor")
            test.is_false(model.can_remove_package(rows[2]))
        end)

        test.it("does not offer an update of Bee that needs a newer binary", function()
            local state = fresh()
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "bee/bee", version = "1.0.0", source = "hub", direct = true, used_by = {}}}, roots = {}}))
            hub.apply_updates(state.hub, hub_reply({modules = {
                {component = "bee/bee", installed_version = "1.0.0", available_version = "1.0.0", update_available = false}},
                bee_update = {installed_version = "1.0.0", available_version = "1.0.0", update_available = false,
                    needs_new_binary = true, reason = "2.0.0 needs a newer Bee binary"}, catalog_error = ""}))
            test.eq(model.rows(state, "installed")[1].status, "Installed")
            test.contains(model.rows(state, "installed")[1].note, "2.0.0 needs a newer Bee binary")
        end)

        test.it("lists Hub applications directly beside hive versions and keeps libraries behind Developer packages", function()
            local state = fresh()
            hub.apply_installed(state.hub, hub_reply({modules = {
                {component = "userspace/calc", version = "1.0.0", source = "hub", direct = true, used_by = {}}}, roots = {}}))
            hub.apply_catalog(state.hub, hub_reply({total = 4, items = {
                {component = "wippy/test", title = "Test Framework", description = "BDD", latest_version = "0.4.19", application = false},
                {component = "userspace/editor", title = "Editor", description = "Text editor app", latest_version = "2.0.0", application = true},
                {component = "userspace/calc", title = "Calculator", description = "Calculator app", latest_version = "1.0.0"},
            }}))
            load(state, {version("tally", "1.0.0", "node-laptop")}, {})
            local rows = model.rows(state, "shared")
            test.eq(#rows, 2)
            test.eq(rows[1].name, "Tally")
            test.eq(rows[2].kind, "app")
            test.eq(rows[2].name, "Editor")
            test.eq(rows[2].note, "Text editor app")
            test.is_true(model.summary(state):find("2 shared", 1, true) ~= nil)
            hub.set_developer_packages(state.hub, true)
            test.eq(#model.rows(state, "shared"), 3)
        end)

        test.it("picks a status glyph and a kind glyph from the one glyph set", function()
            test.eq(model.status_glyph("Installed"), "✓")
            test.eq(model.status_glyph("Update available"), "↑")
            test.eq(model.status_glyph("Waiting for your approval"), "◷")
            test.eq(model.status_glyph("Installing"), "⇣")
            test.eq(model.status_glyph("Removed"), "✗")
            test.eq(model.status_glyph("Replaced"), "↻")
            test.eq(model.status_glyph("Shared"), "⬡")
            test.eq(model.kind_glyph("app"), "▣")
            test.eq(model.kind_glyph("driver"), "⌁")
            test.eq(model.kind_glyph("package"), "◫")
        end)

        test.it("records installs, removals and unfinished work in History", function()
            local state = fresh()
            load(state, {}, {install_row("notes", "1.0.2", "installed"), install_row("old", "1.0.0", "removed")})
            hub.apply_history(state.hub, hub_reply({page = 1, total = 3, page_size = 25, operations = {
                {digest = string.rep("a", 64), component = "acme/app", action = "uninstall", state = "complete", message = "done", baseline_revision = 3},
                {digest = string.rep("b", 64), component = "acme/new", action = "install", state = "complete", message = "done", baseline_revision = 2,
                    request = {action = "install", component = "acme/new", version = "1.4.0", parameters = {}, migration_policy = "none"}},
                {digest = string.rep("c", 64), component = "acme/stuck", action = "update", state = "recovery_required", message = "paused", baseline_revision = 1},
            }}))
            local rows = model.rows(state, "history")
            test.eq(#rows, 5)
            test.eq(rows[1].status, "Installed")
            test.eq(rows[2].status, "Removed")
            test.eq(rows[3].status, "Removed")
            test.eq(rows[4].status, "Installed")
            test.eq(rows[4].version, "1.4.0")
            test.eq(rows[5].status, "Shared")
            test.eq(rows[5].note, "needs to be finished")
        end)

        test.it("keeps a selection through a refresh and moves within the list", function()
            local state = fresh()
            load(state, {version("a", "1.0.0", "node-x"), version("b", "1.0.0", "node-x"), version("c", "1.0.0", "node-x")}, {})
            model.show_tab(state, "shared")
            test.eq(assert(model.selected_row(state)).name, "A")
            model.move(state, 1)
            test.eq(assert(model.selected_row(state)).name, "B")
            model.move(state, 9)
            test.eq(assert(model.selected_row(state)).name, "C")
            load(state, {version("a", "1.0.0", "node-x"), version("b", "1.0.0", "node-x"), version("c", "1.0.0", "node-x")}, {})
            test.eq(assert(model.selected_row(state)).name, "C")
        end)

        test.it("orders dotted versions by their numbers", function()
            test.eq(model.compare("1.10.0", "1.9.0"), 1)
            test.eq(model.compare("1.0", "1.0.0"), 0)
            test.eq(model.compare("2.0.0", "10.0.0"), -1)
            test.eq(model.compare("1.0.0-beta", "1.0.0-alpha"), 1)
        end)

        test.it("names the agent that made a version on this bee and the bee a shared version came from", function()
            local state = fresh()
            load(state, {version("notes", "1.0.1", NODE, {author = "Claude Code"}), version("tally", "1.0.0", "node-laptop")}, {
                install_row("notes", "1.0.1", "installed", NODE, {maker = "Claude Code"}),
                install_row("other", "1.0.0", "installed", NODE)})
            local rows = model.rows(state, "installed")
            test.eq(rows[1].source, "made by Claude Code")
            test.eq(rows[2].source, "made on this bee")
            test.eq(model.rows(state, "shared")[1].source, "from laptop")
            state.machines = {}
            test.eq(model.rows(state, "shared")[1].source, "from another machine")
            state.machines = {["node-laptop"] = "studio"}
            test.eq(model.rows(state, "shared")[1].source, "from studio")
        end)

        test.it("says who made a shared version when it names its agent", function()
            local state = fresh()
            load(state, {version("tally", "1.0.0", "node-laptop", {author = "Codex"})}, {})
            model.show_tab(state, "shared")
            local lines = model.version_lines(state, assert(model.selected_row(state)))
            local made_by = ""
            for _, line in ipairs(lines) do if line.label == "Made by" then made_by = line.value end end
            test.eq(made_by, "Codex")
        end)

        test.it("opens an installed application by its definition and removes it back to the version before", function()
            local state = fresh()
            load(state, {}, {install_row("notes", "1.0.1", "installed", NODE, {
                application = "app.notes:main", previous_version = "1.0.0",
            })})
            local row = model.rows(state, "installed")[1]
            test.eq(row.application, "app.notes:main")
            test.eq(row.baseline, "1.0.0")
            test.is_true(model.can_remove(row) and model.can_go_back(row))
            test.is_true(model.ask_remove(state, row, "back"))
            local removal = assert(state.removal)
            test.eq(removal.app, "notes")
            test.eq(removal.baseline, "1.0.0")
            local said = table.concat(model.removal_lines(removal), "\n")
            test.is_true(said:find("Go back to Notes 1.0.0?", 1, true) ~= nil)
            test.is_true(said:find("goes back to 1.0.0", 1, true) ~= nil)
            test.is_true(said:find("saved stays", 1, true) ~= nil)
            model.cancel_remove(state)
            test.is_nil(state.removal)
            test.is_true(model.ask_remove(state, row))
            local plain_removal = assert(state.removal)
            test.eq(plain_removal.kind, "remove")
            local removing = table.concat(model.removal_lines(plain_removal), "\n")
            test.is_true(removing:find("Remove Notes 1.0.1?", 1, true) ~= nil)
            test.is_true(removing:find("saved in its databases is kept; nothing is deleted", 1, true) ~= nil)
            test.is_true(removing:find("again finds it as it was", 1, true) ~= nil)
        end)

        test.it("removes a first version outright but goes back only to an earlier one, and neither for an install on its way", function()
            local state = fresh()
            load(state, {}, {install_row("notes", "1.0.0", "installed"), install_row("tally", "1.0.0", "waiting for you")})
            local rows = model.rows(state, "installed")
            local by_name: {[string]: model.Row} = {}
            for _, row in ipairs(rows) do by_name[row.name] = row end
            test.is_true(model.can_remove(by_name.Notes))
            test.is_false(model.can_go_back(by_name.Notes))
            test.is_false(model.ask_remove(state, by_name.Notes, "back"))
            test.is_false(model.can_remove(by_name.Tally))
            test.is_false(model.ask_remove(state, by_name.Tally))
            test.is_nil(state.removal)
            test.is_false(model.can_remove(nil))
        end)

        test.it("describes a version in person words and keeps technical words for details", function()
            local state = fresh()
            load(state, {version("tally", "1.0.0", "node-laptop")}, {})
            model.show_tab(state, "shared")
            local row = assert(model.selected_row(state))
            local lines = model.version_lines(state, row)
            test.eq(lines[1].label, "Status")
            test.eq(lines[1].value, "⬡ Shared")
            test.eq(lines[2].value, "from laptop")
            for _, line in ipairs(lines) do
                for _, word in ipairs({"overlay", "staged", "plan", "preflight", "activation", "destination", "artifact", "digest", "descriptor", "receipt"}) do
                    test.is_nil(((line.label .. " " .. line.value):lower():find(word, 1, true)))
                end
            end
        end)
    end)
end

return test.run_cases(define_tests)

-- MIT. The desktop paints like Bee always has: the BEE menu, tabs and the
-- desktop label on the top bar, the wallpaper pattern, rounded windows with
-- their controls, the Start panel under the bar, context menus where the
-- pointer was and the workspace menu at the right.
local test = require("test")
local model = require("model")
local layout = require("layout")
local menu = require("menu")
local render = require("render")
local workspace_menu = require("workspace_menu")
local appearance = require("appearance")
local machines = require("machines")
local display_state = require("display_state")
local actions = require("actions")

local function plain(value: string): string return (string.gsub(value, "\27%[[0-9;]*m", "")) end

local apps_menu: menu.Placement = {id = "sample:apps", title = "Apps", location = "start", order = 10}
local system_menu: menu.Placement = {id = "sample:system", title = "System", location = "start", order = 20}
local desktop_menu: menu.Placement = {id = "sample:desktop", title = "Desktop", location = "desktop", order = 10}
local catalog: {menu.Descriptor} = {
    {definition_id = "sample:settings", title = "Settings", menus = {system_menu, desktop_menu}},
    {definition_id = "sample:terminal", title = "Terminal", menus = {apps_menu}},
    {definition_id = "sample:hidden", title = "Hidden", menus = {}},
}

local function draw(scene: model.Scene, order: {string}, overlays: render.Overlays): {string}
    local frame = render.draw(scene, order, {}, nil, nil, "", "bee · Desktop 1", appearance.defaults(), overlays)
    local rows: {string} = {}
    for index, row in ipairs(frame.rows) do rows[index] = plain(row) end
    return rows
end

local function define_tests()
    test.describe("desktop", function()
        test.it("puts the BEE menu and the desktop label on the top bar", function()
            local rows = draw(model.new(100, 30), {}, {})
            test.eq(#rows, 30)
            test.contains(rows[1], " BEE ▾ ")
            test.contains(rows[1], "bee · Desktop 1 ▾")
        end)

        test.it("paints the wallpaper pattern below the bar", function()
            local rows = draw(model.new(100, 30), {}, {})
            test.contains(table.concat(rows, "\n", 2), "·")
        end)

        test.it("draws a window with rounded corners, its title and controls below the bar", function()
            local scene = model.add(model.new(100, 30), "one", "one", "Terminal")
            local rows = draw(scene, {"one"}, {})
            local win = scene.windows[1]
            local rect = layout.rectangle(scene, win, nil, nil)
            test.is_true(rect.y >= 2)
            test.contains(rows[rect.y], "╭")
            test.contains(rows[rect.y], "Terminal")
            test.contains(rows[rect.y], " − ")
            test.contains(rows[rect.y], " □ ")
            test.contains(rows[rect.y], " × ")
            test.contains(rows[rect.y + rect.height - 1], "╰")
            test.contains(rows[1], "Terminal")
        end)

        test.it("shows apps directly in Start with Bees and Exit", function()
            local rows = draw(model.new(100, 30), {}, {start = {selected = 1, offset = 0}, catalog = catalog})
            local panel = table.concat(rows, "\n", 2, 12)
            test.contains(rows[1], " BEE ▴ ")
            for _, label in ipairs({"Settings", "Terminal", "Bees", "Exit"}) do test.contains(panel, label) end
            test.is_nil((panel:find("Apps", 1, true)))
            test.is_nil((panel:find("System", 1, true)))
        end)

        test.it("orders flat app placements and offers each app once", function()
            local first: menu.Placement = {id = "sample:first", title = "First", location = "start", order = 1}
            local items = menu.items({
                {definition_id = "sample:settings", title = "Settings", menus = {system_menu}},
                {definition_id = "sample:terminal", title = "Terminal", menus = {apps_menu, first}},
                {definition_id = "sample:hidden", title = "Hidden", menus = {}},
            })
            local shown: {string} = {}
            for _, item in ipairs(items) do
                test.is_nil(item.children)
                shown[#shown + 1] = item.label
            end
            test.eq(table.concat(shown, ","), "Terminal,Settings,Bees,Exit")
            local panel = menu.panel(100, 30, items)
            local opened = menu.respond({selected = 1, offset = 0}, panel, items,
                {type = "key", action = "press", key_type = "enter"})
            test.eq(opened.action, "open:sample:terminal")
        end)

        test.it("separates applications, Bees and Exit", function()
            local items = menu.items(catalog)
            test.is_nil(items[1].group)
            test.is_nil(items[2].group)
            test.is_true(items[3].group)
            test.is_true(items[4].group)
            local rows = draw(model.new(100, 30), {}, {start = {selected = 1, offset = 0}, catalog = catalog})
            test.contains(rows[5], "─")
            test.contains(rows[7], "─")
        end)

        test.it("offers the apps placed in the desktop menu, a new desktop and the workspace menu on the desktop's context menu", function()
            local scene = model.new(100, 30)
            local items = menu.entries({selected = 1, offset = 0, kind = "desktop", x = 10, y = 10}, scene, catalog)
            local labels: {string} = {}
            for _, item in ipairs(items) do labels[#labels + 1] = item.label end
            test.eq(labels[1], "Settings")
            test.is_nil((table.concat(labels, ","):find("Terminal", 1, true)))
            test.contains(table.concat(labels, ","), "New desktop")
            test.contains(table.concat(labels, ","), "Bees")
        end)

        test.it("offers the window actions on a window's context menu", function()
            local scene = model.add(model.new(100, 30), "one", "one", "Terminal")
            local items = menu.entries({selected = 1, offset = 0, kind = "window", target = "one", x = 10, y = 10}, scene, catalog)
            local labels: {string} = {}
            for _, item in ipairs(items) do labels[#labels + 1] = item.label end
            local joined = table.concat(labels, ",")
            for _, label in ipairs({"Minimize", "Snap left", "Snap right", "Collapse", "Rename…", "Select text", "Accent", "Close"}) do
                test.contains(joined, label)
            end
            local moves = menu.entries({selected = 1, offset = 0, kind = "window", target = "one", x = 10, y = 10}, scene, catalog,
                {{id = "d2", title = "Desktop 2"}})
            local targets: {string} = {}
            for _, item in ipairs(moves) do
                if item.action == "group:move" then
                    for _, child in ipairs(item.children or {}) do targets[#targets + 1] = child.action end
                end
            end
            test.eq(table.concat(targets, ","), "move:d2")
        end)

        test.it("shows the desktops, marking the shown one, then the folders, marking the one in use, each with its action row", function()
            local desktops: {workspace_menu.Desktop} = {
                {id = "d1", title = "Desktop 1", workspace = "w1", shown = true},
                {id = "d2", title = "Desktop 2", workspace = "w2", shown = true},
            }
            local workspaces: {workspace_menu.Workspace} = {
                {id = "w1", path = "/work/a/bee", label = "bee"},
                {id = "w2", path = "/work/a/site", label = "site"},
            }
            local opened = workspace_menu.new("d2", desktops, workspaces, {d1 = 2}, {"n1"}, "n1")
            local rows = draw(model.new(100, 30), {}, {workspaces = opened})
            local text = table.concat(rows, "\n")
            test.contains(text, " Bees ")
            test.contains(text, "DESKTOPS")
            test.contains(text, "Desktop 1")
            test.contains(text, "2 apps")
            test.contains(text, "other display")
            test.contains(text, "● Desktop 2")
            test.contains(text, "this display")
            test.contains(text, "+ New desktop")
            test.contains(text, "FOLDERS")
            test.contains(text, "✓ site")
            test.contains(text, "/work/a/site")
            test.contains(text, "+ Add folder…")
            test.contains(text, "Shown here · R rename")
            test.is_nil((text:find("NODES", 1, true)))
            test.eq(workspace_menu.describe(desktops, workspaces, "d1"), "Desktop 1 · bee")
            workspace_menu.update(opened, "n1", desktops, workspaces, {d1 = 2}, "d1")
            local updated = table.concat(draw(model.new(100, 30), {}, {workspaces = opened}), "\n")
            test.contains(updated, "● Desktop 1")
        end)

        test.it("marks the desktop the display switched to while the workspace menu is open", function()
            local surface: any = {}
            local state = display_state.new("n1", nil, nil, surface, 100, 30, "d1")
            state.desktops = {{id = "d1", title = "Desktop 1", workspace = "w1", shown = false},
                {id = "d2", title = "Desktop 2", workspace = "w1", shown = true}}
            state.workspaces = {{id = "w1", path = "/work/a/bee", label = "bee"}}
            local opened = workspace_menu.new("d1", state.desktops, state.workspaces, {}, {"n1"}, "n1")
            state.workspaces_open = opened
            actions.show(state, "d2")
            local text = table.concat(draw(model.new(100, 30), {}, {workspaces = opened}), "\n")
            test.contains(text, "● Desktop 2")
            test.is_nil((text:find("other display", 1, true)))
        end)
    end)

    test.describe("workspace menu", function()
        local desktops: {workspace_menu.Desktop} = {
            {id = "d1", title = "One", workspace = "w1", shown = true},
            {id = "d2", title = "Two", workspace = "w1", shown = false},
        }
        local workspaces: {workspace_menu.Workspace} = {
            {id = "w1", path = "/a", label = "a"},
            {id = "w2", path = "/b", label = "b"},
        }
        local function key(name: string): unknown
            if #name == 1 then return {type = "key", key = name, key_type = "runes", action = "press"} end
            return {type = "key", key = name, key_type = name, action = "press"}
        end

        test.it("uses viewport space and shows the selected folder's complete path", function()
            local path = "/work/person/projects/sample-workspace-with-a-deliberately-long-folder-name/long-project-name"
            local opened = workspace_menu.new("d1", {{id = "d1", title = "Sample workspace", workspace = "w1", shown = true}},
                {{id = "w1", path = path, label = "long-project-name"}}, {}, {"n1"}, "n1")
            opened.selected = 3
            test.is_true(workspace_menu.panel(200, 50, opened).width > workspace_menu.panel(120, 40, opened).width)
            local rows = draw(model.new(200, 50), {}, {workspaces = opened})
            local rendered = table.concat(rows, "\n")
            test.contains(rendered, path)
            test.contains(rendered, "Sample workspace")
            for _, hit_size in ipairs({{80, 24}, {120, 40}, {200, 50}}) do
                local panel = workspace_menu.panel(hit_size[1], hit_size[2], opened)
                test.is_true(panel.x >= 1 and panel.x + panel.width - 1 <= hit_size[1])
                test.is_true(panel.y + panel.height - 1 <= hit_size[2])
            end
        end)
        test.it("shows another desktop on Enter", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            workspace_menu.respond(opened, key("down"))
            local response = workspace_menu.respond(opened, key("enter"))
            test.eq(response.switch, "d2")
            test.is_true(response.close)
        end)

        test.it("keeps a desktop another display shows off this display", function()
            local taken: {workspace_menu.Desktop} = {
                {id = "d1", title = "One", workspace = "w1", shown = true},
                {id = "d2", title = "Two", workspace = "w1", shown = true},
            }
            local opened = workspace_menu.new("d1", taken, workspaces, {}, {"n1"}, "n1")
            workspace_menu.respond(opened, key("down"))
            local response = workspace_menu.respond(opened, key("enter"))
            test.is_nil(response.switch)
            test.is_false(response.close)
            test.eq(opened.status, "Two is shown on another display; a desktop shows on one display at a time")
        end)

        test.it("makes the shown desktop work in a chosen folder", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            for _ = 1, 4 do workspace_menu.respond(opened, key("down")) end
            test.eq(workspace_menu.respond(opened, key("enter")).use, "w2")
        end)

        test.it("asks for a new desktop and for a folder to add, by key and from their rows", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            test.is_true(workspace_menu.respond(opened, key("n")).create)
            test.is_true(workspace_menu.respond(opened, key("a")).add)
            for _ = 1, 2 do workspace_menu.respond(opened, key("down")) end
            test.eq(opened.rows[opened.selected].kind, "new_desktop")
            test.is_true(workspace_menu.respond(opened, key("enter")).create)
            workspace_menu.respond(opened, key("end"))
            test.eq(opened.rows[opened.selected].kind, "add_folder")
            test.is_true(workspace_menu.respond(opened, key("enter")).add)
        end)

        test.it("refuses to close the shown desktop and asks to close another", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            test.is_nil(workspace_menu.respond(opened, key("x")).remove)
            workspace_menu.respond(opened, key("down"))
            test.eq((workspace_menu.respond(opened, key("x")).remove or {id = ""}).id, "d2")
        end)

        test.it("browses another node's desktops on the node strip and shows one of them here", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1", "n2"}, "n1")
            workspace_menu.label(opened, "n1", "bee")
            workspace_menu.label(opened, "n2", "site")
            test.eq((opened.rows[opened.selected].desktop or {id = ""}).id, "d1")
            local response = workspace_menu.respond(opened, key("right"))
            test.eq(response.browse, "n2")
            test.is_nil(response.node)
            test.eq(#opened.rows, 0)
            test.eq(opened.status, "Asking site…")
            workspace_menu.update(opened, "n1", desktops, workspaces, {}, "d1")
            test.eq(#opened.rows, 0)
            workspace_menu.update(opened, "n2", {{id = "e1", title = "Remote", workspace = "v1", shown = false}},
                {{id = "v1", path = "/r", label = "r"}}, {e1 = 1}, "d1")
            test.eq((opened.rows[1].desktop or {id = ""}).id, "e1")
            test.is_false(workspace_menu.respond(opened, key("n")).create)
            local text = table.concat(draw(model.new(100, 30), {}, {workspaces = opened}), "\n")
            test.contains(text, " bee ● ")
            test.contains(text, " site ")
            test.contains(text, "Remote")
            test.contains(text, "Enter show here (this display moves to site)")
            local shown = workspace_menu.respond(opened, key("enter"))
            test.eq(shown.node, "n2")
            test.eq(shown.switch, "e1")
            test.is_true(shown.close)
        end)

        test.it("names each node on the strip by its machine and folder, and keeps the node id out of the name", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"bee-a05c59e3", "bee-5f29d1c0"}, "bee-a05c59e3")
            workspace_menu.label(opened, "bee-a05c59e3", "work")
            workspace_menu.label(opened, "bee-5f29d1c0", "work")
            workspace_menu.name_machines(opened, {["bee-a05c59e3"] = "laptop", ["bee-5f29d1c0"] = "studio"})
            local text = table.concat(draw(model.new(100, 30), {}, {workspaces = opened}), "\n")
            test.contains(text, " laptop · work ● ")
            test.contains(text, " studio · work ")
            test.is_nil((text:find("bee-a05c59e3", 1, true)))
            test.is_nil((text:find("bee-5f29d1c0", 1, true)))
            test.eq(workspace_menu.machine_of(opened, "bee-5f29d1c0"), "studio")
        end)

        test.it("tells nodes with one machine and folder apart by number, never by identity", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"bee-a05c59e3", "bee-5f29d1c0"}, "bee-a05c59e3")
            workspace_menu.label(opened, "bee-a05c59e3", "work")
            workspace_menu.label(opened, "bee-5f29d1c0", "work")
            workspace_menu.name_machines(opened, {["bee-a05c59e3"] = "laptop", ["bee-5f29d1c0"] = "laptop"})
            local text = table.concat(draw(model.new(120, 30), {}, {workspaces = opened}), "\n")
            test.contains(text, "laptop · work (1)")
            test.contains(text, "laptop · work (2)")
            test.is_nil((text:find("bee-a05c59e3", 1, true)))
        end)

        test.it("labels the nodes of an upgraded hive by the hostnames its machines advertise", function()
            local ids = {"bee-fed-a", "bee-fed-b", "bee-fed-c"}
            local members = {}
            for index, node in ipairs(ids) do
                members[index] = {id = node, meta = {[machines.ID] = "m" .. tostring(index), [machines.NAME] = "bee-fed-" .. tostring(index)}}
            end
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, ids, ids[1])
            for _, node in ipairs(ids) do workspace_menu.label(opened, node, "work") end
            workspace_menu.name_machines(opened, machines.resolve(members))
            local text = table.concat(draw(model.new(140, 30), {}, {workspaces = opened}), "\n")
            for index = 1, 3 do test.contains(text, "bee-fed-" .. tostring(index) .. " · work") end
            test.is_nil((text:find("work (1)", 1, true)))
        end)

        test.it("asks to rename the machine of the browsed node with M", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1", "n2"}, "n1")
            test.eq(workspace_menu.respond(opened, key("m")).machine, "n1")
            workspace_menu.respond(opened, key("right"))
            test.eq(workspace_menu.respond(opened, key("M")).machine, "n2")
        end)

        test.it("labels a desktop by its machine and folder when the machine is given", function()
            local shown: {workspace_menu.Desktop} = {{id = "d1", title = "Desktop 1", workspace = "w1", shown = true}}
            local folders: {workspace_menu.Workspace} = {{id = "w1", path = "/work", label = "work"}}
            test.eq(workspace_menu.describe(shown, folders, "d1"), "Desktop 1 · work")
            test.eq(workspace_menu.describe(shown, folders, "d1", "studio"), "Desktop 1 · studio · work")
            local lone = {n1 = "studio"}
            local hive = {n1 = "studio", n2 = "attic", n3 = "attic"}
            test.is_nil(workspace_menu.bar_machine(lone, "n1", false))
            test.eq(workspace_menu.bar_machine(lone, "n1", true), "studio")
            test.eq(workspace_menu.bar_machine(hive, "n1", false), "studio")
            test.eq(workspace_menu.bar_machine(hive, "n2", true), "attic")
            test.is_nil(workspace_menu.bar_machine(hive, "client", false))
        end)

        test.it("refuses to show a peer's desktop another display shows and names the rule", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1", "n2"}, "n1")
            workspace_menu.label(opened, "n2", "site")
            workspace_menu.respond(opened, key("right"))
            workspace_menu.update(opened, "n2", {{id = "e1", title = "Remote", workspace = "v1", shown = true}},
                {{id = "v1", path = "/r", label = "r"}}, {}, "d1")
            local refused = workspace_menu.respond(opened, key("enter"))
            test.is_nil(refused.switch)
            test.is_nil(refused.node)
            test.eq(opened.status, "Remote is shown on another display; a desktop shows on one display at a time")
        end)
        test.it("follows nodes that join and leave the hive while it is open", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            test.is_nil(workspace_menu.respond(opened, key("right")).browse)
            workspace_menu.join(opened, "n3")
            workspace_menu.join(opened, "n2")
            workspace_menu.join(opened, "n2")
            test.eq(table.concat(opened.nodes, ","), "n1,n2,n3")
            workspace_menu.label(opened, "n2", "site")
            test.contains(table.concat(draw(model.new(100, 30), {}, {workspaces = opened}), "\n"), " site ")
            test.eq(workspace_menu.respond(opened, key("right")).browse, "n2")
            test.is_true(workspace_menu.leave(opened, "n2"))
            test.eq(table.concat(opened.nodes, ","), "n1,n3")
            test.eq(opened.tab, "n1")
            test.is_false(workspace_menu.leave(opened, "n1"))
            test.eq(table.concat(opened.nodes, ","), "n1,n3")
        end)

        test.it("returns to the shown node's catalog from the strip", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1", "n2"}, "n1")
            workspace_menu.respond(opened, key("right"))
            test.eq(workspace_menu.respond(opened, key("left")).browse, "n1")
        end)

        test.it("matches node strip click hitboxes exactly to rendered tabs including the shown marker", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1", "n2", "n3"}, "n1")
            workspace_menu.label(opened, "n1", "alpha")
            workspace_menu.label(opened, "n2", "beta")
            workspace_menu.label(opened, "n3", "gamma")
            local rows = draw(model.new(100, 30), {}, {workspaces = opened})
            local panel = workspace_menu.panel(100, 30, opened)
            local strip_row = rows[panel.y + 1]
            local alpha_start = assert((strip_row:find(" alpha ● ", 1, true)))
            local beta_start = assert((strip_row:find(" beta ", 1, true)))
            local gamma_start = assert((strip_row:find(" gamma ", 1, true)))
            local alpha_col = tty.text.width(strip_row:sub(1, alpha_start - 1)) + 1
            local beta_col = tty.text.width(strip_row:sub(1, beta_start - 1)) + 1
            local gamma_col = tty.text.width(strip_row:sub(1, gamma_start - 1)) + 1
            test.eq(workspace_menu.tab_at(opened, 100, 30, alpha_col, panel.y + 1), "n1")
            test.eq(workspace_menu.tab_at(opened, 100, 30, alpha_col + 8, panel.y + 1), "n1")
            test.is_nil(workspace_menu.tab_at(opened, 100, 30, beta_col - 1, panel.y + 1))
            test.eq(workspace_menu.tab_at(opened, 100, 30, beta_col, panel.y + 1), "n2")
            test.eq(workspace_menu.tab_at(opened, 100, 30, beta_col + 5, panel.y + 1), "n2")
            test.eq(workspace_menu.tab_at(opened, 100, 30, gamma_col + 6, panel.y + 1), "n3")
        end)

        test.it("asks to forget a selected folder", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            for _ = 1, 4 do workspace_menu.respond(opened, key("down")) end
            test.eq((workspace_menu.respond(opened, key("x")).forget or {id = ""}).id, "w2")
        end)

        test.it("filters desktops and workspaces by search", function()
            local opened = workspace_menu.new("d1", desktops, workspaces, {}, {"n1"}, "n1")
            workspace_menu.respond(opened, key("/"))
            workspace_menu.respond(opened, key("T"))
            workspace_menu.respond(opened, key("w"))
            test.eq(#opened.rows, 1)
            test.eq((opened.rows[1].desktop or {id = ""}).id, "d2")
        end)
    end)
end

local cases = test.run_cases(define_tests)
return {run = function(options: unknown) return cases(options) end}

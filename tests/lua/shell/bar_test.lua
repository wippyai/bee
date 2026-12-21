-- SPDX-License-Identifier: MIT
local test = require("test")
local tty = require("tty")
local model = require("model")
local bar = require("bar")
local render = require("render")
local appearance = require("appearance")

local function native_prefs(): appearance.Preferences
    return {
        theme = {
            id = "native", title = "Native",
            ground = "default", surface = "default", text = "default",
            muted = "default:dim", border = "default", accent = "ansi:6",
            pattern = "default:dim", ok = "ansi:2", warn = "ansi:3", error = "ansi:1",
            on_accent = "default", on_accent_background = "default:reverse",
        },
        background = "solid",
        taskbar = "labels",
    }
end

local function segment_style(row: string, needle: string): string?
    local pos = 1
    while pos <= #row do
        local reset_at, reset_end = row:find("\27%[0m", pos)
        local chunk = reset_at and row:sub(pos, reset_at - 1) or row:sub(pos)
        if tty.text.plain(chunk):find(needle, 1, true) then
            local style_end = 1
            while true do
                local s, e = chunk:find("^\27%[[0-9;]*m", style_end)
                if not s or not e then break end
                style_end = e + 1
            end
            return chunk:sub(1, style_end - 1)
        end
        if not reset_end then break end
        pos = reset_end + 1
    end
    return nil
end

local function check_geometry(frame: bar.Frame, width: integer, known: {[string]: boolean}?)
    local plain = tty.text.plain(frame.text)
    test.eq(tty.text.width(plain), width, "bar width mismatch for width " .. tostring(width))
    local sorted: {bar.TabHit} = {}
    for _, hit in ipairs(frame.hits) do
        test.is_true(hit.width >= 1, "hit width must be positive")
        test.is_true(hit.x >= 1 and hit.x + hit.width - 1 <= width,
            "hit out of bounds at width " .. tostring(width) .. ": x=" .. tostring(hit.x) .. " w=" .. tostring(hit.width))
        if known and hit.action ~= "workspaces" and hit.action ~= "attention" then
            test.is_true(known[hit.id] == true, "unknown hit id: " .. hit.id)
        end
        sorted[#sorted + 1] = hit
    end
    table.sort(sorted, function(a, b) return a.x < b.x end)
    for index = 2, #sorted do
        local prev = sorted[index - 1]
        local curr = sorted[index]
        test.is_true(prev.x + prev.width <= curr.x,
            "overlapping hits at width " .. tostring(width))
    end
end

local function build_scene(width: integer, titles: {string}, focus_index: integer?): (model.Scene, {string}, {[string]: boolean})
    local scene = model.new(width, 24)
    local order: {string} = {}
    local known: {[string]: boolean} = {}
    for index, title in ipairs(titles) do
        local id = "w" .. tostring(index)
        scene = model.add(scene, id, id, title)
        order[#order + 1] = id
        known[id] = true
    end
    if focus_index and focus_index >= 1 and focus_index <= #order then
        scene = model.focus(scene, order[focus_index])
    end
    return scene, order, known
end

local function define_tests()
    test.describe("bar", function()
        test.it("keeps exact width and non-overlapping hits across narrow and wide terminals", function()
            local titles = {"Terminal", "Editor", "Logs", "Browser", "Settings"}
            local alert = {id = "inbox", count = 3, title = "Approve action", approval_id = "a1"}
            for _, width in ipairs({1, 4, 7, 12, 20, 24, 32, 36, 40, 60, 80, 100, 160}) do
                local scene, order, known = build_scene(width, titles, 3)
                local frame = bar.draw(scene, order, "", "Desktop 1", appearance.defaults(), false, alert, true)
                check_geometry(frame, width, known)
                local with_status = bar.draw(scene, order, "Building long status message", "Desktop 1", appearance.defaults(), false, alert, false)
                check_geometry(with_status, width, known)
                if width >= 10 then
                    local plain_bar = bar.draw(scene, order, "", "Desktop 1", appearance.defaults(), false, nil, false)
                    check_geometry(plain_bar, width, known)
                    local focused_hit = false
                    for _, hit in ipairs(plain_bar.hits) do
                        if hit.id == "w3" and hit.action == nil then focused_hit = true end
                    end
                    test.is_true(focused_hit, "focused tab must remain visible at width " .. tostring(width))
                end
            end
        end)

        test.it("keeps fullscreen controls within budget on compact bars with alerts and status", function()
            local scene, order, known = build_scene(36, {"FullApp", "Other"}, 1)
            scene = model.toggle_fullscreen(scene, "w1")
            local alert = {id = "inbox", count = 1, title = "Pending", approval_id = "a1"}
            local frame = bar.draw(scene, order, "Very long status line", "Workspace", appearance.defaults(), false, alert, true)
            check_geometry(frame, 36, known)
            local plain = tty.text.plain(frame.text)
            test.contains(plain, "! 1 Needs you")
            test.contains(plain, "−  ◇  ×")

            local wide, wide_order, wide_known = build_scene(100, {"FullApp", "Other"}, 1)
            wide = model.toggle_fullscreen(wide, "w1")
            local wide_frame = bar.draw(wide, wide_order, "", "Workspace", appearance.defaults(), false, alert, false)
            check_geometry(wide_frame, 100, wide_known)
            local actions: {[string]: bar.TabHit} = {}
            for _, hit in ipairs(wide_frame.hits) do
                if hit.action == "minimize" or hit.action == "fullscreen" or hit.action == "close" then
                    actions[hit.action] = hit
                end
            end
            local wide_plain = tty.text.plain(wide_frame.text)
            for action, glyph in pairs({minimize = "−", fullscreen = "◇", close = "×"}) do
                local hit = actions[action]
                test.not_nil(hit, "missing restore control " .. action)
                test.eq(hit.width, 3)
                test.contains(tty.text.cut(wide_plain, hit.x - 1, hit.x + hit.width - 1), glyph)
            end
        end)

        test.it("distinguishes active tab, keyboard focus, hidden overflow, and alerts on default and native themes", function()
            for _, prefs in ipairs({appearance.defaults(), native_prefs()}) do
                local titles = {"AlphaOne", "BetaTwo", "GammaThree", "DeltaFour", "EpsilonFive"}
                local scene, order, known = build_scene(48, titles, 3)
                local alert = {id = "inbox", count = 2, title = "Approve", approval_id = "a1"}
                local focused = bar.draw(scene, order, "", "Work", prefs, false, alert, true)
                local menu_open = bar.draw(scene, order, "", "Work", prefs, true, alert, false)
                local failed = bar.draw(scene, order, "", "Work", prefs, false,
                    {id = "inbox", count = 0, failed = true, title = "Err", approval_id = "f1"}, true)
                local installed = bar.draw(scene, order, "", "Work", prefs, false,
                    {id = "app", count = 0, installed = true, title = "Ok", approval_id = "i1"}, true)

                check_geometry(focused, 48, known)
                check_geometry(menu_open, 48, known)

                local bee_closed = assert(segment_style(focused.text, "BEE ▾"))
                local bee_open = assert(segment_style(menu_open.text, "BEE ▴"))
                local active_focused = assert(segment_style(focused.text, "GammaThree"))
                local active_unfocused = assert(segment_style(menu_open.text, "GammaThree"))
                local overflow = assert(segment_style(focused.text, "‹"))
                local alert_arrival = assert(segment_style(focused.text, "Needs you"))
                local alert_settled = assert(segment_style(menu_open.text, "Needs you"))
                local err_style = assert(segment_style(failed.text, "Install failed"))
                local ok_style = assert(segment_style(installed.text, "Installed"))

                test.is_true(bee_closed ~= bee_open, prefs.theme.id .. ": bee closed vs open")
                test.is_true(active_focused ~= active_unfocused, prefs.theme.id .. ": active focused vs unfocused")
                test.is_true(active_focused ~= bee_closed, prefs.theme.id .. ": active focused vs bee closed")
                test.is_true(active_focused ~= overflow, prefs.theme.id .. ": active focused vs overflow")
                test.is_true(active_focused ~= alert_arrival, prefs.theme.id .. ": active focused vs alert arrival")
                test.is_true(overflow ~= alert_arrival, prefs.theme.id .. ": overflow vs alert arrival")
                test.is_true(overflow ~= alert_settled, prefs.theme.id .. ": overflow vs alert settled")
                test.is_true(alert_arrival ~= alert_settled, prefs.theme.id .. ": alert arrival vs settled")
                test.is_true(err_style ~= alert_arrival, prefs.theme.id .. ": error vs warn alert")
                test.is_true(ok_style ~= alert_arrival, prefs.theme.id .. ": ok vs warn alert")
            end
        end)

        test.it("shows exact overflow counts and hits across many windows", function()
            local titles: {string} = {}
            for index = 1, 120 do titles[index] = "App" .. tostring(index) end
            for _, focus_index in ipairs({1, 60, 120}) do
                local scene, order, known = build_scene(80, titles, focus_index)
                local with_stale: {string} = {"missing-before"}
                for _, id in ipairs(order) do with_stale[#with_stale + 1] = id end
                with_stale[#with_stale + 1] = "missing-after"

                local frame = bar.draw(scene, with_stale, "", "Desktop 1", appearance.defaults(), false, nil, false)
                check_geometry(frame, 80, known)
                local plain = tty.text.plain(frame.text)
                test.contains(plain, "App" .. tostring(focus_index))

                local has_left = focus_index > 1
                local has_right = focus_index < 120
                if has_left then test.contains(plain, "‹") end
                if has_right then test.contains(plain, "›") end

                local left_hit: bar.TabHit?, right_hit: bar.TabHit?
                for _, hit in ipairs(frame.hits) do
                    local slice = tty.text.cut(plain, hit.x - 1, hit.x + hit.width - 1)
                    if slice:find("‹", 1, true) then left_hit = hit end
                    if slice:find("›", 1, true) then right_hit = hit end
                end
                if has_left then test.not_nil(left_hit) end
                if has_right then test.not_nil(right_hit) end
                if left_hit then
                    local idx = tonumber(left_hit.id:sub(2))
                    test.is_true(idx ~= nil and idx < focus_index)
                end
                if right_hit then
                    local idx = tonumber(right_hit.id:sub(2))
                    test.is_true(idx ~= nil and idx > focus_index)
                end
            end

            local tight_scene, tight_order, tight_known = build_scene(22, {"OneTwoThr", "A", "Tail"}, 1)
            local tight = bar.draw(tight_scene, tight_order, "", "Desktop 1", appearance.defaults(), false, nil, false)
            check_geometry(tight, 22, tight_known)
            test.contains(tty.text.plain(tight.text), " 2›")
        end)

        test.it("never clips wide glyphs or leaks ANSI and control sequences", function()
            local titles = {
                "日本語ターミナル",
                "🚀 Rocket\27[31mRed\27[0m",
                "Bad\27]52;injected\nTab\tName",
            }
            for _, width in ipairs({14, 24, 36, 60, 100}) do
                local scene, order, known = build_scene(width, titles, 1)
                local frame = bar.draw(scene, order, "ok\27[32mgreen\27[0m", "場所\27]52;x", appearance.defaults(), false, nil, false)
                check_geometry(frame, width, known)
                local plain = tty.text.plain(frame.text)
                test.is_nil((plain:find("\27", 1, true)))
                test.is_nil((frame.text:find("\27[31m", 1, true)))
                test.is_nil((frame.text:find("\27[32m", 1, true)))
                test.is_nil((frame.text:find("\27]52", 1, true)))
                test.is_nil((plain:find("[31m", 1, true)))
                test.is_nil((plain:find("\n", 1, true)))
                test.is_nil((plain:find("\t", 1, true)))
                for _, hit in ipairs(frame.hits) do
                    local slice = tty.text.cut(plain, hit.x - 1, hit.x + hit.width - 1)
                    test.eq(tty.text.width(slice), hit.width)
                end
            end
        end)

        test.it("supports icons taskbar mode and preserves empty/mode labels", function()
            local empty_wide = bar.draw(model.new(80, 24), {}, "", "Desktop 1", appearance.defaults(), false, nil, false)
            check_geometry(empty_wide, 80)
            test.contains(tty.text.plain(empty_wide.text), "No applications open · F1 Start")

            local empty_narrow = bar.draw(model.new(32, 24), {}, "", "Desktop 1", appearance.defaults(), false, nil, false)
            check_geometry(empty_narrow, 32)
            test.contains(tty.text.plain(empty_narrow.text), "F1 Start")

            local empty_compact = bar.draw(model.new(28, 24), {}, "", "Desktop 1", appearance.defaults(), false, nil, false)
            check_geometry(empty_compact, 28)

            local prefs = appearance.defaults()
            prefs.taskbar = "icons"
            local scene = model.add(model.new(60, 24), "w1", "w1", "Term", "⌘")
            scene = model.add(scene, "w2", "w2", "Doc", "🚀")
            scene = model.minimize(scene, "w2")
            local frame = bar.draw(scene, {"w1", "w2"}, "", "Desktop 1", prefs, false, nil, false)
            check_geometry(frame, 60, {w1 = true, w2 = true})
            local plain = tty.text.plain(frame.text)
            test.contains(plain, "⌘")
            test.contains(plain, "− ")

            local compact_scene = model.resize_screen(scene, 10, 24)
            local compact = bar.draw(compact_scene, {"w1", "w2"}, "", "Desktop 1", prefs, false, nil, false)
            check_geometry(compact, 10, {w1 = true, w2 = true})
        end)

        test.it("keeps the workspace desktop label untruncated at compact 80 columns", function()
            local scene = model.add(model.new(80, 24), "w1", "w1", "Agents")
            local frame = bar.draw(scene, {"w1"}, "", "Desktop 1 · workspace", appearance.defaults(), false, nil, false)
            check_geometry(frame, 80, {w1 = true})
            local plain = tty.text.plain(frame.text)
            test.contains(plain, "Desktop 1 · workspace ▾")
            test.is_nil((plain:find("…", 1, true)))
        end)

        test.it("sanitizes ANSI escapes in review banners", function()
            local scene = model.add(model.new(100, 24), "agent", "agent", "Worker")
            local shown = render.draw(scene, {"agent"}, {}, nil, nil, "", "Workspace", appearance.defaults(),
                {alert_popup = false, reviews = {agent = {title = "Use\27[31mTool\27[0m\27]52;injected", approval_id = "r1"}}})
            local joined = table.concat(shown.rows, "\n")
            test.is_nil((joined:find("\27[31m", 1, true)))
            test.is_nil((joined:find("\27]52", 1, true)))
            test.contains(tty.text.plain(joined), "Needs you: UseTool")
        end)
    end)
end

return test.run_cases(define_tests)

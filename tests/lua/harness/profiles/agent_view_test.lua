-- MIT.
local test = require("test")
local picker_view = require("picker_view")
local session_view = require("session_view")
local appearance = require("appearance")
local agents = require("agents")
local directory_view = require("directory_view")
local protocol = require("protocol")
local fixtures = require("fixtures")
local message_draft = require("message_draft")
local tty = require("tty")
local frames = require("frames")
type Object = {[string]: unknown}
local function screen(rows: {string}): string return table.concat(rows, "\n") end
local function typed(value: string): message_draft.Draft return message_draft.new(protocol.MAX_INPUT_BYTES, true, value) end
local function conversation(activity: string, turns: {agents.Turn}, ref: string?, evidence: protocol.ActivityEvidence?): agents.Conversation
    local session_ref = ref or "bs:n:w:worker"
    local snapshot = fixtures.fixture_snapshot(session_ref, "Worker", activity, 1, nil, evidence)
    snapshot.provider = "claude"
    return {session = fixtures.fixture_session(snapshot, {}), turns = turns, notice = ""}
end
local function define_tests()
    test.describe("Permission ownership", function()
        test.it("shows all-allowed saved permissions on the session screen", function()
            local conv = conversation("idle", {})
            conv.session.snapshot.effective_profile = {
                schema_revision = "bee.agent-profile@3", name = "All allowed",
                definition_ref = "bee.driver.claude.profiles:default_window", driver_binding_ref = "bee.drivers.claude.binding:binding",
                provider = {permission_mode = "bypassPermissions"}, bee = {},
            }
            conv.details = true
            test.contains(screen(session_view.draw(100, 25, appearance.defaults(), conv, typed(""), "").rows), "All allowed")
        end)
        test.it("reports provider-owned contexts on the session screen", function()
            local conv = conversation("idle", {})
            conv.session.snapshot.provider = "codex"
            conv.session.snapshot.terminal = false
            conv.details = true
            test.contains(screen(session_view.draw(100, 25, appearance.defaults(), conv, typed(""), "").rows), "Provider-owned")
        end)
    end)
    test.describe("Peer session screen", function()
        test.it("shows its bee and disables messaging for list-only access", function()
            local conv = conversation("idle", {})
            conv.node, conv.read_only = "bee-peer", true
            local drawn = session_view.draw(100, 25, appearance.defaults(), conv, typed("hello"), "")
            test.contains(screen(drawn.rows), "another machine")
            test.is_nil((screen(drawn.rows):find("bee-peer", 1, true)))
            test.contains(screen(drawn.rows), "Read-only")
            for _, hit in ipairs(drawn.hits) do test.is_true(hit.kind ~= "send") end
        end)
    end)
    test.describe("Agent picker screen", function()
        local listing: agents.Listing = {items = {
            {ref = "a:claude", kind = "definition", title = "Claude", status = "ready", ready = true, reason = ""},
            {ref = "c:codex", kind = "definition", title = "Codex", status = "missing", ready = false, reason = "codex is not installed"},
        }, unavailable = 1, notes = {}}
        test.it("marks unavailable agents and states their reason when selected", function()
            local drawn = picker_view.draw(120, 20, appearance.defaults(), listing, 2, "", false, true)
            local text = screen(drawn.rows)
            test.is_true(text:find("Codex", 1, true) ~= nil)
            test.is_true(text:find("missing", 1, true) ~= nil)
            test.is_true(text:find("codex is not installed", 1, true) ~= nil)
            local keys: {[string]: boolean} = {}
            for _, hint in ipairs(assert(drawn.controls).hints) do keys[hint.key] = true end
            test.is_true(keys.U == true)
        end)
        test.it("offers the toggle and the unavailable count while they are hidden", function()
            local ready: agents.Listing = {items = {listing.items[1]}, unavailable = 1, notes = {}}
            local drawn = picker_view.draw(120, 20, appearance.defaults(), ready, 1, "", false, false)
            local text = screen(drawn.rows)
            test.is_true(text:find("1 unavailable · U to show", 1, true) ~= nil)
            local keys: {[string]: boolean} = {}
            for _, hint in ipairs(assert(drawn.controls).hints) do keys[hint.key] = true end
            test.is_true(keys.U == true and keys.R == true)
        end)
        test.it("strips terminal controls and offers no launch where nothing can be chosen", function()
            local hostile: agents.Listing = {items = {{ref = "f:p", kind = "definition", title = "Profile\27]52;injected", status = "ready",
                ready = true, reason = ""}}, unavailable = 0, notes = {}}
            local shown = picker_view.draw(40, 10, appearance.defaults(), hostile, 1, "", false, false)
            test.eq(#shown.rows, 10)
            test.is_nil((table.concat(shown.rows):find("\27]52", 1, true)))
            for _, size in ipairs({{20, 3}, {2, 10}}) do
                local small = picker_view.draw(size[1], size[2], appearance.defaults(), hostile, 1, "", false, false)
                test.eq(small.capacity, 0)
                for _, hit in ipairs(small.hits) do
                    test.is_true(hit.kind ~= "open" and hit.kind ~= "headless" and hit.kind ~= "setup" and hit.kind ~= "edit")
                end
            end
            local empty: agents.Listing = {items = {}, unavailable = 0, notes = {}}
            for _, hit in ipairs(picker_view.draw(80, 12, appearance.defaults(), empty, 0, "", false, false).hits) do
                test.is_true(hit.kind ~= "open" and hit.kind ~= "headless" and hit.kind ~= "setup" and hit.kind ~= "edit")
            end
            local loading_rows = picker_view.draw(80, 12, appearance.defaults(), empty, 0, "Loading profiles…", false, false).rows
            local loading = table.concat(loading_rows)
            test.is_true(loading:find("Loading profiles", 1, true) ~= nil)
            test.is_true(loading:find("No profiles are ready", 1, true) == nil)
            test.is_true(loading_rows[2]:find("Loading profiles", 1, true) ~= nil)
            local busy = picker_view.draw(80, 12, appearance.defaults(), hostile, 1, "Opening session…", true, false)
            test.is_true(table.concat(busy.rows):find("Opening session", 1, true) ~= nil)
            for _, hit in ipairs(busy.hits) do
                test.is_true(hit.kind ~= "open" and hit.kind ~= "headless" and hit.kind ~= "new" and hit.kind ~= "edit" and hit.kind ~= "refresh")
            end
        end)
        test.it("keeps key hints in the footer and marks the chosen agent without color", function()
            local two: agents.Listing = {items = {
                {ref = "f:a", kind = "definition", title = "Alpha", status = "ready", ready = true, reason = ""},
                {ref = "f:b", kind = "definition", title = "Beta", status = "ready", ready = true, reason = ""}}, unavailable = 0, notes = {}}
            local drawn = picker_view.draw(120, 24, appearance.defaults(), two, 2, "", false, false)
            local rows: {string} = {}
            for index, row in ipairs(drawn.rows) do rows[index] = row:gsub("\27%[[0-9;]*m", "") end
            test.is_true(rows[1]:find("PROFILES", 1, true) ~= nil and rows[1]:find("2 profiles", 1, true) ~= nil)
            test.eq(rows[2]:sub(1, 7), " Alpha ")
            test.eq(rows[3]:sub(1, #"›"), "›")

            test.contains(rows[24], "Enter Start agent")
            test.is_true(rows[24]:find("/ search", 1, true) ~= nil)
            test.is_nil((rows[24]:find("Enter open", 1, true)))
            test.is_true(drawn.controls ~= nil)
            local listed: {[string]: boolean} = {}
            for _, hint in ipairs((assert(drawn.controls)).hints) do listed[hint.key] = true end
            test.is_true(listed["Enter"] and listed["Esc"] and listed["/"])
            local chosen = 0
            for _, hit in ipairs(drawn.hits) do if hit.kind == "choice" and hit.y == 3 then chosen = hit.index end end
            test.eq(chosen, 2)
        end)
        test.it("claims no profiles and no sessions only once they are read", function()
            local profiles = screen(picker_view.draw(120, 20, appearance.defaults(), nil, 0, "", false, false).rows)
            test.is_true(profiles:find("Loading profiles", 1, true) ~= nil)
            test.is_nil((profiles:find("No profiles are ready", 1, true)))
            local sessions = screen(directory_view.draw(120, 20, appearance.defaults(), nil, 0, "", false).rows)
            test.is_true(sessions:find("Loading sessions", 1, true) ~= nil)
            test.is_nil((sessions:find("No sessions yet", 1, true)))
            test.is_nil((sessions:find("0 sessions", 1, true)))
            local none = screen(directory_view.draw(120, 20, appearance.defaults(), {}, 0, "", false).rows)
            test.is_true(none:find("No sessions yet", 1, true) ~= nil and none:find("0 sessions", 1, true) ~= nil)
        end)
        test.it("explains an empty catalog", function()
            local empty: agents.Listing = {items = {}, unavailable = 0, notes = {}}
            local text = screen(picker_view.draw(120, 20, appearance.defaults(), empty, 0, "", false, false).rows)
            test.is_true(text:find("No profiles are ready on this node", 1, true) ~= nil)
        end)
        test.it("shows a saved profile by the person's name beside its driver", function()
            local listing: agents.Listing = {items = {
                {ref = "f:agy", kind = "definition", title = "Antigravity CLI", status = "ready", ready = true, reason = "", driver = "agy"},
                {ref = "p:unsafe", kind = "profile", revision = 1, title = "unsafe agy", status = "ready", ready = true, reason = "", driver = "agy"}}, unavailable = 0, notes = {}}
            local rows = picker_view.draw(120, 20, appearance.defaults(), listing, 2, "", false, false).rows
            test.is_true(rows[3]:find("unsafe agy", 1, true) ~= nil)
            test.is_true(rows[3]:find("agy profile", 1, true) ~= nil)
            test.is_nil((rows[2]:find("profile", 1, true)))
        end)
    end)
    test.describe("Sessions list", function()
        test.it("names each session by its driver and profile in the list, the session header and the sidebar", function()
            test.eq(agents.label("agy", "unsafe agy"), "agy · unsafe agy")
            test.eq(agents.label(nil, "Worker"), "Worker")
            test.eq(agents.label("pi", "fin2"), "pi · fin2")
            test.eq(agents.label("pi", " "), "pi")
            test.eq(agents.label("", "fin2"), "fin2")
            local row = fixtures.fixture_snapshot("bs:n:w:unsafe", "unsafe agy", "idle", 0)
            row.provider = "agy"
            local details = screen(directory_view.details(120, 20, appearance.defaults(), row, nil, "Profile: ink2-pi (revision 3)").rows)
            test.is_true(details:find("Profile: ink2-pi (revision 3)", 1, true) ~= nil)
            local listed = screen(directory_view.draw(120, 20, appearance.defaults(), {row}, 1, "", false).rows)
            test.is_true(listed:find("agy · unsafe agy", 1, true) ~= nil)
            local conv = conversation("idle", {}, "bs:n:w:unsafe")
            conv.session.snapshot.title, conv.session.snapshot.provider = "unsafe agy", "agy"
            local opened = screen(session_view.draw(120, 36, appearance.defaults(), conv, typed(""), "", {row}).rows)
            test.is_true(opened:find("SESSION", 1, true) ~= nil)
            local _, count = opened:gsub("agy · unsafe agy", "")
            test.eq(count, 2)
        end)
        test.it("names a blocked session blocked and never claims it needs the person", function()
            local blocked = fixtures.fixture_snapshot("bs:n:w:blocked", "Uncertain turn", "blocked", 0)
            local shown = screen(directory_view.draw(120, 20, appearance.defaults(), {blocked}, 1, "", false).rows)
            local line = assert(shown:match("[^\n]*Uncertain turn[^\n]*"))
            test.is_nil((line:find("waiting for you", 1, true)))
            test.is_true(line:find("blocked", 1, true) ~= nil)
            local waiting = screen(directory_view.draw(120, 20, appearance.defaults(), {blocked}, 1, "", false, nil, nil, {["bs:n:w:blocked"] = "person"}).rows)
            local waiting_line = assert(waiting:match("[^\n]*Uncertain turn[^\n]*"))
            test.is_true(waiting_line:find("waiting for you", 1, true) ~= nil)
        end)
        test.it("shows runtime tags, queue count, role and last reply clearly in the session list and details", function()
            local worker = fixtures.fixture_snapshot("bs:n:w:docker", "Docker Worker", "working", 2)
            worker.provider = "codex"
            worker.effective_profile = {
                placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"},
                worktree = "dedicated",
                role = "Isolated coding worker",
            }
            worker.last_result = {work = "bw:n:w:1", outcome = "succeeded", summary = "All tests green", at = "2026-12-21T00:00:00Z"}
            local listed = screen(directory_view.draw(140, 20, appearance.defaults(), {worker}, 1, "", false).rows)
            test.contains(listed, "working · 2 queued")
            test.contains(listed, "Docker · worktree · All tests green")
            local details = screen(directory_view.details(120, 24, appearance.defaults(), worker, nil, "Profile: Codex Docker (revision 1)").rows)
            test.contains(details, "Placement: docker (bee.placement.docker.profiles:coding)")
            test.contains(details, "Worktree: dedicated git worktree")
            test.contains(details, "Role: Isolated coding worker")
            test.contains(details, "Last reply: All tests green")
        end)
        test.it("selects another sidebar session on a right click without switching the open session and offers its menu", function()
            local row = fixtures.fixture_snapshot("bs:n:w:other", "Other agent", "idle", 0)
            local conv = conversation("idle", {}, "bs:n:w:unsafe")
            local drawn = session_view.draw(140, 36, appearance.defaults(), conv, typed(""), "", {row})
            local menu = frames.menu()
            frames.render(drawn, menu, appearance.defaults())
            local target: frames.Hit? = nil
            for _, hit in ipairs(drawn.hits) do if hit.kind == "sidebar_session" then target = hit end end
            local hit = assert(target)
            test.eq(hit.key, "bs:n:w:other")
            local pressed, handled = frames.route(menu, {type = "mouse", action = "press", button = "right", x = hit.x + 1, y = hit.y})
            test.is_true(handled)
            local event = assert(pressed)
            local chosen = assert(frames.hit(drawn.hits, assert(event.x), assert(event.y)))
            test.eq(chosen.kind, "sidebar_select")
            test.eq(chosen.key, "bs:n:w:other")
            local again = session_view.draw(140, 36, appearance.defaults(), conv, typed(""), "", {row}, "bs:n:w:other")
            frames.render(again, menu, appearance.defaults())
            local shown = screen(again.rows)
            test.contains(shown, "Delete…")
            test.contains(shown, "Rename…")
            test.contains(tty.text.plain(again.rows[1]), "Worker")
            local marked = ""
            for _, line in ipairs(again.rows) do
                local plain = tty.text.plain(line)
                if plain:sub(1, #"›") == "›" then marked = plain end
            end
            test.contains(marked, "Other agent")
        end)
        test.it("shows the create operation and exact deadline cause as a failed launch", function()
            local cause = 'containers/create: context deadline exceeded: daemon create refused'
            local conv = conversation("idle", {{input = "start Docker session", state = "failed", text = "failed start: " .. cause,
                work = fixtures.fixture_work("bw:docker-start", {})}})
            local shown = screen(session_view.draw(120, 24, appearance.defaults(), conv, typed(""), "").rows)
            test.is_true(shown:find(cause, 1, true) ~= nil)
            test.is_true(shown:find("failed start:", 1, true) ~= nil)
            test.is_nil((shown:find("exited", 1, true)))
        end)
        test.it("shows stalled activity in the list and its quiet evidence in the session", function()
            local evidence: protocol.ActivityEvidence = {kind = "quiet", turn = "bt:n:w:t1",
                last_progress_at_ms = 1000, quiet_period_ms = 45000, quiet_for_ms = 51000}
            local item: protocol.SessionSnapshot = {session = "bs:n:w:stalled", revision = 2, incarnation = 1,
                title = "Quiet worker", lifecycle = "active", activity = "stalled", activity_evidence = evidence,
                execution = {state = "running", evidence_at = "2026-09-30T00:00:00.000Z", stale = false},
                queue_count = 0, continuity = {mode = "provider_resume"}, actions = {}}
            local listing = directory_view.draw(120, 36, appearance.defaults(), {item}, 1, "", false)
            test.is_true(screen(listing.rows):find("stalled", 1, true) ~= nil)

            local detail = session_view.draw(80, 16, appearance.defaults(), conversation("stalled", {}, nil, evidence), typed(""), "")
            test.is_true(screen(detail.rows):find("No progress for 51000 ms · bt:n:w:t1", 1, true) ~= nil)
        end)
        test.it("shows a session held after a failed turn as stopped with the provider's reason and its waiting messages", function()
            local item: protocol.SessionSnapshot = {session = "bs:n:w:held", revision = 2, incarnation = 1,
                title = "Held worker", lifecycle = "active", activity = "blocked",
                last_result = {work = "bw:n:w:1", outcome = "failed", summary = "Individual quota reached.", at = "2026-09-30T00:00:00.000Z"},
                execution = {state = "quiescent", evidence_at = "2026-09-30T00:00:00.000Z", stale = false},
                queue_count = 2, continuity = {mode = "provider_resume"}, actions = {}}
            local shown = screen(directory_view.draw(120, 36, appearance.defaults(), {item}, 1, "", false).rows)
            test.contains(shown, "stopped · waits for your prompt · 2 queued")
            test.contains(shown, "Individual quota reached.")
        end)
        test.it("renders addressable stopped sessions and stable help at 120 and 80", function()
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local rows = {fixtures.fixture_snapshot("bs:n:w:s", "Fix API", "idle", 0, "closed")}
                local shown = directory_view.draw(size[1], size[2], appearance.defaults(), rows, 1, "Refreshed", false)
                test.eq(#shown.rows, size[2])
                for _, row in ipairs(shown.rows) do test.eq(tty.text.width(row), size[1]) end
                local plain = screen(shown.rows):gsub("\27%[[0-9;]*m", "")
                test.is_true(plain:find("Fix API", 1, true) ~= nil)
                test.is_true(plain:find("closed", 1, true) ~= nil)
                test.is_nil((plain:find("bs:n:w:s", 1, true)))
                test.contains(shown.rows[math.floor(size[2])], "Enter Open")
                test.is_nil((shown.rows[math.floor(size[2])]:find("Enter open", 1, true)))
                local hinted = false
                for _, hint in ipairs(assert(shown.controls).hints) do if hint.key == "Esc" and hint.verb == "back" then hinted = true end end
                test.is_true(hinted)
                test.contains(directory_view.draw(160, size[2], appearance.defaults(), rows, 1, "", false).rows[math.floor(size[2])], "Esc back")
            end
        end)
    end)
    test.describe("Agent session screen", function()
        test.it("explains CLI write refusals without promising an approval", function()
            local conv = conversation("idle", {{input = "write a file", state = "ready", text = "The workspace is read-only.", work = fixtures.fixture_work("bw:1", {})}})
            local shown = table.concat(session_view.draw(80, 24, appearance.defaults(), conv, typed(""), "").rows, "\n")
            test.is_true(shown:find("Choose a writable profile or folder", 1, true) ~= nil)
            test.is_true(shown:find("CLI refusals are not Bee approvals", 1, true) ~= nil)
        end)
        test.it("wraps prose at spaces and preserves paragraphs", function()
            local conv = conversation("idle", {{input = "hello", state = "ready", text = "alpha beta gamma delta\nnext paragraph", work = fixtures.fixture_work("bw:1", {})}})
            local lines = session_view.lines(conv, 18)
            test.eq(lines[2].text, "  alpha beta gamma")
            test.eq(lines[3].text, "  delta")
            test.eq(lines[4].text, "  next paragraph")
        end)
        test.it("offers a new session from closed history instead of a composer", function()
            local conv = conversation("idle", {{input = "hello", state = "ready", text = "done", work = fixtures.fixture_work("bw:1", {})}})
            conv.session.snapshot.lifecycle = "closed"
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local shown = session_view.draw(size[1], size[2], appearance.defaults(), conv, typed(""), "")
                test.is_true(screen(shown.rows):find("Start agent", 1, true) ~= nil)
                test.is_true(screen(shown.rows):find("Closed · history remains available", 1, true) ~= nil)
                test.is_true(screen(shown.rows):find("done", 1, true) ~= nil)
            end
        end)
        test.it("shows activity, the transcript and the draft", function()
            local conv = conversation("working", {
                {input = "hello", state = "ready", text = "line one\nline two", work = fixtures.fixture_work("bw:1", {})},
                {input = "next", state = "queued", text = "", work = fixtures.fixture_work("bw:1", {})},
            })
            local shown = session_view.draw(80, 16, appearance.defaults(), conv, typed("draft"), "")
            local text = screen(shown.rows)
            test.is_true(text:find("working · 1 queued", 1, true) ~= nil)
            test.is_true(text:find("> hello", 1, true) ~= nil)
            test.is_true(text:find("  line two", 1, true) ~= nil)
            test.is_true(text:find("  queued", 1, true) ~= nil)
            test.is_true(text:find("> draft", 1, true) ~= nil)
        end)
        test.it("keeps conversation identity, stop control and help in rendered frames", function()
            for _, size in ipairs({{120, 36}, {80, 24}}) do
                local shown = session_view.draw(size[1], size[2], appearance.defaults(), conversation("working", {
                    {input = "Fix API", state = "working", text = "", work = fixtures.fixture_work("bw:1", {})}}), typed("next"), "Working")
                test.eq(#shown.rows, size[2])
                for _, row in ipairs(shown.rows) do test.eq(tty.text.width(row), size[1]) end
                test.is_true(screen(shown.rows):find("Conversation", 1, true) ~= nil)
                test.is_nil((screen(shown.rows):find("bs:", 1, true)))
                test.is_true(screen(shown.rows):find("Stop current work", 1, true) ~= nil)
                test.is_nil((shown.rows[math.floor(size[2])]:find("Ctrl+K stop work", 1, true)))
                local hinted = false
                for _, hint in ipairs(assert(shown.controls).hints) do
                    if hint.key == "Ctrl+D" and hint.verb == "details" then hinted = true end
                end
                test.is_true(hinted)
            end
        end)
        test.it("updates the sidebar marker from the session snapshot", function()
            local rows: {protocol.SessionSnapshot} = {}
            local conv = conversation("working", {})
            local decoded = protocol.decode_snapshot({session = "bs:n:w:worker", revision = 1, incarnation = 1, title = "Fix API", lifecycle = "active", activity = "blocked", queue_count = 0,
                execution = {state = "absent", evidence_at = "2026-09-30T12:00:00.000Z", stale = false}, continuity = {mode = "fresh"}, actions = {}})
            rows[1] = assert(decoded)
            local shown = session_view.draw(120, 36, appearance.defaults(), conv, typed(""), "", rows)
            test.is_true(screen(shown.rows):find("blocked", 1, true) ~= nil)
        end)
        test.it("shows the session rail on a wide conversation and preserves mouse coordinates", function()
            local conv = conversation("working", {{input = "fix", state = "working", text = "", work = fixtures.fixture_work("bw:1", {})}}, "bs:n:w:s")
            local rows = {fixtures.fixture_snapshot("bs:n:w:s", "Fix API", "idle", 0), fixtures.fixture_snapshot("bs:n:w:other", "Review docs", "idle", 0)}
            local shown = session_view.draw(120, 36, appearance.defaults(), conv, typed("draft"), "", rows)
            test.eq(#shown.rows, 36)
            for _, row in ipairs(shown.rows) do test.eq(tty.text.width(row), 120) end
            test.is_true(screen(shown.rows):find("Review docs", 1, true) ~= nil)
            local sidebar, send = false, false
            for _, hit in ipairs(shown.hits) do
                test.is_true(hit.x + hit.width - 1 <= 120 and hit.y <= 36)
                if hit.kind == "sidebar_session" and hit.index == 2 then sidebar = true end
                if hit.kind == "send" and hit.x > 26 then send = true end
            end
            test.is_true(sidebar and send)
        end)
        test.it("declares shared frame controls with shortcuts on every agent screen", function()
            local listing: agents.Listing = {items = {{ref = "f:a", kind = "definition", title = "Alpha", status = "ready", ready = true, reason = ""}}, unavailable = 0, notes = {}}
            local sessions = {fixtures.fixture_snapshot("bs:n:w:s", "Fix API", "idle", 0)}
            local conv = conversation("working", {{input = "fix", state = "working", text = "", work = fixtures.fixture_work("bw:1", {})}}, "bs:n:w:s")
            local screens = {
                picker_view.draw(80, 24, appearance.defaults(), listing, 1, "", false, false),
                directory_view.draw(80, 24, appearance.defaults(), sessions, 1, "", false),
                session_view.draw(80, 24, appearance.defaults(), conv, typed("draft"), ""),
                session_view.draw(120, 24, appearance.defaults(), conv, typed("draft"), "", sessions),
            }
            for _, shown in ipairs(screens) do
                local controls = assert(shown.controls)
                test.is_true(#controls.buttons > 0)
                for _, button in ipairs(controls.buttons) do test.not_nil(button.key) end
                local footer = shown.rows[#shown.rows]:gsub("\27%[[0-9;]*m", "")
                local _, helps = footer:gsub("%? help", "")
                if helps == 0 then
                    local menu = frames.menu()
                    frames.render(shown, menu, appearance.defaults())
                    local _, handled = frames.route(menu, {type = "key", action = "press", key = "?", key_type = "rune"})
                    test.is_true(handled)
                    test.eq(menu.mode, "help")
                else test.eq(helps, 1) end
            end
            local hinted: {[string]: boolean} = {}
            for _, hint in ipairs(assert(screens[1].controls).hints) do hinted[hint.key] = true end
            test.is_true(hinted.E and hinted.N and hinted.S)
            test.is_nil(hinted.H)
        end)
        test.it("labels blocked results", function()
            local lines = session_view.lines(conversation("blocked", {{input = "b", state = "blocked", text = "budget spent", work = fixtures.fixture_work("bw:1", {})}}), 40)
            test.eq(lines[2].text, "  blocked: budget spent")
        end)
        test.it("wraps long lines to the display width", function()
            local lines = session_view.lines(conversation("idle", {{input = "c", state = "ready", text = string.rep("x", 25), work = fixtures.fixture_work("bw:1", {})}}), 12)
            test.eq(#lines, 4)
            test.eq(lines[2].text, "  " .. string.rep("x", 10))
            test.eq(lines[4].text, "  " .. string.rep("x", 5))
        end)
        test.it("shows a long paste in the draft as its chip and its text read-only once opened", function()
            local rows: {string} = {}
            for index = 1, 200 do rows[index] = "pasted log line " .. tostring(index) end
            local log = table.concat(rows, "\n") .. "\n"
            local draft = typed("check ")
            message_draft.edit(draft, {type = "paste", text = log})
            local conv = conversation("idle", {})
            local drawn = screen(session_view.draw(120, 30, appearance.defaults(), conv, draft, "").rows)
            test.contains(drawn, "> check [Pasted text #1 · 200 lines · ")
            test.is_nil((drawn:find("pasted log line", 1, true)))
            message_draft.edit(draft, {type = "key", action = "press", key = "", key_type = "left"})
            test.contains(screen(session_view.draw(120, 30, appearance.defaults(), conv, draft, "").rows), "Enter shows pasted text #1")
            test.is_true(message_draft.open(draft))
            local opened = screen(session_view.draw(120, 30, appearance.defaults(), conv, draft, "").rows)
            test.contains(opened, "Pasted text #1 · 200 lines")
            test.contains(opened, "read-only")
            test.contains(opened, "pasted log line 1 ")
            test.is_nil((opened:find("pasted log line 30", 1, true)))
            message_draft.preview_input(draft, {type = "key", action = "press", key = "", key_type = "pgdown"})
            local scrolled = screen(session_view.draw(120, 30, appearance.defaults(), conv, draft, "").rows)
            test.contains(scrolled, "pasted log line 11")
            test.is_nil((scrolled:find("pasted log line 10 ", 1, true)))
            test.eq(message_draft.text(draft), "check " .. log)
        end)
    end)
end
return test.run_cases(define_tests)

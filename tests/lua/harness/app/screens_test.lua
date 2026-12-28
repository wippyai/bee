-- MIT. The Agents screens drawn whole: what each shows, where, and which
-- action each target asks for.
local test = require("test")
local tty = require("tty")
local appearance = require("appearance")
local agents = require("agents")
local caller = require("caller")
local editor = require("editor")
local fixtures = require("fixtures")
local frame = require("frame")
local message_draft = require("message_draft")
local protocol = require("protocol")
local picker_view = require("picker_view")
local directory_view = require("directory_view")
local session_view = require("session_view")
local profile_view = require("profile_view")
local spawn_form = require("spawn_form")
local restore_view = require("restore_view")
type Shown = {name: string, view: {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?}}
local QUIET: protocol.ActivityEvidence = {kind = "quiet", turn = "bt:n:w:t1", last_progress_at_ms = 1000, quiet_period_ms = 45000, quiet_for_ms = 51000}
local ONE, TWO = string.rep("1", 32), string.rep("2", 32)

local function sessions(): {protocol.SessionSnapshot}
    local plain = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":plain", "Fix API", "idle", 0)
    plain.provider = "codex"
    local docker = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":docker", "Build", "working", 2)
    docker.provider, docker.definition, docker.workspace = "claude", "bee.driver.claude.profiles:default_window", ONE
    docker.effective_profile = {schema_revision = "bee.agent-profile@3", name = "Build", definition_ref = "d:d", driver_binding_ref = "b:b", provider = {}, bee = {},
        placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}, worktree = "dedicated", account = "work", role = "Builder"}
    docker.last_result = {work = "bw:n:w:1", outcome = "failed", summary = "Tests red", at = "2026-12-21T00:00:00Z"}
    local role = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":role", "Review", "stalled", 0, nil, QUIET)
    role.effective_profile = {schema_revision = "bee.agent-profile@3", name = "Review", definition_ref = "d:d", driver_binding_ref = "b:b", provider = {}, bee = {}, role = "Reviewer"}
    local asleep = fixtures.fixture_snapshot("bs:n:" .. TWO .. ":asleep", "Asleep", "idle", 1, "suspended")
    local closing = fixtures.fixture_snapshot("bs:n:" .. TWO .. ":closing", "Ending", "idle", 0, "closing")
    local peer = fixtures.fixture_snapshot("bs:m:" .. TWO .. ":peer", "Far", "idle", 0)
    peer.node, peer.peer_scope = "studio", "list"
    local rows: {protocol.SessionSnapshot} = {}
    for index, row in ipairs({plain, docker, role, asleep, closing, peer}) do rows[index] = row end
    return rows
end
local WORKSPACES: {[string]: agents.Workspace} = {[ONE] = {label = "Home", folder = "/"}}
local function conversation(row: protocol.SessionSnapshot, turns: {agents.Turn}): agents.Conversation
    return {session = fixtures.fixture_session(row, {}), turns = turns, notice = ""}
end
local function typed(value: string): message_draft.Draft return message_draft.new(protocol.MAX_INPUT_BYTES, true, value) end
local function refused(target: string): caller.Reply
    if target == "bee.node.binding:roots" then return {ok = true, error = nil, value = {roots = {{root_ref = "bee.env:workspace_root", access = "write"}}}, replayed = false} end
    if target == "bee.node.binding:folders" then
        return {ok = true, error = nil, value = {root_ref = "bee.env:workspace_root", path = "", access = "write", folders = {{name = "app"}, {name = "docs"}}}, replayed = false}
    end
    if target == "bee.threads.binding:list" then return {ok = true, error = nil, value = {threads = {{thread_id = "thread-1", title = "Earlier work"}}}, replayed = false} end
    return {ok = false, error = {code = "DENIED", message = "refused " .. target}, value = nil, replayed = false}
end
local function form(revision: integer): profile_view.State
    local draft = assert(editor.new({schema_revision = "bee.agent-profile@3", name = "Agent", definition_ref = "host:agent", driver_binding_ref = "bee.drivers.codex.binding:binding",
        provider = {effort = "high"}, bee = {mcp = {{tool = "thread_read", scope = {}}}}},
        {options = {effort = {"low", "high"}, label = {kind = "text", max_bytes = 64}}, mcp_tools = {"thread_read"}, instructions = true, workdir = true, thread = true,
            placements = {editor.NATIVE, "bee.placement.docker.profiles:coding"}}))
    return profile_view.new({workspace_id = "workspace", profile_id = "profile", revision = revision, draft = draft, save_key = "save", remove_key = "remove", driver_name = "Codex CLI",
        fields = {effort = {label = "Effort", section = "basic", order = 1, group = "model/provider"}, label = {label = "Label", section = "basic", order = 2, group = "behavior", default = "none"}},
        traits = {{id = "bee.hub:library", title = "Hub and Library", gated = true}}, credentials = {"codex_login", "codex_api_key"}, credential_keys = {codex_api_key = true},
        credential_set = {codex_api_key = true}, leases = {"lease-1"}, readiness = "Runtime 1.2",
        placement_names = {[editor.NATIVE] = "This machine", ["bee.placement.docker.profiles:coding"] = "Docker coding"}}, refused)
end
local function press(kind: string, rune: string?): tty.TTYEvent
    return {type = "key", action = "press", key = rune or "", key_type = kind, ctrl = false, alt = false, shift = false}
end
-- frames is every Agents screen at one size.
local function frames(width: integer, height: integer): {Shown}
    local shown: {Shown} = {}
    local look = appearance.defaults()
    local function add(name: string, view: {rows: {string}, hits: {frame.Hit}, controls: frame.Controls?}) shown[#shown + 1] = {name = name, view = view} end
    local rows = sessions()
    add("sessions", directory_view.draw(width, height, look, rows, 2, "Refreshed", false, WORKSPACES, false, {[rows[1].session] = "person"}))
    add("sessions, end of the list", directory_view.draw(width, height, look, rows, 6, "", true, WORKSPACES, true, nil))
    add("sessions, question", directory_view.draw(width, height, look, rows, 1, agents.removal_message("Fix API", "active", false), false, WORKSPACES, false, nil))
    add("sessions, none", directory_view.draw(width, height, look, {}, 0, "", false))
    add("details", directory_view.details(width, height, look, rows[2], {}, "Profile: Build (revision 2)"))
    add("details of a peer", directory_view.details(width, height, look, rows[6], nil, nil))
    local listing: agents.Listing = {items = {
        {ref = "f:claude", kind = "definition", title = "Claude Code", status = "ready", ready = true, reason = "", driver = "claude"},
        {ref = "p:mine", kind = "profile", revision = 1, title = "Mine", status = "ready", ready = true, reason = "", driver = "claude"},
        {ref = "p:setup", kind = "profile", revision = 1, title = "Fresh", status = "ready", ready = true, needs_setup = true, reason = "Approve its setup"},
        {ref = "f:codex", kind = "definition", title = "Codex", status = "missing", ready = false, reason = "codex was not found"},
    }, unavailable = 1, notes = {}}
    add("profiles", picker_view.draw(width, height, look, listing, 2, "", false, false, "", "name", false))
    add("profiles, setup", picker_view.draw(width, height, look, listing, 3, "", false, true, "", "name", false))
    add("profiles, unavailable", picker_view.draw(width, height, look, listing, 4, "", false, true, "co", "name", true))
    add("profiles, opening", picker_view.draw(width, height, look, listing, 1, "Opening session…", true, true, "", "name", false))
    local empty: agents.Listing = {items = {}, unavailable = 2, notes = {}}
    add("profiles, none", picker_view.draw(width, height, look, empty, 0, "", false, false, "", "name", false))
    add("profiles, no match", picker_view.draw(width, height, look, empty, 0, "", false, true, "zed", "name", false))
    local turns: {agents.Turn} = {
        {work = fixtures.fixture_work("bw:1", {}), input = "fix it", state = "ready", text = "Done.\nAll green.", tools = {a = "Tool: edit · succeeded"}, diagnostics = "warned"},
        {work = fixtures.fixture_work("bw:2", {}), input = "ship it", state = "starting", text = "", progress = "Building image"},
        {work = fixtures.fixture_work("bw:3", {}), input = "then rest", state = "blocked", text = "permission denied"},
    }
    local open = conversation(rows[2], turns)
    add("session", session_view.draw(width, height, look, open, typed("next"), "", rows))
    add("session, sidebar mark and question", session_view.draw(width, height, look, open, typed(""), agents.rename_message("Build", "Release▏"), rows, rows[3].session))
    open.details, open.access, open.profile = true, {"Access on other bees", "  studio: open"}, "Profile: Build (revision 2)"
    add("session, details", session_view.draw(width, height, look, open, typed(""), ""))
    local quiet = conversation(rows[3], {})
    add("session, stalled", session_view.draw(width, height, look, quiet, typed(""), ""))
    local paste = typed("see ")
    message_draft.edit(paste, {type = "paste", text = "one\ntwo\nthree\nfour\n"})
    message_draft.edit(paste, press("left"))
    add("session, chosen paste", session_view.draw(width, height, look, quiet, paste, ""))
    message_draft.open(paste)
    add("session, open paste", session_view.draw(width, height, look, quiet, paste, ""))
    local closed = conversation(fixtures.fixture_snapshot("bs:n:w:closed", "Old", "idle", 0, "closed"), {turns[1]})
    add("session, closed", session_view.draw(width, height, look, closed, typed(""), ""))
    local far = conversation(rows[6], {})
    far.node, far.peer_scope, far.read_only = "studio", "list", true
    add("session, read-only peer", session_view.draw(width, height, look, far, typed("hi"), ""))
    add("profile form", profile_view.draw(width, height, look, form(0)))
    local advanced = form(2)
    profile_view.action(advanced, "advanced")
    advanced.selected = 3
    add("profile form, advanced", profile_view.draw(width, height, look, advanced))
    advanced.selected = 40
    add("profile form, advanced end", profile_view.draw(width, height, look, advanced))
    local conflict = form(2)
    conflict.fields.form.conflict, conflict.status = true, "Profile changed"
    add("profile form, conflict", profile_view.draw(width, height, look, conflict))
    conflict.fields.form.conflict, conflict.fields.form.pending, conflict.status = nil, "save", ""
    add("profile form, pending", profile_view.draw(width, height, look, conflict))
    for _, id in ipairs({"Folder", "Thread"}) do
        local choosing = form(1)
        profile_view.action(choosing, "advanced")
        for index = 1, 60 do
            choosing.selected = index
            local marked = false
            for _, row in ipairs(profile_view.draw(120, 60, look, choosing).rows) do if tty.text.plain(row):find("›" .. id .. ":", 1, true) then marked = true end end
            if marked then break end
        end
        profile_view.input(choosing, press("enter"), {rows = {}, hits = {}})
        add("profile form, " .. id, profile_view.draw(width, height, look, choosing))
        if id == "Folder" then
            profile_view.input(choosing, press("enter"), {rows = {}, hits = {}})
            add("profile form, " .. id .. " opened", profile_view.draw(width, height, look, choosing))
        end
    end
    local start = spawn_form.new("claude · Mine")
    spawn_form.input(start, {type = "paste", text = "Reviewer"})
    add("start", spawn_form.draw(width, height, look, start))
    add("starting", restore_view.draw(width, height, look, "Opening session…", "Starting Agent", "Esc back"))
    add("restoring", restore_view.draw(width, height, look, "Checking…"))
    add("refused", restore_view.refused(width, height, look, "still running"))
    add("login", restore_view.login(width, height, look, {code = "LOGIN_REQUIRED", provider = "claude", command = "claude login"}))
    return shown
end
-- described is a frame as plain rows, a run of blank rows as their count,
-- then each target as kind, index and the cell it starts in.
local function described(shown: Shown): string
    local lines: {string} = {"== " .. shown.name}
    local blank = 0
    for _, row in ipairs(shown.view.rows) do
        local plain = tty.text.plain(row):gsub("%s+$", "")
        if plain == "" then blank = blank + 1
        else
            if blank > 0 then lines[#lines + 1] = "(" .. tostring(blank) .. ")" end
            lines[#lines + 1], blank = "|" .. plain, 0
        end
    end
    local targets: {string} = {}
    for _, hit in ipairs(shown.view.hits) do
        if hit.kind ~= "log" then targets[#targets + 1] = hit.kind .. (hit.index > 0 and tostring(hit.index) or "") .. "@" .. tostring(hit.x) .. "," .. tostring(hit.y) end
    end
    lines[#lines + 1] = "> " .. table.concat(targets, " ")
    return table.concat(lines, "\n")
end
local EXPECTED: {string} = {[[
== sessions, end of the list
| SESSIONS                                      6 sessions · this workspace · closed shown
(1)
| Bee · This bee
| Asleep                                      stopped · resumes on its next message · 1 …
| No reply yet
| Ending                                                                          closing
| No reply yet
| Bee · studio
|›Far                                                                                idle
| No reply yet
(3)
|  Enter Open   N Start agent   P Profiles   F10 More           Shift+F10 actions · ? help
> session4@1,4 session5@1,6 session6@1,9 open@2,14 new_session@15,14 profiles@31,14 frame_more@44,14 frame_help@84,14]], [[
== sessions, none
| SESSIONS                                                                      0 sessions
(1)
| No sessions yet
| Start an agent to open one
(9)
|  N Start agent   P Profiles   F10 More                                 Esc back · ? help
> new_session@2,14 profiles@18,14 frame_more@31,14 frame_help@84,14]], [[
== details
| SESSION DETAILS                                                           claude · Build
(1)
| Session: bs:n:11111111111111111111111111111111:docker
| Bee: This bee
| Profile: Build (revision 2)
| Definition: bee.driver.claude.profiles:default_window
| Workspace: 11111111111111111111111111111111
| State: working · 2 queued
| Placement: docker (bee.placement.docker.profiles:coding)
| Worktree: dedicated git worktree
(3)
|  Esc Sessions                                                                     ? help
> close_details@2,14 frame_help@84,14]], [[
== profiles
| PROFILES                                                                      4 profiles
| Claude Code
|›Mine                                                                     claude profile
| Fresh                                                                       needs setup
| Codex                                                                           missing
(6)
| 1 unavailable · U to show
(1)
|  Enter Start agent   E Edit   N New profile   Esc Sessions             / search · ? help
> choice1@1,2 choice2@1,3 choice3@1,4 choice4@1,5 open@2,14 edit@22,14 new@31,14 close@47,14 frame_help@84,14]], [[
== profiles, no match
| PROFILES
| Search: zed
| No profiles match zed
| / edits the search; clear it to see every profile
(9)
|  Enter Start agent   E Customize   N New profile   Esc Sessions        / search · ? help
> close@52,14 frame_help@84,14]], [[
== session, details
| SESSION                                                                   claude · Build
|  working · 2 queued
| Conversation · claude
| Access on other bees
|   studio: open
| Work: bw:1
| warned
| Work: bw:2
| Work: bw:3
(1)
| > ▏
(2)
|  Enter Send   Esc Sessions   Ctrl+K Stop current work   F10 More                  ? help
> back@15,14 stop_work@30,14 frame_more@57,14 frame_help@84,14]], [[
== session, closed
| SESSION                                                                              Old
|  idle  closed
| Conversation · Agent
| > fix it
|   Tool: edit · succeeded
|   Done.
|   All green.
(3)
| Closed · history remains available
(2)
|  Enter Start agent   Esc Sessions   Ctrl+K Stop current work   F10 More           ? help
> new_from_session@2,14 back@22,14 frame_more@64,14 frame_help@84,14]], [[
== profile form
| NEW AGENT PROFILE                                                  Name · agent settings
(1)
|›Name: Agent▏
| Role:
| Folder: Definition folder
| Run in: This machine
| Effort: high
(3)
| Saving does not launch. Ctrl+P toggles advanced.
(2)
|  Ctrl+S Save   Esc Cancel   Ctrl+P Advanced                          Tab fields · ? help
> field1@1,3 field2@1,4 field3@1,5 field4@1,6 field5@1,7 save@2,14 cancel@16,14 advanced@29,14 frame_help@84,14]], [[
== profile form, advanced end
| EDIT AGENT PROFILE                                                              Advanced
(1)
| Worktree: Workspace folder
| [x] Read conversation history
| MCP scope / traits: []
| [x] Credential codex_login
| [x] Credential codex_api_key
| [ ] Approval lease: lease-1
| Refresh runtime options: Runtime 1.2
(1)
| Saving does not launch. Ctrl+P toggles advanced.
(2)
|  Ctrl+S Save   Ctrl+D Remove   Esc Cancel   Ctrl+P Basic fields      Tab fields · ? help
> field18@1,3 field19@1,4 field20@1,5 field21@1,6 field22@1,7 field23@1,8 field24@1,9 save@2,14 remove@16,14 cancel@32,14 advanced@45,14 frame_help@84,14]], [[
== profile form, Folder opened
| AGENT FOLDER
(1)
| Workspace root
(1)
| FOLDER                                                                         HOLDS
|›app
| docs
(6)
|          Enter open · ⌫ up · U use this folder · D definition folder · Esc back · ? help
> folder1@1,6 folder2@1,7 frame_help@84,14]], [[
== profile form, Thread
| AGENT THREAD                                          New or one of this Agent's threads
(1)
| THREAD
|›New thread
| Earlier work
(8)
|                                                         Enter choose · Esc back · ? help
> thread1@1,4 thread2@1,5 frame_help@84,14]], [[
== start
| START AGENT                                                                claude · Mine
(1)
| › Name (optional): Reviewer
|   Role (optional):
|   Folder root (optional):
|   Folder path (optional):
|   Worktree (optional: dedicated):
|   Account (optional):
|   Resume ID (optional):
(4)
|  Enter Start agent   Esc Cancel                                       Tab field · ? help
> field1@1,3 field2@1,4 field3@1,5 field4@1,6 field5@1,7 field6@1,8 field7@1,9 open@2,14 cancel@22,14 frame_help@84,14]], [[
== restoring
| AGENT
(1)
| Restoring Agent
(1)
| Checking…
(8)
|                                                  Esc or Ctrl+Q cancels recovery · ? help
> frame_help@84,14]]}
local function define_tests()
    test.describe("Agents screens", function()
        test.it("draw every row and target of each screen", function()
            local seen: {[string]: string} = {}
            for _, shown in ipairs(frames(90, 14)) do seen[shown.name] = described(shown) end
            for _, expected in ipairs(EXPECTED) do
                local name = assert(expected:match("^== ([^\n]*)"))
                test.eq(seen[name], expected)
            end
        end)
        test.it("say what a session waits for on every screen that shows its state", function()
            local look = appearance.defaults()
            local row = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":waiting", "Ship it", "working", 0)
            local function text(view: {rows: {string}}, wanted: string): string
                for _, line in ipairs(view.rows) do
                    local plain = tty.text.plain(line)
                    if plain:find(wanted, 1, true) then return plain end
                end
                return ""
            end
            for _, case in ipairs({{wait = "person", label = "waiting for you", short = "needs you"},
                {wait = "reply", label = "waiting for a reply", short = "awaiting"}}) do
                local listed = directory_view.draw(90, 20, look, {row}, 1, "", false, WORKSPACES, false, {[row.session] = case.wait})
                test.contains(text(listed, "Ship it"), case.label)
                local details = directory_view.details(90, 20, look, row, nil, nil, case.wait)
                test.contains(text(details, case.label), case.label)
                local open = conversation(row, {})
                open.wait_reason = case.wait
                local shown = session_view.draw(90, 20, look, open, typed(""), "")
                test.contains(tty.text.plain(shown.rows[2]), case.label)
                test.eq(text(shown, "working"), "")
                local beside = session_view.draw(140, 20, look, open, typed(""), "", {row}, nil, {[row.session] = case.wait})
                test.contains(text(beside, case.short .. " · "), "Ship")
            end
            local silent = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":silent", "Quiet", "stalled", 0, nil, QUIET)
            local listed = directory_view.draw(90, 20, look, {silent}, 1, "", false, WORKSPACES, false, {[silent.session] = "person"})
            test.contains(text(listed, "Quiet"), "stalled · waiting for you")
            local open = conversation(silent, {})
            open.wait_reason = "person"
            test.contains(tty.text.plain(session_view.draw(90, 20, look, open, typed(""), "").rows[2]), "stalled · waiting for you")
            local asleep = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":asleep", "Asleep", "idle", 0, "suspended")
            listed = directory_view.draw(90, 20, look, {asleep}, 1, "", false, WORKSPACES, false, {[asleep.session] = "person"})
            test.contains(text(listed, "Asleep"), "waiting for you")
            local closed = fixtures.fixture_snapshot("bs:n:" .. ONE .. ":done", "Done", "idle", 0, "closed")
            listed = directory_view.draw(90, 20, look, {closed}, 1, "", false, WORKSPACES, true, {[closed.session] = "person"})
            test.contains(text(listed, "Done"), "closed")
            test.eq(text(listed, "waiting for"), "")
            local ended = conversation(closed, {})
            ended.wait_reason = "person"
            test.eq(text(session_view.draw(90, 20, look, ended, typed(""), ""), "waiting for"), "")
        end)
        test.it("take an approval event as a conversation's own only when it names it", function()
            local open = conversation(fixtures.fixture_snapshot("bs:n:" .. ONE .. ":mine", "Mine", "idle", 0), {})
            local function event(request: {[string]: unknown}): {[string]: unknown}
                return {kind = "approval.changed", data = {request = request}}
            end
            test.is_true(agents.concerns(open, event({requesting_session = open.session:ref()})))
            open.review = {approval_id = "shown", title = "Shown"}
            test.is_true(agents.concerns(open, event({approval_id = "shown"})))
            test.is_false(agents.concerns(open, event({requesting_session = "bs:n:" .. ONE .. ":other", thread_id = "elsewhere", approval_id = "other"})))
            test.is_false(agents.concerns(open, event({approval_id = "other"})))
        end)
        test.it("show why an agent could not start in full, above the footer", function()
            local reason = "UNAVAILABLE: the folder of this profile is on a disk that is not mounted; mount it, or choose another folder in the profile, then start the agent again"
            local look = appearance.defaults()
            local listing: agents.Listing = {items = {
                {ref = "f:claude", kind = "definition", title = "Claude Code", status = "ready", ready = true, reason = "", driver = "claude"}}, unavailable = 0, notes = {}}
            for _, width in ipairs({62, 90}) do
                for _, view in ipairs({picker_view.draw(width, 20, look, listing, 1, reason, false, false, "", "name", false),
                    directory_view.draw(width, 20, look, {}, 0, reason, false)}) do
                    test.contains((tty.text.plain(table.concat(view.rows, " ")):gsub("%s+", " ")), reason)
                    test.is_nil((tty.text.plain(view.rows[20]):find("start the agent again", 1, true)))
                end
            end
        end)
    end)
end
return test.run_cases(define_tests)

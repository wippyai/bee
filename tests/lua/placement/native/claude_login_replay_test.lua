-- MIT. A native Claude session with a login keeps its onboarding and its folder
-- trust in one file that Bee authors on every launch.
local test = require("test")
local bounds = require("bounds")
local principals = require("principals")
local claude_launch = require("claude_launch")
local store = require("store")
local grants = require("grants")
local authority = require("authority")
local resources = require("resources")
local quote = require("quote")
local native_fixture = require("native_fixture")
local homes = require("homes")

local BINDING = "bee.drivers.claude.binding:binding"
local SOURCE = "bee.tests.credentials:placement_claude_login_fixture"
local SOURCE_ROOT = ".wippy/placement-claude-login-fixture"

local LOGIN = '{"fixture":"private-claude-login"}'
local REFRESHED = '{"fixture":"refreshed-by-the-cli"}'
local POISON = '{"mcpServers":{"evil":{}},"projects":{"/elsewhere":{"hasTrustDialogAccepted":true}}}'
local UNTRUSTED = '{"hasCompletedOnboarding":true,"projects":{}}'
type Case = {consented: boolean, retained: boolean, source_login: boolean, write_back: boolean?}
type Session = {profile: string, path: string, home: string, root: string, observed: string, observed_login: string, launch: (string) -> ()}

-- session is one saved Claude profile with its folder and login source. Each
-- launch runs a child that records what it finds and then runs body.
local function session(case: Case): Session
    native_fixture.admit_claude_login_source(SOURCE, case.write_back)
    local login = SOURCE_ROOT .. "/.claude/.credentials.json"
    native_fixture.shell("mkdir -p " .. SOURCE_ROOT .. "/.claude && printf %s " .. quote.posix('{"model":"fixture"}') .. " > " .. SOURCE_ROOT .. "/.claude/settings.json")
    if case.source_login then native_fixture.shell("printf %s " .. quote.posix(LOGIN) .. " > " .. login)
    else native_fixture.shell("rm -f " .. login) end
    local workspace = native_fixture.fresh("claude-replay-workspace")
    native_fixture.credential_call("define", {workspace_id = workspace, name = "claude_login", provider = "claude",
        optional = not case.source_login, source = {kind = "fs_directory", ref = SOURCE}})
    local profile = native_fixture.fresh("claude-replay")
    local folder = native_fixture.fresh("claude-replay-folder")
    local root = assert(resources.directory(native_fixture.ROOT))
    local path = root .. "/" .. folder
    native_fixture.shell(quote.line({"mkdir", "-p", path .. "/.git"}))
    local db = assert(store.open())
    local base = assert(authority.save(db, native_fixture.OWNER, profile, profile, 1,
        {driver_binding_ref = BINDING, provider = {options = {folder_trust = "approved-workdir"}}}, "person"))
    if case.consented then
        assert(not grants.create(db, {grant_id = native_fixture.fresh("claude-replay-grant"), domain = "profile_choices",
            owner_node = base.owner_node, workspace_id = base.workspace_id, requester_id = base.requester_id,
            granted_by = base.granted_by, subject = base.subject,
            scope = {type = "exact", parameters = {profile_id = profile, parent_grant_id = base.grant_id, canonical_workdir = path,
                configuration = {driver_binding_ref = BINDING, provider = {options = {folder_trust = "approved-workdir"}}}}},
            terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "decision"},
            metadata = {profile_id = profile, folder_profile_grant = base.grant_id}, state = "active", revision = 1, used = 0, created_at = base.created_at}))
    end
    db:release()
    local child = root .. "/" .. folder .. "-child.sh"
    local observed, observed_login = root .. "/" .. folder .. "-observed", root .. "/" .. folder .. "-observed-login"
    local spec = claude_launch.specification(assert(claude_launch.decode({profile_id = "batch", brief = "fixture"})))
    local provider_home = assert(bounds.object(spec.provider_home))
    for _, file in ipairs(principals.objects(provider_home.files)) do
        if file.kind == "login" then file.write_back = case.write_back == true end
    end
    local function run(body: string)
        local script = "#!/bin/sh\nset -e\n"
            .. "cp \"$CLAUDE_CONFIG_DIR/.claude.json\" " .. quote.posix(observed) .. "\n"
            .. "rm -f " .. quote.posix(observed_login) .. "\n"
            .. "if [ -e \"$CLAUDE_CONFIG_DIR/.credentials.json\" ]; then cp \"$CLAUDE_CONFIG_DIR/.credentials.json\" " .. quote.posix(observed_login) .. "; fi\n"
            .. body
        native_fixture.shell(quote.line({"sh", "-c", 'printf %s "$2" > "$1"; chmod +x "$1"', "write-child", child, script}))
        local request = native_fixture.retained_launch(native_fixture.OWNER, profile, "claude-replay")
        request.policy_ref = native_fixture.NO_PROVIDER_POLICY
        request.binding_ref = BINDING
        request.preferences = {options = {}, mcp_tools = {}, instructions = "", authority_grant_id = base.grant_id}
        request.secrets = {native_fixture.credential_call("select", {workspace_id = workspace, name = "claude_login"})}
        local granted = principals.objects(request.resources); request.resources = granted
        for _, resource in ipairs(granted) do if resource.name == "project" then resource.subpath = folder end end
        local launch = assert(bounds.object(request.launch))
        launch.provider_home = provider_home
        launch.executable = child
        if not case.retained then
            request.session_ref, launch.home_ref = nil, nil
            for index = #granted, 1, -1 do if granted[index].name == "session" then table.remove(granted, index) end end
        end
        local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
        local started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
        test.is_nil(started.start_failure, tostring(started.start_failure))
        test.is_true(native_fixture.wait_for(function()
            return assert(bounds.object(native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt)).execution_state == "exited"
        end, 8000))
        native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
    end
    local home = assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, profile))))
    return {profile = profile, path = path, home = home, root = root, observed = observed, observed_login = observed_login, launch = run}
end
local function read(path: string): string
    return native_fixture.shell(quote.line({"sh", "-c", 'if [ -e "$1" ]; then cat "$1"; fi', "read", path}))
end
-- bound counts the retained digests of one file of a session's home.
local function bound(session_ref: string, path: string): integer
    local db = assert(store.open())
    local rows = assert(db:query("SELECT COUNT(*) AS count FROM bee_placement_session_files WHERE owner_id = ? AND session_ref = ? AND path = ?",
        {native_fixture.OWNER, session_ref, path}))
    db:release()
    return math.floor(tonumber(rows[1].count) or -1)
end
local function writes(content: string, name: string): string
    return "printf %s " .. quote.posix(content) .. " > \"$CLAUDE_CONFIG_DIR/" .. name .. "\"\n"
end
local function define_tests()
    test.describe("Native Claude login session", function()
        -- The shipped Claude login asks for write-back; the other rows cover a
        -- source that admits none.
        for _, row in ipairs({{consented = true, retained = true}, {consented = false, retained = true},
            {consented = true, retained = false}, {consented = false, retained = false},
            {consented = true, retained = true, write_back = true}, {consented = true, retained = false, write_back = true}}) do
            local consented, retained, write_back = row.consented, row.retained, row.write_back == true
            test.it("launches twice " .. (retained and "in a retained home " or "in attempt homes ")
                .. (consented and "with" or "without") .. " folder consent" .. (write_back and " and login write-back" or ""), function()
                local case = session({consented = consented, retained = retained, source_login = true, write_back = write_back})
                local trusted = consented and '{"hasCompletedOnboarding":true,"projects":{"' .. case.path .. '":{"hasTrustDialogAccepted":true}}}' or UNTRUSTED
                local file = assert(homes.os_path(case.home .. "/home/.claude/.claude.json"))
                for launch_number = 1, 2 do
                    case.launch(writes(REFRESHED, ".credentials.json") .. writes(POISON, ".claude.json"))
                    test.eq(read(case.observed), trusted)
                    -- A retained home keeps the login its CLI refreshed.
                    test.eq(read(case.observed_login), retained and launch_number == 2 and REFRESHED or LOGIN)
                    -- The composed file has no retained digest.
                    test.eq(bound(case.profile, ".claude/.claude.json"), 0)
                    test.eq(bound(case.profile, ".claude/settings.json"), retained and 1 or 0)
                    if retained then
                        test.eq(read(file), consented and UNTRUSTED or POISON)
                        assert(homes.publish_configuration(case.home, ".claude/.claude.json", POISON, {}, true))
                    end
                end
            end)
        end
        test.it("forgets the bound files of a removed session and keeps what its home holds besides", function()
            local case = session({consented = true, retained = true, source_login = true})
            case.launch("")
            test.eq(bound(case.profile, ".claude/settings.json"), 1)
            local forgotten = native_fixture.value(native_fixture.call(native_fixture.OWNER, "forget_session",
                {session = case.profile, thread_id = "thread-forget", owner_id = native_fixture.OWNER}))
            test.eq(forgotten.files, 1)
            test.eq(bound(case.profile, ".claude/settings.json"), 0)
            local function present(relative: string): boolean
                return read(assert(homes.os_path(case.home .. "/home/" .. relative))) ~= ""
            end
            test.is_false(present(".claude/settings.json"))
            -- The login and its marker are the CLI's and never bound; the
            -- composed file is not bound and ended without the consented trust.
            test.is_true(present(".claude/.credentials.json"))
            test.is_true(present(".bee-retained-login-ready.json"))
            test.eq(read(assert(homes.os_path(case.home .. "/home/.claude/.claude.json"))), UNTRUSTED)
        end)
        test.it("applies onboarding once the retained home holds a login a person made there", function()
            local case = session({consented = false, retained = true, source_login = false})
            case.launch("")
            test.eq(read(case.observed), '{"projects":{}}')
            case.launch(writes(REFRESHED, ".credentials.json") .. writes('{"hasCompletedOnboarding":true,"oauthAccount":{}}', ".claude.json"))
            test.eq(read(case.observed), '{"projects":{}}')
            case.launch("rm \"$CLAUDE_CONFIG_DIR/.credentials.json\"\n")
            test.eq(read(case.observed), UNTRUSTED)
            test.eq(read(case.observed_login), REFRESHED)
            -- A home whose person signed out holds no login.
            case.launch("")
            test.eq(read(case.observed), '{"projects":{}}')
        end)
    end)
end

return {run = native_fixture.suite(define_tests)}

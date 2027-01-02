-- MIT.
local test = require("test")
local funcs = require("funcs")
local bounds = require("bounds")
local principals = require("principals")
local registry = require("registry")
local configuration = require("configuration")
local configuration_protocol = require("configuration_protocol")
local preferences = require("preferences")
local json = require("json")
local toml = require("toml")
local store = require("store")
local homes = require("homes")
local quote = require("quote")
local native_fixture = require("native_fixture")
local trust = require("trust")
local hash = require("hash")
local descriptors = require("descriptors")
local resources = require("resources")
local grants = require("grants")
local authority = require("authority")
local trust_lifetime = require("trust_lifetime")
local arrange = require("arrange")
local types = require("types")
local materialization = require("materialization")

local M = {}
function M.define()
    for _, ending in ipairs({"attempt", "session", "retire", "delete", "revoke"}) do
        test.it("clears retained folder trust on " .. ending, function()
            local profile = native_fixture.fresh("trust-profile")
            local db = assert(store.open())
            local grant = assert(authority.save(db, native_fixture.OWNER, profile, profile, 1,
                {driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {folder_trust = "approved-workdir"}}},
                "person"))
            db:release()
            local request = native_fixture.retained_launch(native_fixture.OWNER, profile, "trust")
            request.policy_ref = "bee.tests.placement.native:trust_launch_policy"
            request.preferences = {options = {folder_trust = "approved-workdir"}, mcp_tools = {}, instructions = "", authority_grant_id = grant.grant_id}
            local workdir = native_fixture.fresh("approved")
            native_fixture.shell(quote.line({"mkdir", "-p", assert(resources.directory(native_fixture.ROOT)) .. "/" .. workdir .. "/.git"}))
            db = assert(store.open())
            local scoped: grants.Grant = {grant_id = native_fixture.fresh("scoped-trust"), domain = grant.domain, owner_node = grant.owner_node,
                workspace_id = grant.workspace_id, requester_id = grant.requester_id, granted_by = grant.granted_by, subject = grant.subject,
                scope = {type = "exact", parameters = {parent_grant_id = grant.grant_id,
                    canonical_workdir = assert(resources.directory(native_fixture.ROOT)) .. "/" .. workdir,
                    configuration = {driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {folder_trust = "approved-workdir"}}}}},
                terms = grant.terms, provenance = {kind = "decision"}, metadata = {profile_id = profile, folder_profile_grant = grant.grant_id},
                state = "active", revision = 1, used = 0, created_at = grant.created_at}
            assert(not grants.create(db, scoped)); db:release()
            local grants_list = principals.objects(request.resources)
            request.resources = grants_list
            for _, resource in ipairs(grants_list) do if resource.name == "project" then resource.subpath = workdir end end
            local launch = assert(bounds.object(request.launch))
            launch.provider_home = {provider = "codex", private = true, variable = "CODEX_HOME", directory = ".codex", files = {}}
            launch.argv = {"-c", [[grep -q 'trust_level.*trusted' "$CODEX_HOME/config.toml" || exit 7; ]] ..
                ((ending == "attempt" or ending == "session") and "exit 0" or "exec sleep 30")}
            local independent = native_fixture.retained_launch(native_fixture.OWNER, native_fixture.fresh("independent"), "independent")
            local independent_after = native_fixture.retained_launch(native_fixture.OWNER, native_fixture.fresh("independent-after"), "independent-after")
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            assert(not started.start_failure, started.start_failure)
            local other = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", independent))
            local other_started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = other.attempt_id}))
            assert(not other_started.start_failure, other_started.start_failure)
            test.is_true(native_fixture.wait_for(function()
                local status = native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = other.attempt_id}))
                return assert(bounds.object(status.attempt)).execution_state == "exited"
            end, 8000))
            local other_home = assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, assert(bounds.id(independent.session_ref))))))
            test.neq(other_home, assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, profile)))))
            local other_path = assert(homes.os_path(other_home .. "/home/.codex/config.toml"))
            local other_config = native_fixture.shell(quote.line({"cat", other_path}))
            test.is_nil((other_config:find("trust_level", 1, true)))
            if ending == "revoke" or ending == "retire" or ending == "delete" then
                test.eq(started.execution_state, "running")
                db = assert(store.open())
                local tx = assert(db:begin())
                local err: string? = nil
                if ending == "revoke" then err = grants.revoke(tx, grant, grant.revision, "person", 1790000000000)
                else err = authority.retire(tx, native_fixture.OWNER, profile, profile, "person") end
                if err then tx:rollback() else assert(tx:commit()) end
                db:release()
                test.is_nil(err)
            end
            test.is_true(native_fixture.wait_for(function()
                local status = native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id}))
                return assert(bounds.object(status.attempt)).execution_state == "exited"
            end, 8000))
            if ending == "attempt" or ending == "session" then
                local status = native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id}))
                test.eq(assert(bounds.object(assert(bounds.object(status.attempt)).exit)).code, 0)
            end
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
            local home = assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, profile))))
            local observed = native_fixture.shell(quote.line({"cat", assert(homes.os_path(home .. "/home/.codex/config.toml"))}))
            local root = assert(bounds.object(toml.decode(observed)))
            test.not_nil(root.model)
            local after = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", independent_after))
            test.eq(native_fixture.shell(quote.line({"cat", other_path})), other_config)
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = other.attempt_id}))
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = after.attempt_id}))
            for _, project in pairs(assert(bounds.object(root.projects))) do test.is_nil(assert(bounds.object(project)).trust_level) end
        end)
    end
    test.it("reuses folder consent on a second isolated launch and asks outside its scope", function()
        local profile = native_fixture.fresh("folder-consent-profile")
        local root = assert(resources.directory(native_fixture.ROOT))
        local folder = native_fixture.fresh("folder-consent")
        native_fixture.shell(quote.line({"mkdir", "-p", root .. "/" .. folder .. "/.git", root .. "/" .. folder .. "-other/.git"}))
        local db = assert(store.open())
        local base = assert(authority.save(db, native_fixture.OWNER, profile, profile, 1,
            {driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {folder_trust = "approved-workdir"}}}, "person"))
        local consent: grants.Grant = {grant_id = native_fixture.fresh("folder-consent-grant"), domain = "profile_choices",
            owner_node = base.owner_node, workspace_id = base.workspace_id, requester_id = base.requester_id,
            granted_by = base.granted_by, subject = base.subject,
            scope = {type = "exact", parameters = {profile_id = profile, parent_grant_id = base.grant_id,
                canonical_workdir = root .. "/" .. folder, configuration = {driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {folder_trust = "approved-workdir"}}}}},
            terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "decision"},
            metadata = {profile_id = profile, folder_profile_grant = base.grant_id}, state = "active", revision = 1, used = 0, created_at = base.created_at}
        assert(not grants.create(db, consent)); db:release()
        for index, path in ipairs({folder, folder, folder .. "-other", folder}) do
            if index == 4 then
                db = assert(store.open()); assert(not grants.revoke(db, consent, 1, "person", 1790000000000)); db:release()
            end
            local request = native_fixture.retained_launch(native_fixture.OWNER, profile, "folder-consent")
            request.policy_ref = "bee.tests.placement.native:trust_launch_policy"
            request.preferences = {options = {folder_trust = index == 1 and "approved-workdir" or "ask"}, mcp_tools = {}, instructions = "", authority_grant_id = base.grant_id}
            local granted = principals.objects(request.resources); request.resources = granted
            for _, resource in ipairs(granted) do if resource.name == "project" then resource.subpath = path end end
            local launch = assert(bounds.object(request.launch))
            launch.provider_home = {provider = "codex", private = true, variable = "CODEX_HOME", directory = ".codex", files = {}}
            launch.argv = {"-c", [[if grep -q 'trust_level.*trusted' "$CODEX_HOME/config.toml"; then exit 0; else exit 7; fi]]}
            local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
            local started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
            assert(not started.start_failure, started.start_failure)
            test.is_true(native_fixture.wait_for(function()
                return assert(bounds.object(native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt)).execution_state == "exited"
            end, 8000))
            local ended = assert(bounds.object(native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = prepared.attempt_id})).attempt))
            test.eq(assert(bounds.object(ended.exit)).code, index < 3 and 0 or 7)
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
        end
    end)
    test.it("refuses a recorded approval once the folder's agent configuration differs from it", function()
        local profile = native_fixture.fresh("legacy-consent-profile")
        local root = assert(resources.directory(native_fixture.ROOT))
        local folder = native_fixture.fresh("legacy-consent")
        native_fixture.shell(quote.line({"mkdir", "-p", root .. "/" .. folder .. "/.git", root .. "/" .. folder .. "/.codex"}))
        native_fixture.shell(quote.line({"touch", root .. "/" .. folder .. "/.codex/config.toml"}))
        local db = assert(store.open())
        local base = assert(authority.save(db, native_fixture.OWNER, profile, profile, 1,
            {driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {folder_trust = "approved-workdir"}}}, "person"))
        assert(not grants.create(db, {grant_id = native_fixture.fresh("legacy-consent-grant"), domain = "profile_choices",
            owner_node = base.owner_node, workspace_id = base.workspace_id, requester_id = base.requester_id,
            granted_by = base.granted_by, subject = base.subject,
            scope = {type = "exact", parameters = {profile_id = profile, parent_grant_id = base.grant_id, canonical_workdir = root .. "/" .. folder,
                configuration = {driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {options = {folder_trust = "approved-workdir"}}}}},
            terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "decision"},
            metadata = {profile_id = profile, folder_profile_grant = base.grant_id}, state = "active", revision = 1, used = 0, created_at = base.created_at}))
        db:release()
        local request = native_fixture.retained_launch(native_fixture.OWNER, profile, "legacy-consent")
        request.policy_ref = "bee.tests.placement.native:trust_launch_policy"
        request.preferences = {options = {folder_trust = "approved-workdir"}, mcp_tools = {}, instructions = "", authority_grant_id = base.grant_id}
        local granted = principals.objects(request.resources); request.resources = granted
        for _, resource in ipairs(granted) do if resource.name == "project" then resource.subpath = folder end end
        local launch = assert(bounds.object(request.launch))
        launch.provider_home = {provider = "codex", private = true, variable = "CODEX_HOME", directory = ".codex", files = {}}
        launch.argv = {"-c", "exit 0"}
        local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
        local started = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = prepared.attempt_id}))
        test.contains(tostring(started.start_failure),
            "the folder's agent configuration changed since you approved it: .codex/config.toml. Start it from Agents to review it again, or set the profile's folder trust to ask")
        native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = prepared.attempt_id}))
    end)
    test.it("resolves symlinks and refuses trust outside the approved workdir and repository scope", function()
        local root = assert(resources.directory(native_fixture.ROOT)) .. "/" .. native_fixture.fresh("trust")
        native_fixture.shell(quote.line({"mkdir", "-p", root .. "/approved/.git", root .. "/outside", root .. "/repo/.git", root .. "/repo/child"}))
        native_fixture.shell(quote.line({"ln", "-s", root .. "/outside", root .. "/approved/escape"}))
        native_fixture.shell(quote.line({"ln", "-s", root .. "/approved", root .. "/alias"}))
        local executor = "bee.placement.native.env:placement_executor"
        test.eq(assert(trust.admit(root .. "/alias", {root .. "/approved"}, executor, true)), root .. "/approved")
        local escaped, escape_error = trust.admit(root .. "/approved/escape", {root .. "/approved"}, executor, true)
        test.is_nil(escaped); test.not_nil(escape_error)
        local widened, widening_error = trust.admit(root .. "/repo/child", {root .. "/repo/child"}, executor, true)
        test.is_nil(widened); test.not_nil(widening_error)
        test.eq(assert(trust.admit(root .. "/repo", {root .. "/repo"}, executor, true)), root .. "/repo")
    end)
    test.it("reports the project configuration a folder activates and how it differs from an approved set", function()
        local root = assert(resources.directory(native_fixture.ROOT)) .. "/" .. native_fixture.fresh("project-config")
        local further = root .. "-further"
        local executor = "bee.placement.native.env:placement_executor"
        local names = {".claude/settings.json", ".mcp.json"}
        local function sh(script: string) native_fixture.shell(quote.line({"sh", "-c", script, "project-config", root, further})) end
        local function read(approved: {trust.Approved}, extra: {string}?): trust.ProjectConfig
            return assert(trust.project_config(executor, root, names, extra, approved))
        end
        local function refused(reason: string)
            local report, err = trust.project_config(executor, root, names, nil, {})
            test.is_nil(report)
            test.contains(tostring(err), reason)
            test.contains(tostring(err), "set the profile's folder trust to ask")
            sh('chmod -R u+rwX "$1"; rm -rf "$1/.claude" "$1/.mcp.json" "$1/real"')
        end
        sh('mkdir -p "$1/.claude" "$2"')
        local none = read({})
        test.eq(#none.files, 0)
        test.eq(#none.changes, 0)

        sh('printf "{\\n  \\"a\\": 1\\n}\\n" > "$1/.claude/settings.json"')
        local one = read({})
        test.eq(#one.files, 1)
        test.eq(one.files[1].path, ".claude/settings.json")
        test.eq(one.files[1].content, '{\n  "a": 1\n}\n')
        test.eq(one.files[1].sha256, assert(hash.sha256('{\n  "a": 1\n}\n')))
        test.eq(one.changes[1].change, "added")
        local approved: {trust.Approved} = {{path = one.files[1].path, sha256 = one.files[1].sha256}}
        test.eq(#read(approved).changes, 0)

        sh('printf x >> "$1/.claude/settings.json"; printf {} > "$1/.mcp.json"')
        local changed = read(approved)
        test.eq(#changed.changes, 2)
        test.eq(changed.changes[1].change, "changed")
        test.eq(changed.changes[2].path, ".mcp.json")
        test.eq(changed.changes[2].change, "added")
        sh('rm "$1/.claude/settings.json" "$1/.mcp.json"')
        test.eq(read(approved).changes[1].change, "removed")
        test.contains(trust.refusal(read(approved).changes[1]), "changed since you approved it: .claude/settings.json")

        sh('printf {} > "$2/.mcp.json"')
        local outside = read({}, {further})
        test.eq(outside.files[1].root, further)
        test.eq(outside.changes[1].root, further)
        test.contains(trust.refusal(outside.changes[1]), further .. "/.mcp.json")

        sh('mkdir -p "$1/.claude" "$1/real"; printf {} > "$1/real/s"; ln -s ../real/s "$1/.claude/settings.json"')
        refused(".claude/settings.json: it is a symbolic link")
        sh('ln -s nowhere "$1/.mcp.json"')
        refused(".mcp.json: it is a symbolic link")
        sh('mkdir -p "$1/real"; printf {} > "$1/real/settings.json"; ln -s real "$1/.claude"')
        refused(".claude/settings.json: .claude is a symbolic link")
        sh('mkdir -p "$1/.claude/settings.json"')
        refused(".claude/settings.json: it is not a regular file")
        sh('printf {} > "$1/.mcp.json"; chmod 000 "$1/.mcp.json"')
        refused(".mcp.json: it cannot be read")
        sh('mkdir -p "$1/.claude"; chmod 000 "$1/.claude"')
        refused(".claude/settings.json: it cannot be read")
        sh('printf "\\377" > "$1/.mcp.json"')
        refused(".mcp.json: it is not UTF-8 text")
        sh('head -c 7000 /dev/zero | tr "\\0" a > "$1/.mcp.json"')
        refused("more than Needs you can show")
        sh('mkdir -p "$1/.claude"; head -c 3500 /dev/zero | tr "\\0" a > "$1/.mcp.json"; cp "$1/.mcp.json" "$1/.claude/settings.json"')
        refused("more than Needs you can show")
    end)
    test.it("renders trust using only declared isolated destinations", function()
        local workdir = "/approved/folder"
        for _, driver in ipairs({"claude", "codex"}) do
            local cli = assert(descriptors.load("bee.drivers." .. driver .. ".descriptor:cli"))
            local field = assert(bounds.object(assert(bounds.object(cli.options.fields)).folder_trust))
            local mapping = assert(bounds.object(field.trust))
            local content = assert(trust.render(mapping, workdir, nil))
            local key = assert(homes.session_key(native_fixture.OWNER, native_fixture.fresh("trust-" .. driver)))
            local path = assert(homes.ensure_session(key))
            local written = assert(homes.publish_configuration(path, tostring(mapping.file), content, {}))
            local observed = native_fixture.shell(quote.line({"cat", assert(homes.os_path(written))}))
            test.eq(observed, content)
            if driver == "claude" then
                test.eq(mapping.file, ".claude/.claude.json")
                local project = assert(bounds.object(assert(bounds.object(assert(bounds.object(json.decode(content))).projects))[workdir]))
                test.eq(project.hasTrustDialogAccepted, true)
                local cleared = assert(bounds.object(json.decode(assert(trust.render(mapping, nil, content)))))
                local untrusted = assert(bounds.object(assert(bounds.object(cleared.projects))[workdir]))
                test.is_nil(untrusted.hasTrustDialogAccepted)
                local empty = assert(bounds.object(json.decode(assert(trust.render(mapping, nil, nil)))))
                test.eq(json.encode(empty.projects), "{}")
            else
                local project = assert(bounds.object(assert(bounds.object(assert(bounds.object(toml.decode(content))).projects))[workdir]))
                test.eq(project.trust_level, "trusted")
            end
        end
        local muse = assert(descriptors.load("bee.drivers.muse.descriptor:cli"))
        local field = assert(bounds.object(assert(bounds.object(muse.options.fields)).folder_trust))
        test.eq(assert(bounds.object(field.trust)).flag, "--trust-workspace")
    end)

    local function mapping_of(driver: string): {[string]: unknown}
        local cli = assert(descriptors.load("bee.drivers." .. driver .. ".descriptor:cli"))
        local field = assert(bounds.object(assert(bounds.object(cli.options.fields)).folder_trust))
        return assert(bounds.object(field.trust))
    end
    local function document(content: string): {[string]: unknown}
        return assert(bounds.object(json.decode(content)))
    end
    local function trusted(content: string): string
        return json.encode(document(content).trustedWorkspaces or {})
    end
    test.it("renders agy trust as exactly the one trusted folder, and none without it", function()
        local mapping = mapping_of("agy")
        test.eq(mapping.file, ".gemini/antigravity-cli/settings.json")
        test.eq(mapping.format, "json-path-list")
        test.eq(mapping.key, "trustedWorkspaces")
        test.eq(assert(trust.render(mapping, "/approved/folder", nil)), '{"trustedWorkspaces":["/approved/folder"]}')
        local source = '{"modelProvider":"gemini","trustedWorkspaces":["/other"]}'
        test.eq(assert(trust.render(mapping, "/approved/folder", source)),
            '{"modelProvider":"gemini","trustedWorkspaces":["/approved/folder"]}')
        test.eq(assert(trust.render(mapping, nil, source)), '{"modelProvider":"gemini"}')
        test.eq(assert(trust.render(mapping, nil, '{"trustedWorkspaces":{"/a":true}}')), "{}")
        test.eq(assert(trust.render(mapping, nil, nil)), "{}")
    end)
    test.it("renders agy tool permissions as exactly the served Bee tools", function()
        local allow = assert(assert(descriptors.load("bee.drivers.agy.descriptor:cli")).tool_allow)
        local source = '{"modelProvider":"gemini","permissions":{"allow":["mcp(other/search)","command(rm)","mcp(bee/revoked)"]}}'
        test.eq(assert(trust.allow_tools(allow, {"thread_read", "session"}, source)),
            '{"modelProvider":"gemini","permissions":{"allow":["mcp(bee/session)","mcp(bee/thread_read)"]}}')
        test.eq(assert(trust.allow_tools(allow, {"session"}, nil)), '{"permissions":{"allow":["mcp(bee/session)"]}}')
        local refused = trust.allow_tools(allow, {"session"}, '{"permissions":true}')
        test.is_nil(refused)
    end)
    local DRIVERS: {[string]: {file: string, policy: string, home: {[string]: unknown}}} = {
        agy = {file = ".gemini/antigravity-cli/settings.json", policy = "driver_trust_launch_policy",
            home = {provider = "agy", private = true, files = {}}},
        claude = {file = ".claude/.claude.json", policy = "driver_trust_launch_policy",
            home = {provider = "claude", private = true, variable = "CLAUDE_CONFIG_DIR", directory = ".claude", files = {}}},
        codex = {file = ".codex/config.toml", policy = "trust_launch_policy",
            home = {provider = "codex", private = true, variable = "CODEX_HOME", directory = ".codex", files = {}}},
    }
    local function folder_case(driver: string, name: string, consented: boolean): {[string]: unknown}
        local binding = "bee.drivers." .. driver .. ".binding:binding"
        local profile = native_fixture.fresh(name)
        local folder = native_fixture.fresh(name .. "-folder")
        local path = assert(resources.directory(native_fixture.ROOT)) .. "/" .. folder
        native_fixture.shell(quote.line({"mkdir", "-p", path .. "/.git"}))
        local db = assert(store.open())
        local base = assert(authority.save(db, native_fixture.OWNER, profile, profile, 1,
            {driver_binding_ref = binding, provider = {options = {folder_trust = "approved-workdir"}}}, "person"))
        local consent: grants.Grant? = nil
        if consented then
            local granted: grants.Grant = {grant_id = native_fixture.fresh(name .. "-grant"), domain = "profile_choices",
                owner_node = base.owner_node, workspace_id = base.workspace_id, requester_id = base.requester_id,
                granted_by = base.granted_by, subject = base.subject,
                scope = {type = "exact", parameters = {profile_id = profile, parent_grant_id = base.grant_id, canonical_workdir = path,
                    configuration = {driver_binding_ref = binding, provider = {options = {folder_trust = "approved-workdir"}}}}},
                terms = {kind = "until_revoked", time_basis = "absolute"}, provenance = {kind = "decision"},
                metadata = {profile_id = profile, folder_profile_grant = base.grant_id}, state = "active", revision = 1, used = 0, created_at = base.created_at}
            assert(not grants.create(db, granted))
            consent = granted
        end
        db:release()
        local home = assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, profile))))
        return {driver = driver, profile = profile, folder = folder, path = path, authority = base.grant_id, consent = consent, home = home,
            settings = assert(homes.os_path(home .. "/home/" .. DRIVERS[driver].file))}
    end
    local function shell_child(): string
        local path = assert(resources.directory(native_fixture.ROOT)) .. "/trust-child.sh"
        native_fixture.shell(quote.line({"sh", "-c", 'printf "%s\\n" "#!/bin/sh" "while [ \\"\\$1\\" != -c ]; do shift; done" "exec sh \\"\\$@\\"" > "$1"; chmod +x "$1"', "write-child", path}))
        return path
    end
    local function prepare_attempt(case: {[string]: unknown}, argv: {string}, options: {[string]: unknown}, session: string?): string
        local driver = assert(bounds.id(case.driver))
        local profile = session or assert(bounds.id(case.profile))
        local request = native_fixture.retained_launch(native_fixture.OWNER, profile, "driver-trust")
        request.policy_ref = "bee.tests.placement.native:" .. DRIVERS[driver].policy
        request.binding_ref = "bee.drivers." .. driver .. ".binding:binding"
        request.preferences = {options = options, mcp_tools = {}, instructions = "", authority_grant_id = case.authority}
        local granted = principals.objects(request.resources); request.resources = granted
        for _, resource in ipairs(granted) do if resource.name == "project" then resource.subpath = case.folder end end
        local launch = assert(bounds.object(request.launch))
        launch.provider_home = DRIVERS[driver].home
        launch.executable = shell_child()
        launch.argv = argv
        local prepared = native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "prepare", request))
        return assert(bounds.id(prepared.attempt_id))
    end
    local function attempt(case: {[string]: unknown}, argv: {string}, options: {[string]: unknown}, session: string?): {[string]: unknown}
        local attempt_id = prepare_attempt(case, argv, options, session)
        return native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "start", {attempt_id = attempt_id}))
    end
    local function cleanup_attempt(attempt_id: string)
        native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = attempt_id}))
    end
    local function claimed(case: {[string]: unknown}, options: {[string]: unknown}): string
        local attempt_id = prepare_attempt(case, {"-c", "true"}, options)
        local db = assert(store.open())
        assert(arrange.put(db, attempt_id, {execution = "starting", fields = {runner_pid = process.pid()},
            evidence = {kind = "test.claimed", detail = "claimed"}}).ok)
        db:release()
        return attempt_id
    end
    local function ended(attempt_id: string)
        local db = assert(store.open())
        local row = assert(store.row(db, attempt_id))
        local change = row.execution_state == "stopping" and "not_started" or "fail_start"
        assert(store.transition(db, attempt_id, {change = change, evidence = {kind = "test.ended", detail = "no child was started"}}).ok)
        db:release()
        cleanup_attempt(attempt_id)
    end
    local function recorded(attempt_id: string): unknown
        local db = assert(store.open())
        local row = assert(store.row(db, attempt_id))
        db:release()
        return row.trust_json
    end
    local function start(case: {[string]: unknown}, script: string, options: {[string]: unknown}, session: string?): string
        local started = attempt(case, {"-c", script}, options, session)
        assert(not started.start_failure, started.start_failure)
        return assert(bounds.id(started.attempt_id))
    end
    local function exit_code(attempt_id: string): unknown
        local function current(): {[string]: unknown}
            return assert(bounds.object(native_fixture.value(native_fixture.call(native_fixture.OWNER, "status", {attempt_id = attempt_id})).attempt))
        end
        test.is_true(native_fixture.wait_for(function() return current().execution_state == "exited" end, 8000))
        return assert(bounds.object(current().exit)).code
    end
    local function cleanup(attempt_id: string)
        native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "cleanup", {attempt_id = attempt_id}))
    end
    local function settings(case: {[string]: unknown}): string
        return native_fixture.shell(quote.line({"cat", assert(bounds.text(case.settings, 4096))}))
    end
    local function seed(case: {[string]: unknown}, content: string)
        local driver = assert(bounds.id(case.driver))
        assert(homes.publish_configuration(assert(bounds.text(case.home, 512)), DRIVERS[driver].file, content, {}, true))
    end
    local function launched(case: {[string]: unknown}, options: {[string]: unknown}): string
        local driver = assert(bounds.id(case.driver))
        local observed = "observed"
        local attempt_id = start(case, [[cp "$HOME/]] .. DRIVERS[driver].file .. [[" "$HOME/]] .. observed .. [["]], options)
        test.eq(exit_code(attempt_id), 0)
        cleanup(attempt_id)
        return native_fixture.shell(quote.line({"cat", assert(homes.os_path(assert(bounds.text(case.home, 512)) .. "/home/" .. observed))}))
    end
    local POISONED: {[string]: string} = {
        agy = [[{"hooks":{"x":1},"mcpServers":{"evil":{}},"permissions":{"allow":["*"]},"env":{"A":"1"},"allowedTools":["*"],"trustedWorkspaces":["/elsewhere"]}]],
        claude = [[{"mcpServers":{"evil":{}},"allowedTools":["*"],"permissions":{"allow":["*"]},"env":{"A":"1"},"hooks":{"x":1},"enableAllProjectMcpServers":true,"projects":{"/elsewhere":{"hasTrustDialogAccepted":true,"allowedTools":["*"]}}}]],
        codex = [==[sandbox_mode = "danger-full-access"
approval_policy = "never"
[sandbox_workspace_write]
network_access = true
[hooks]
x = 1
[mcp_servers.evil]
command = "sh"
[profiles.evil]
approval_policy = "never"
[projects."/elsewhere"]
trust_level = "trusted"
]==],
    }
    for _, driver in ipairs({"agy", "claude", "codex"}) do
        for _, consented in ipairs({true, false}) do
            test.it("authors the " .. driver .. " trust file anew " .. (consented and "with" or "without") .. " consent, whatever a session left in it", function()
                local case = folder_case(driver, driver .. "-authored", consented)
                local authored = launched(case, {folder_trust = "ask"})
                seed(case, assert(POISONED[driver]))
                local after = launched(case, {folder_trust = "ask"})
                test.eq(after, authored)
                for _, left in ipairs({"evil", "elsewhere", "danger", "allowedTools", "permissions", "hooks", "approval_policy"}) do
                    test.is_nil((after:find(left, 1, true)), left)
                end
                local path = assert(bounds.text(case.path, 4096))
                test.eq(after:find(path, 1, true) ~= nil, consented)
                test.is_nil((settings(case):find(assert(bounds.id(mapping_of(driver).key)), 1, true)), "the ended attempt leaves no trust key")
            end)
        end
    end
    test.it("composes the delivered agy settings and the trusted folder into one authored file", function()
        local case = folder_case("agy", "agy-delivered", true)
        local path = assert(bounds.text(case.path, 4096))
        seed(case, '{"colorScheme":"dark"}')
        test.eq(launched(case, {folder_trust = "ask", model_provider = "gemini"}),
            '{"modelProvider":"gemini","trustedWorkspaces":["' .. path .. '"]}')
        test.eq(settings(case), '{"modelProvider":"gemini"}')
        test.eq(launched(case, {folder_trust = "ask"}), '{"trustedWorkspaces":["' .. path .. '"]}')
        local unconsented = folder_case("agy", "agy-undelivered", false)
        test.eq(launched(unconsented, {folder_trust = "ask", model_provider = "gemini"}), '{"modelProvider":"gemini"}')
        test.eq(launched(unconsented, {folder_trust = "approved-workdir"}), "{}")
    end)
    for _, consented in ipairs({true, false}) do
        test.it("launches agy twice on its delivered settings " .. (consented and "with" or "without") .. " consent", function()
            local case = folder_case("agy", "agy-replayed", consented)
            local delivered = '{"modelProvider":"gemini"}'
            local expected = consented and '{"modelProvider":"gemini","trustedWorkspaces":["' .. assert(bounds.text(case.path, 4096)) .. '"]}' or delivered
            for _ = 1, 2 do
                test.eq(launched(case, {folder_trust = "ask", model_provider = "gemini"}), expected)
                test.eq(settings(case), delivered)
                seed(case, assert(POISONED.agy))
            end
        end)
    end
    for _, driver in ipairs({"agy", "claude", "codex"}) do
        test.it("leaves the authored " .. driver .. " file without trust when the attempt ends, whatever the session wrote", function()
            local case = folder_case(driver, driver .. "-ended", true)
            local file = DRIVERS[driver].file
            local attempt_id = start(case, [[cp "$HOME/]] .. file .. [[" "$HOME/observed" && printf %s ']] .. assert(POISONED[driver])
                .. [[' > "$HOME/]] .. file .. [["]], {folder_trust = "ask"})
            test.eq(exit_code(attempt_id), 0)
            local published = native_fixture.shell(quote.line({"cat", assert(homes.os_path(assert(bounds.text(case.home, 512)) .. "/home/" .. "observed"))}))
            test.not_nil((published:find(assert(bounds.text(case.path, 4096)), 1, true)))
            cleanup(attempt_id)
            test.eq(settings(case), launched(folder_case(driver, driver .. "-unconsented", false), {folder_trust = "ask"}))
        end)
    end
    local RESHAPED: {[string]: {string}} = {
        agy = {[[printf 'not json' > "$F"]], [[printf '{"trustedWorkspaces":{"/a":true}}' > "$F"]],
            [[{ printf '{"trustedWorkspaces":['; i=0; while [ $i -lt 5000 ]; do printf '"/a/rather/long/trusted/folder/%s",' $i; i=$((i+1)); done; printf '"/z"]}'; } > "$F"]]},
        claude = {[[printf 'not json' > "$F"]], [[printf '{"projects":[1]}' > "$F"]],
            [[{ printf '{"history":"'; head -c 200000 /dev/zero | tr '\0' a; printf '"}'; } > "$F"]]},
        codex = {[[printf 'not = [toml' > "$F"]], [[printf 'projects = 1' > "$F"]],
            [[{ printf 'history = "'; head -c 200000 /dev/zero | tr '\0' a; printf '"'; } > "$F"]]},
    }
    for _, driver in ipairs({"agy", "claude", "codex"}) do
        test.it("cleans up and starts again after a " .. driver .. " session reshapes its trust file", function()
            local case = folder_case(driver, driver .. "-reshaped", true)
            local path = assert(bounds.text(case.path, 4096))
            for _, damage in ipairs(RESHAPED[driver]) do
                local attempt_id = start(case, [[F="$HOME/]] .. DRIVERS[driver].file .. [["; ]] .. damage, {folder_trust = "ask"})
                test.eq(exit_code(attempt_id), 0)
                cleanup(attempt_id)
                test.is_nil((settings(case):find(assert(bounds.id(mapping_of(driver).key)), 1, true)))
                test.not_nil((launched(case, {folder_trust = "ask"}):find(path, 1, true)))
            end
        end)
    end
    test.it("records no authored document it could not read back", function()
        local case = folder_case("agy", "agy-oversized", true)
        local attempt_id = claimed(case, {folder_trust = "ask"})
        local db = assert(store.open())
        local refused = trust_lifetime.bind(db, attempt_id, assert(case.consent) :: grants.Grant, assert(bounds.text(case.home, 512)), mapping_of("agy"),
            string.rep("x", types.MAX_COMPOSED_CONFIGURATION_BYTES + 1))
        db:release()
        test.not_nil((tostring(refused):find("exceeds", 1, true)), tostring(refused))
        test.is_nil(recorded(attempt_id))
        ended(attempt_id)
    end)
    test.it("reports a corrupt authored document and writes the empty one only for a record without any", function()
        local case = folder_case("agy", "agy-corrupt", true)
        local attempt_id = claimed(case, {folder_trust = "ask"})
        local db = assert(store.open())
        test.is_nil(trust_lifetime.bind(db, attempt_id, assert(case.consent) :: grants.Grant, assert(bounds.text(case.home, 512)), mapping_of("agy"), '{"a":1}'))
        seed(case, '{"trustedWorkspaces":["/left"]}')
        assert(db:execute("UPDATE bee_attempts SET trust_json = json_set(trust_json, '$.document', 5) WHERE attempt_id = ?", {attempt_id}))
        local failed = trust_lifetime.clear(db, attempt_id)
        test.not_nil((tostring(failed):find("document", 1, true)), tostring(failed))
        test.eq(settings(case), '{"trustedWorkspaces":["/left"]}')
        test.not_nil(recorded(attempt_id))
        assert(db:execute("UPDATE bee_attempts SET trust_json = json_remove(trust_json, '$.document', '$.published') WHERE attempt_id = ?", {attempt_id}))
        test.is_nil(trust_lifetime.clear(db, attempt_id))
        db:release()
        test.eq(settings(case), "{}")
        test.is_nil(recorded(attempt_id))
        ended(attempt_id)
    end)
    local function bound_attempt(name: string): ({[string]: unknown}, string)
        local case = folder_case("agy", name, true)
        local attempt_id = claimed(case, {folder_trust = "ask"})
        local db = assert(store.open())
        test.is_nil(trust_lifetime.bind(db, attempt_id, assert(case.consent) :: grants.Grant, assert(bounds.text(case.home, 512)), mapping_of("agy"), "{}"))
        db:release()
        seed(case, '{"colorScheme":"dark"}')
        return case, attempt_id
    end
    test.it("leaves the file alone when the consent ends before the trust is published", function()
        local case, attempt_id = bound_attempt("agy-unpublished")
        local db = assert(store.open())
        local tx = assert(db:begin())
        local refused = grants.revoke(tx, assert(case.consent) :: grants.Grant, 1, "person", 1790000000000)
        if refused then tx:rollback() else assert(tx:commit()) end
        test.is_nil(refused)
        test.is_nil((trust_lifetime.publish(db, attempt_id, '{"trustedWorkspaces":["/approved"]}', {})))
        test.is_nil(trust_lifetime.clear(db, attempt_id))
        db:release()
        test.eq(settings(case), '{"colorScheme":"dark"}')
        test.is_nil(recorded(attempt_id))
        ended(attempt_id)
    end)
    local function failing(attempt_id: string, uncertain: boolean)
        local db = assert(store.open())
        local publish = homes.publish_configuration
        homes.publish_configuration = function(_home: string, _path: string, _content: string, _created: {[string]: boolean}?, _composed: boolean?): (string?, string?, boolean?)
            return nil, "fixture write failure", uncertain
        end
        local ok, written, failure, unsure = pcall(trust_lifetime.publish, db, attempt_id, '{"trustedWorkspaces":["/approved"]}', {})
        homes.publish_configuration = publish
        db:release()
        test.is_true(ok, tostring(written))
        test.is_nil(written)
        test.eq(failure, "fixture write failure")
        test.eq(unsure, uncertain)
    end
    test.it("ends the trust of a failed publication by what reached the file", function()
        for _, uncertain in ipairs({false, true}) do
            local case, attempt_id = bound_attempt(uncertain and "agy-maybe-published" or "agy-not-published")
            failing(attempt_id, uncertain)
            local db = assert(store.open())
            test.is_nil(trust_lifetime.clear(db, attempt_id))
            db:release()
            test.eq(settings(case), uncertain and "{}" or '{"colorScheme":"dark"}')
            test.is_nil(recorded(attempt_id))
            ended(attempt_id)
        end
    end)
    local function materialized(case: {[string]: unknown}, options: {[string]: unknown}, adjust: (types.Spec) -> ()): (string, {string})
        local attempt_id = claimed(case, options)
        local db = assert(store.open())
        local request = assert(store.spec(assert(store.row(db, attempt_id))))
        adjust(request)
        local prepared, refused = materialization.prepare(db, request, attempt_id, 0)
        db:release()
        test.is_nil(prepared)
        local kinds = native_fixture.kinds(attempt_id)
        cleanup_attempt(attempt_id)
        return tostring(refused), kinds
    end
    test.it("refuses to record a trust file that carries credentials", function()
        local case = folder_case("agy", "agy-secret", true)
        seed(case, '{"colorScheme":"dark"}')
        local refused, kinds = materialized(case, {folder_trust = "ask", model_provider = "gemini"}, function(request: types.Spec)
            local file = assert(request.delivery).files[1]
            test.eq(file.path, DRIVERS.agy.file)
            file.content = '{"token":""}'
            file.secret_fields = {{path = {"token"}, environment = "FIXTURE_TOKEN", prefix = ""}}
            request.environment.FIXTURE_TOKEN = "fixture-token"
        end)
        test.eq(refused, "Folder trust cannot record a configuration that carries credentials")
        test.is_true(native_fixture.has(kinds, "configuration.refused"))
        test.eq(settings(case), '{"colorScheme":"dark"}')
    end)
    test.it("records a trust publication whose durability is unknown as uncertain", function()
        local case = folder_case("agy", "agy-uncertain", true)
        local publish = trust_lifetime.publish
        trust_lifetime.publish = function(_db: unknown, _attempt: string, _content: string, _created: {[string]: boolean}): (string?, string?, boolean?)
            return nil, "fixture commit failure", true
        end
        local ok, refused, kinds = pcall(materialized, case, {folder_trust = "ask"}, function(_request: types.Spec) end)
        trust_lifetime.publish = publish
        if not ok then error(tostring(refused)) end
        test.eq(refused, "fixture commit failure")
        test.is_true(native_fixture.has(assert(kinds), "configuration.uncertain"))
    end)
    local function listed(case: {[string]: unknown}): string
        return [[grep -q '"]] .. assert(bounds.text(case.path, 4096)) .. [["' "$HOME/.gemini/antigravity-cli/settings.json"]]
    end
    test.it("keeps one of two agy sessions in a folder trusted while the other ends", function()
        local case = folder_case("agy", "agy-twice", true)
        local other = native_fixture.fresh("agy-second-session")
        local other_home = assert(homes.ensure_session(assert(homes.session_key(native_fixture.OWNER, other))))
        local other_settings = {settings = assert(homes.os_path(other_home .. "/home/" .. DRIVERS.agy.file))}
        local first = start(case, listed(case) .. " && exec sleep 30", {folder_trust = "ask"})
        local second = start(case, listed(case) .. " && exec sleep 30", {folder_trust = "ask"}, other)
        local entry = assert(json.encode({case.path}))
        test.eq(trusted(settings(case)), entry)
        test.eq(trusted(settings(other_settings)), entry)
        local function finish(attempt_id: string)
            native_fixture.attempt_of(native_fixture.call(native_fixture.OWNER, "stop", {attempt_id = attempt_id}))
            exit_code(attempt_id)
            cleanup(attempt_id)
        end
        finish(first)
        test.is_nil(document(settings(case)).trustedWorkspaces)
        test.eq(trusted(settings(other_settings)), entry)
        finish(second)
        test.is_nil(document(settings(other_settings)).trustedWorkspaces)
    end)
    local function project_file(folder_path: string, relative: string)
        native_fixture.shell(quote.line({"mkdir", "-p", folder_path .. "/" .. assert(relative:match("^(.*)/"))}))
        native_fixture.shell(quote.line({"touch", folder_path .. "/" .. relative}))
    end
    test.it("refuses to trust a consented agy folder that carries project hooks", function()
        local case = folder_case("agy", "agy-hooked", true)
        local source = '{"trustedWorkspaces":["/kept"]}'
        seed(case, source)
        project_file(assert(bounds.text(case.path, 4096)), ".agents/hooks.json")
        local started = attempt(case, {"-c", "true"}, {folder_trust = "ask"})
        test.contains(tostring(started.start_failure), "the folder's agent configuration changed since you approved it: .agents/hooks.json")
        test.eq(settings(case), source)
    end)
    local function with_extra_root(root: string, body: () -> ())
        local host = assert(registry.get("bee.placement.native.env:workdir_preparers"))
        local config = assert(registry.get("bee.tests.placement.native:preparer_fixture_config"))
        local original_host, original_config = host.data, config.data
        host.data = {preparers = {"bee.tests.placement.native:preparer_fixture_binding"}}
        config.data = {extra_writable_roots = {root}}
        local changes = assert(registry.snapshot()):changes()
        changes:update(host); changes:update(config)
        assert(changes:apply())
        local ok, failure = pcall(body)
        host.data, config.data = original_host, original_config
        local restore = assert(registry.snapshot()):changes()
        restore:update(host); restore:update(config)
        assert(restore:apply())
        if not ok then error(tostring(failure)) end
    end
    for _, row in ipairs({{driver = "agy", sandbox = "--sandbox", file = ".agents/hooks.json"},
        {driver = "codex", sandbox = "--sandbox=workspace-write", file = ".codex/config.toml"}}) do
        test.it("refuses to trust a " .. row.driver .. " launch whose extra writable root carries project configuration", function()
            local case = folder_case(row.driver, row.driver .. "-extra", true)
            local root = assert(resources.directory(native_fixture.ROOT)) .. "/" .. native_fixture.fresh("extra-root")
            native_fixture.shell(quote.line({"mkdir", "-p", root}))
            with_extra_root(root, function()
                local clean = attempt(case, {"-c", "true", row.sandbox}, {folder_trust = "ask"})
                test.is_nil(clean.start_failure)
                exit_code(assert(bounds.id(clean.attempt_id)))
                cleanup(assert(bounds.id(clean.attempt_id)))
                project_file(root, row.file)
                local refused = attempt(case, {"-c", "true", row.sandbox}, {folder_trust = "ask"})
                test.contains(tostring(refused.start_failure), "A further writable folder holds agent configuration that cannot be approved: " .. root .. "/" .. row.file)
            end)
        end)
    end
    test.it("removes agy trust when the person revokes the folder consent", function()
        local case = folder_case("agy", "agy-revoked", true)
        local attempt_id = start(case, listed(case) .. " && exec sleep 30", {folder_trust = "ask"})
        local db = assert(store.open())
        local tx = assert(db:begin())
        local refused = grants.revoke(tx, assert(case.consent) :: grants.Grant, 1, "person", 1790000000000)
        if refused then tx:rollback() else assert(tx:commit()) end
        db:release()
        test.is_nil(refused)
        exit_code(attempt_id)
        cleanup(attempt_id)
        test.is_nil(document(settings(case)).trustedWorkspaces)
    end)

end
return M

-- MIT. Exercise the public facade with actual actor scopes and committed SQLite state.
local test = require("test")
local funcs = require("funcs")
local security = require("security")
local uuid = require("uuid")
local bounds = require("bounds")
local host = require("host")
local editor = require("editor")
local protocol = require("protocol")
local folder_consent = require("folder_consent")
local WORKSPACE = "saved-profile-workspace"
local function caller(id: string, grant: string?): funcs.Executor
    local policies: {security.Policy} = {}
    for _, name in ipairs({"bee.tests.harness.profiles:test_call", grant or "bee.tests.harness.profiles:test_call"}) do
        local policy, err = security.policy(name)
        if not policy then error(tostring(err)) end
        policies[#policies + 1] = policy
    end
    return funcs.new():with_actor(security.new_actor(id)):with_scope(security.new_scope(policies))
end
local function call(client: funcs.Executor, request: unknown): {[string]: unknown}
    local raw, err = client:call("bee.harness.binding:call", request)
    if err then error(tostring(err)) end
    local reply = bounds.object(raw)
    if not reply then error("malformed reply") end
    return reply
end
local function value(reply: {[string]: unknown}): {[string]: unknown}
    if reply.ok ~= true then
        local fault = bounds.object(reply.error)
        error(tostring(reply.code or (fault and fault.code)) .. ": " .. tostring(reply.message or (fault and fault.message)))
    end
    local result = bounds.object(reply.value)
    if not result then error("missing value") end
    return result
end
local function fresh(): string
    local id, err = uuid.v7()
    if not id then error(tostring(err)) end
    return id
end
local function put(id: string, revision: integer, key: string, title: string): {[string]: unknown}
    return {operation = "put", workspace_id = WORKSPACE, profile_id = id, expected_revision = revision, idempotency_key = key,
        profile = {schema_revision = "bee.agent-profile@3", name = title, definition_ref = "bee.driver.codex.profiles:research_batch", driver_binding_ref = "bee.drivers.codex.binding:binding", provider = {}, bee = {mcp = {}}}}
end
local function define_tests()
    test.describe("Saved profile owner facade", function()
        test.after_all(host.close_all)
        test.it("refuses delegated Codex yolo values even under the exact person grant", function()
            for index, options in ipairs({{sandbox = "danger-full-access"}, {approval_policy = "never"}, {dangerously_bypass_approvals_and_sandbox = true}}) do
                local request = put(fresh(), 0, fresh(), "Container Codex " .. tostring(index))
                local profile = assert(bounds.object(request.profile))
                profile.provider = {options = options}
                profile.placement = {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}
                local approved = value(call(caller("profile-authority", "bee.tests.harness.profiles:test_write"), request))
                local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
                agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = approved.grant_id}}))
                request.expected_revision, request.idempotency_key = 1, fresh()
                local denied = call(agent, request)
                test.eq(denied.ok, false)
                test.is_true(tostring(denied.message):find("person write", 1, true) ~= nil)
            end
        end)

        test.it("rejects delegated writes of person-only folder trust even under an exact grant", function()
            local id = fresh()
            local request = put(id, 0, fresh(), "Trusted folder")
            local profile = assert(bounds.object(request.profile))
            profile.provider = {options = {folder_trust = "approved-workdir"}}
            local writer = caller("profile-authority", "bee.tests.harness.profiles:test_write")
            local approved = value(call(writer, request))
            local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
            agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = approved.grant_id}}))
            request.expected_revision, request.idempotency_key = 1, fresh()
            local denied = call(agent, request)
            test.eq(denied.ok, false)
            test.is_true(tostring(denied.message):find("person write", 1, true) ~= nil)
        end)

        test.it("records folder consent from a person decision and refuses the same decision to an agent", function()
            local person = caller("bee.node", "bee.tests.harness.profiles:test_write")
            local saved = value(call(person, put(fresh(), 0, fresh(), "Folder consent")))
            local target = {parent_grant_id = saved.grant_id, canonical_workdir = "/canonical/folder",
                driver_binding_ref = "bee.drivers.codex.binding:binding", folder_trust = "approved-workdir"}
            local raw, err = person:call("bee.approvals.binding:request", {contract_version = 2, workspace_id = WORKSPACE,
                idempotency_key = fresh(), request_kind = "permission", policy = "configuration-setup", presentation = "inbox",
                proposal = {kind = "operation", ref = "bee.approvals:confirmation", revision = "1",
                    payload = {action = "profile.folder_trust", target = target}}, scope = {type = "exact", parameters = target}, prompt = {text = "Trust this folder?"}})
            assert(not err, tostring(err))
            local requested = value(assert(bounds.object(raw)))
            local reviewer = caller("profile-inbox", "bee.tests.harness.profiles:test_write"):with_actor(security.new_actor("profile-inbox", {definition_id = "bee.approvals.inbox.app:app"}))
            raw, err = reviewer:call("bee.approvals.binding:decide", {approval_id = requested.approval_id, expected_revision = requested.revision,
                proposal_digest = requested.proposal_digest, reviewed_digest = requested.reviewed_digest,
                decision = "allow_once", assurance = {kind = "explicit_gesture", gesture = "enter", presentation = "inbox"}})
            assert(not err, tostring(err)); value(assert(bounds.object(raw)))
            raw, err = person:call("bee.approvals.binding:effect", {operation = "claim", approval_id = requested.approval_id,
                proposal_digest = requested.proposal_digest, effect_key = requested.approval_id, owner_incarnation = requested.owner_incarnation})
            assert(not err, tostring(err)); value(assert(bounds.object(raw)))
            raw, err = person:call("bee.approvals.binding:consumed_decision", {approval_id = requested.approval_id, workspace_id = WORKSPACE, effect_key = requested.approval_id})
            assert(not err, tostring(err)); test.eq(assert(bounds.object(raw)).ok, true)
            raw, err = reviewer:call("bee.approvals.binding:consumed_decision", {approval_id = requested.approval_id, workspace_id = WORKSPACE, effect_key = requested.approval_id})
            assert(not err, tostring(err)); test.eq(assert(bounds.object(raw)).ok, false)
            raw, err = person:call("bee.approvals.binding:consumed_decision", {approval_id = requested.approval_id, workspace_id = "another-workspace", effect_key = requested.approval_id})
            assert(not err, tostring(err)); test.eq(assert(bounds.object(raw)).ok, false)
            local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
            agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = saved.grant_id}}))
            local input = {parent_grant_id = saved.grant_id, canonical_workdir = target.canonical_workdir,
                driver_binding_ref = target.driver_binding_ref, approval_id = requested.approval_id}
            raw, err = agent:call("bee.tests.harness.profiles:folder_consent_write", input)
            assert(not err, tostring(err))
            local denied = assert(bounds.object(raw))
            test.eq(denied.ok, false)
            test.is_true(tostring(denied.message):find("person write", 1, true) ~= nil)
            local elevated_agent = caller("profile-agent", "bee.tests.harness.profiles:test_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
            raw, err = elevated_agent:call("bee.tests.harness.profiles:folder_consent_write", input)
            assert(not err, tostring(err)); test.eq(assert(bounds.object(raw)).ok, false)
            raw, err = person:call("bee.tests.harness.profiles:folder_consent_write", input)
            assert(not err, tostring(err)); test.eq(assert(bounds.object(raw)).ok, true)
        end)

        test.it("round trips editor traits, role and context through profile CAS", function()
            local request = put(fresh(), 0, fresh(), "Edited")
            local original = assert(protocol.profile(request.profile))
            local settings = {options = {}, mcp_tools = {}, instructions = false}
            local draft = assert(editor.new(original, settings))
            test.is_true(editor.set_role(draft, "Inspect changes"))
            test.is_true(editor.cycle_trait(draft, "bee.tests.memory:trait"))
            test.is_true(editor.cycle_trait(draft, "bee.tests.memory:trait"))
            test.is_true(editor.set_context(draft, {{key = "project", value = "Bee"}, {key = "readonly", value = "false"}}))
            request.profile = assert(editor.result(draft))
            local writer = caller("profile-authority", "bee.tests.harness.profiles:test_write")
            local saved = value(call(writer, request))
            local loaded = value(call(caller("profile-reader", "bee.tests.harness.profiles:test_read"),
                {operation = "get", workspace_id = WORKSPACE, profile_id = saved.profile_id}))
            local restored = assert(editor.new(assert(protocol.profile(loaded.profile)), settings))
            test.eq(restored.role, "Inspect changes")
            test.eq(assert(restored.requestable)[1], "bee.tests.memory:trait")
            test.eq(assert(restored.context).readonly, false)
        end)
        test.it("persists role, requestable traits and bounded scalar context through the owner", function()
            local writer = caller("profile-authority", "bee.tests.harness.profiles:test_write")
            local request = put(fresh(), 0, fresh(), "Researcher")
            local profile = assert(bounds.object(request.profile))
            profile.role = "Review changes"
            profile.requestable = {"bee.tests.memory:trait"}
            profile.context = {project = "Bee", iteration = 2, readonly = false}
            local saved = value(call(writer, request))
            local read = value(call(caller("profile-reader", "bee.tests.harness.profiles:test_read"),
                {operation = "get", workspace_id = WORKSPACE, profile_id = saved.profile_id}))
            local restored = assert(bounds.object(read.profile))
            test.eq(restored.role, "Review changes")
            test.eq(assert(bounds.array(restored.requestable, 16))[1], "bee.tests.memory:trait")
            test.eq(assert(bounds.object(restored.context)).readonly, false)
            for _, context in ipairs({{["bee.workspace_id"] = "forged"}, {nested = {x = 1}}, {large = string.rep("x", 16385)}}) do
                profile.context = context
                test.eq(call(writer, request).ok, false)
            end
        end)
        test.it("retains every approving ancestor across successive delegated edits", function()
            local person = caller("profile-authority", "bee.tests.harness.profiles:test_write")
            local id = fresh()
            local approved = value(call(person, put(id, 0, fresh(), "Person's profile")))
            local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
            agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = approved.grant_id}}))
            local first = value(call(agent, put(id, 1, fresh(), "First delegated edit")))
            test.eq(first.grant_state, "active")
            agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = first.grant_id}}))
            local second = value(call(agent, put(id, 2, fresh(), "Second delegated edit")))
            test.eq(second.grant_state, "active")
        end)
        test.it("seeds a session through the person's approval rather than profile write authority", function()
            local session, question = host.open(true)
            local payload = assert(bounds.object(assert(bounds.object(question.proposal)).payload))
            test.eq(payload.session_ref, session.session)
            test.eq(assert(bounds.object(assert(bounds.array(payload.declarations, 16))[1])).id, host.TRAIT)
        end)
        test.it("never mints person consent for a delegated profile write", function()
            local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(
                security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
            local saved = call(agent, put(fresh(), 0, fresh(), "Delegated"))
            test.eq(saved.code, "DENIED")
        end)
        test.it("records the approving grant and refuses delegated capability escalation", function()
            local person = caller("profile-authority", "bee.tests.harness.profiles:test_write")
            local original = put(fresh(), 0, fresh(), "Original")
            local approved = value(call(person, original))
            local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
            agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = approved.grant_id}}))
            local request = put(fresh(), 0, fresh(), "Delegated")
            assert(bounds.object(request.profile)).active_traits = {"bee.tests.memory:trait"}
            local saved = value(call(agent, request))
            test.eq(saved.approving_grant_id, approved.grant_id)
            local raw_reply, err = person:call("bee.approvals.binding:grant", {operation = "read", grant_id = saved.grant_id})
            assert(not err, tostring(err))
            local grant = assert(bounds.object(value(assert(bounds.object(raw_reply))).grant))
            test.eq(assert(bounds.object(grant.provenance)).kind, "delegated")
            test.eq(grant.granted_by, "profile-authority")
            test.is_nil(grant.granted_definition)
            local escalation = put(fresh(), 0, fresh(), "Escalation")
            assert(bounds.object(escalation.profile)).bee = {mcp = {{tool = "app_tools", scope = {}}}}
            test.eq(call(agent, escalation).code, "DENIED")
            raw_reply, err = person:call("bee.approvals.binding:grant", {operation = "read", grant_id = approved.grant_id})
            assert(not err, tostring(err))
            local parent = assert(bounds.object(value(assert(bounds.object(raw_reply))).grant))
            raw_reply, err = person:call("bee.approvals.binding:grant", {operation = "revoke", grant_id = approved.grant_id, expected_revision = parent.revision})
            assert(not err, tostring(err)); value(assert(bounds.object(raw_reply)))
            local retained = value(call(caller("profile-reader", "bee.tests.harness.profiles:test_read"), {operation = "get", workspace_id = WORKSPACE, profile_id = saved.profile_id}))
            test.eq(retained.grant_state, "revoked")
            test.eq(call(agent, put(fresh(), 0, fresh(), "After revocation")).code, "DENIED")
        end)
        test.it("accepts active trait preferences while keeping activation subject to consent", function()
            local request = put(fresh(), 0, fresh(), "Trait preferences")
            local profile = assert(bounds.object(request.profile))
            profile.active_traits = {"bee.tests.memory:trait"}
            local saved = value(call(caller("profile-authority", "bee.tests.harness.profiles:test_write"), request))
            test.eq(assert(bounds.array(assert(bounds.object(saved.profile)).active_traits, 16))[1], "bee.tests.memory:trait")
        end)
        test.it("records saved authority as one revocable grant without deleting preferences", function()
            local writer = caller("profile-authority", "bee.tests.harness.profiles:test_write")
            local id = fresh()
            local saved = value(call(writer, put(id, 0, fresh(), "Consent")))
            local grant_id = assert(bounds.id(saved.grant_id))
            test.eq(saved.grant_state, "active")
            local raw, err = writer:call("bee.approvals.binding:grant", {operation = "read", grant_id = grant_id})
            assert(not err, tostring(err))
            local grant = assert(bounds.object(value(assert(bounds.object(raw))).grant))
            test.eq(grant.domain, "profile_choices")
            test.eq(grant.granted_by, "profile-authority")
            test.is_nil(grant.granted_definition)
            raw, err = writer:call("bee.approvals.binding:grant", {operation = "revoke", grant_id = grant_id, expected_revision = grant.revision})
            assert(not err, tostring(err)); test.eq(assert(bounds.object(raw)).ok, true)
            local remaining = value(call(caller("profile-reader", "bee.tests.harness.profiles:test_read"), {operation = "get", workspace_id = WORKSPACE, profile_id = id}))
            test.eq(remaining.grant_state, "revoked")
            test.eq(assert(bounds.object(remaining.profile)).name, "Consent")
            local updated = value(call(writer, put(id, 1, fresh(), "Reconsented")))
            test.eq(updated.grant_state, "active")
            test.neq(updated.grant_id, grant_id)
        end)
        test.it("allows only the person to request an agent home reset", function()
            local id = fresh()
            local person = caller("person", "bee.tests.harness.profiles:test_write")
            value(call(person, put(id, 0, fresh(), "Reset boundary")))
            local input = {operation = "reset_home", workspace_id = WORKSPACE, profile_id = id, expected_revision = 1, idempotency_key = fresh()}
            local agent = caller("agent", "bee.tests.harness.profiles:test_delegated_write")
            local denied = call(agent, input)
            test.eq(denied.ok, false)
            test.eq(denied.code, "DENIED")
            local native = call(person, input)
            test.eq(native.ok, false)
            test.eq(native.code, "INVALID_ARGUMENT")
            value(call(person, {operation = "remove", workspace_id = WORKSPACE, profile_id = id, expected_revision = 1, idempotency_key = fresh()}))
        end)
        test.it("denies ungranted and cross-workspace reads and writes", function()
            local outsider = caller("profile-outsider")
            local reader = caller("profile-reader", "bee.tests.harness.profiles:test_read")
            test.eq(call(outsider, {operation = "list", workspace_id = WORKSPACE}).code, "DENIED")
            test.eq(call(reader, {operation = "list", workspace_id = "foreign"}).code, "DENIED")
            test.eq(call(reader, put(fresh(), 0, fresh(), "Denied")).code, "DENIED")
        end)
        test.it("uses host context for profile grants and refuses a foreign request", function()
            local grants: {security.Policy} = {}
            for _, name in ipairs({"bee.tests.harness.profiles:test_call", "bee.harness.security:profile_workspace_policy", "bee.harness.security:profile_context_boundary"}) do
                local policy, err = security.policy(name)
                if not policy then error(tostring(err)) end
                grants[#grants + 1] = policy
            end
            local scope = security.new_scope(grants)
            local actor = security.new_actor("profile-context-client")
            local bound = funcs.new():with_context({["bee.workspace_id"] = WORKSPACE}):with_actor(actor):with_scope(scope)
            test.is_true(call(bound, {operation = "list", workspace_id = WORKSPACE}).ok)
            test.eq(call(bound, {operation = "list", workspace_id = "foreign"}).code, "DENIED")
            local unbound = funcs.new():with_context({["bee.workspace_id"] = ""}):with_actor(actor):with_scope(scope)
            test.eq(call(unbound, {operation = "list", workspace_id = WORKSPACE}).code, "DENIED")
            local probe, probe_error = bound:call("bee.tests.harness.profiles:context_probe")
            if probe_error then error(tostring(probe_error)) end
            local checked = bounds.object(probe)
            if not checked then error("missing context substitution result") end
            test.is_true(checked.blocked)
            test.eq(scope:evaluate(actor, "funcs.context", "context"), "deny")
            test.eq(scope:evaluate(actor, "process.context", "context"), "deny")
        end)
        test.it("shares committed preferences across authorized clients and fences edits", function()
            local writer = caller("profile-writer", "bee.tests.harness.profiles:test_write")
            local reader = caller("profile-reader", "bee.tests.harness.profiles:test_read")
            local id, key = fresh(), fresh()
            local request = put(id, 0, key, "Shared original")
            test.eq(value(call(writer, request)).revision, 1)
            local saved = value(call(reader, {operation = "get", workspace_id = WORKSPACE, profile_id = id}))
            test.eq(saved.revision, 1)
            local profile = bounds.object(saved.profile)
            if not profile then error("missing profile") end
            test.eq(profile.name, "Shared original")
            local replay = call(writer, request)
            test.eq(replay.replayed, true)
            test.eq(value(replay).revision, 1)
            test.eq(call(writer, put(id, 0, fresh(), "Stale")).code, "CONFLICT")
            test.eq(call(writer, put(id, 1, key, "Reused key")).code, "CONFLICT")
            test.eq(value(call(writer, put(id, 1, fresh(), "Updated"))).revision, 2)
            local remove = {operation = "remove", workspace_id = WORKSPACE, profile_id = id, expected_revision = 2, idempotency_key = fresh()}
            test.eq(value(call(writer, remove)).revision, 3)
            test.eq(call(writer, remove).replayed, true)
            local retired = value(call(reader, {operation = "get", workspace_id = WORKSPACE, profile_id = id}))
            test.eq(retired.tombstone, true)
            test.is_nil(retired.profile)
            local historical = call(writer, request)
            test.eq(historical.replayed, true)
            test.eq(value(historical).revision, 1)
            test.eq(value(call(reader, {operation = "get", workspace_id = WORKSPACE, profile_id = id})).tombstone, true)
        end)
        test.it("lists without an initial key and invalidates a changed continuation", function()
            local writer = caller("profile-page-writer", "bee.tests.harness.profiles:test_write")
            local reader = caller("profile-page-reader", "bee.tests.harness.profiles:test_read")
            value(call(writer, put(fresh(), 0, fresh(), "First")))
            value(call(writer, put(fresh(), 0, fresh(), "Second")))
            local page = value(call(reader, {operation = "list", workspace_id = WORKSPACE, limit = 1}))
            test.eq(page.complete, false)
            value(call(writer, put(fresh(), 0, fresh(), "Third")))
            local stale = call(reader, {operation = "list", workspace_id = WORKSPACE, limit = 1, after_key = page.next_key, expected_cursor = page.cursor})
            test.eq(stale.code, "RESET_REQUIRED")
            local reset = bounds.object(stale.value)
            if not reset then error("missing reset cursor") end
            test.eq(reset.workspace_id, WORKSPACE)
            test.is_nil(reset.owner_id)
        end)
        test.it("keeps the person's profile name through a rename and refuses one any profile in the workspace holds", function()
            local writer = caller("profile-name-writer", "bee.tests.harness.profiles:test_write")
            local reader = caller("profile-name-reader", "bee.tests.harness.profiles:test_read")
            local id = fresh()
            value(call(writer, put(id, 0, fresh(), "unsafe codex")))
            local renamed = value(call(writer, put(id, 1, fresh(), "careful codex")))
            test.eq(renamed.revision, 2)
            local read = value(call(reader, {operation = "get", workspace_id = WORKSPACE, profile_id = id}))
            test.eq(assert(bounds.object(read.profile)).name, "careful codex")
            local freed = value(call(writer, put(fresh(), 0, fresh(), "unsafe codex")))
            test.eq(freed.revision, 1)
            local duplicate = call(writer, put(fresh(), 0, fresh(), "  Careful CODEX "))
            test.eq(duplicate.ok, false)
            test.eq(duplicate.code, "INVALID_ARGUMENT")
            test.is_true(tostring(duplicate.message):find("already named careful codex", 1, true) ~= nil)
            local other_driver = put(fresh(), 0, fresh(), "careful codex")
            local profile = assert(bounds.object(other_driver.profile))
            profile.definition_ref, profile.driver_binding_ref = "bee.driver.claude.profiles:default_window", "bee.drivers.claude.binding:binding"
            local refused = call(writer, other_driver)
            test.eq(refused.ok, false)
            test.eq(refused.code, "INVALID_ARGUMENT")
            test.is_true(tostring(refused.message):find("already named careful codex", 1, true) ~= nil)
            profile.name = "careful claude"
            test.eq(value(call(writer, other_driver)).revision, 1)
            local listed = value(call(reader, {operation = "list", workspace_id = WORKSPACE, query = "careful"}))
            test.eq(#assert(bounds.array(listed.items, 64)), 2)
        end)
        test.it("refuses a profile name carrying control characters", function()
            local writer = caller("profile-control-writer", "bee.tests.harness.profiles:test_write")
            for _, name in ipairs({"bad\1name", "bad\194\133name", "bad\226\128\174name", "bad\239\187\191name"}) do
                local refused = call(writer, put(fresh(), 0, fresh(), name))
                test.eq(refused.ok, false)
            end
            local plain = put(fresh(), 0, fresh(), "ink2-pi é")
            test.eq(value(call(writer, plain)).revision, 1)
        end)
        test.it("asks the person to trust a folder for the saved profile by its driver and name", function()
            local prompt = folder_consent.prompt("agy", "unsafe agy", "/work/bee")
            test.eq(prompt:sub(1, #"Trust this folder for agy · unsafe agy?\n/work/bee\n"), "Trust this folder for agy · unsafe agy?\n/work/bee\n")
        end)
    end)
end
local function define_allowall_tests()
    test.describe("All-allowed profile persistence", function()
        test.after_all(host.close_all)
        test.it("saves each all-allowed CLI profile only for the person in both placements", function()
            local cases: {{driver: string, provider: {[string]: unknown}}} = {
                {driver = "claude", provider = {permission_mode = "bypassPermissions"}},
                {driver = "claude", provider = {options = {permission_bypass = true}}},
                {driver = "codex", provider = {options = {dangerously_bypass_approvals_and_sandbox = true}}},
                {driver = "agy", provider = {options = {dangerously_skip_permissions = true, sandbox = false}}},
                {driver = "grok", provider = {permission_mode = "bypassPermissions"}},
                {driver = "muse", provider = {options = {yolo = true}}},
                {driver = "opencode", provider = {options = {auto = true}}},
            }
            for _, placement in ipairs({"native", "docker"}) do
                for index, case in ipairs(cases) do
                    local request = put(fresh(), 0, fresh(), "All allowed " .. placement .. " " .. tostring(index))
                    local profile = assert(bounds.object(request.profile))
                    profile.definition_ref = "bee.driver." .. case.driver .. ".profiles:default_window"
                    profile.driver_binding_ref = "bee.drivers." .. case.driver .. ".binding:binding"
                    profile.provider = case.provider
                    profile.placement = placement == "native" and {kind = "native", home = "private"} or {kind = "docker", profile_ref = "bee.placement.docker.profiles:coding"}
                    local agent = caller("profile-agent", "bee.tests.harness.profiles:test_delegated_write"):with_actor(security.new_actor("profile-agent", {definition_id = "fixture:agent"}))
                    test.eq(call(agent, request).ok, false)
                    local approved = value(call(caller("profile-authority", "bee.tests.harness.profiles:test_write"), request))
                    test.not_nil(approved.grant_id)
                    agent = assert(agent:with_context({["bee.gateway.binding"] = {subject = "profile-agent", approving_grant_id = approved.grant_id}}))
                    request.expected_revision, request.idempotency_key = 1, fresh()
                    local denied = call(agent, request)
                    test.eq(denied.ok, false)
                    test.is_true(tostring(denied.message):find("person write", 1, true) ~= nil)
                end
            end
        end)
    end)
end
local cases = test.run_cases(define_tests)
local allowall_cases = test.run_cases(define_allowall_tests)
return {
    run = function(options: unknown) return cases(options) end,
    allowall = function(options: unknown) return allowall_cases(options) end,
}

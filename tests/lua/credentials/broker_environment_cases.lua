-- MIT. Focused broker test cases.
local test = require("test")
local bounds = require("bounds")
local principals = require("principals")
local registry = require("registry")
local json = require("json")
local store = require("store")
local support = require("support")
local SENTINEL = support.SENTINEL
local SOURCE = support.SOURCE
local MISSING_SOURCE = support.MISSING_SOURCE
local OTHER_SOURCE = support.OTHER_SOURCE
local BROKEN_SOURCE = support.BROKEN_SOURCE
local fresh = support.fresh
local caller = support.caller
local bound = support.bound
local manager = support.manager
local user = support.user
local other = support.other
local runner = support.runner
local outsider = support.outsider
local call = support.call
local value = support.value
local code = support.code
local clean = support.clean
local admit_sources = support.admit_sources
local issue = support.issue
local M = {}
function M.define(workspace: string, shipped_sources: registry.Entry)
    test.it("defines credentials only from host-admitted sources, for managers, with digests that carry no bytes", function()
        test.eq(code(call(outsider, "define", {workspace_id = workspace, name = "anthropic", provider = "claude", source = {kind = "env_variable", ref = SOURCE}})), "DENIED")
        test.eq(code(call(manager, "define", {workspace_id = workspace, name = "anthropic", provider = "codex", source = {kind = "env_variable", ref = SOURCE}})), "FORBIDDEN")
        test.eq(code(call(manager, "define", {workspace_id = fresh("ws"), name = "openai", provider = "codex", source = {kind = "env_variable", ref = OTHER_SOURCE}})), "FORBIDDEN")
        test.eq(code(call(manager, "define", {workspace_id = workspace, name = "anthropic", provider = "claude", source = {kind = "env_file_key", ref = SOURCE}})), "INVALID")
        local defined = value(call(manager, "define", {workspace_id = workspace, name = "anthropic", provider = "claude", source = {kind = "env_variable", ref = SOURCE}}))
        test.eq(defined.destination, "CLAUDE_CODE_OAUTH_TOKEN")
        test.eq(defined.revision, 1)
        test.eq(defined.optional, false)
        test.is_nil((tostring(json.encode(defined)):find(SENTINEL, 1, true)))
        local openai = value(call(manager, "define", {workspace_id = workspace, name = "openai", provider = "codex", source = {kind = "env_variable", ref = OTHER_SOURCE}}))
        test.eq(openai.destination, "CODEX_API_KEY")
        local listed = value(call(manager, "list", {workspace_id = workspace}))
        test.eq(#(principals.items(listed.definitions)), 2)
        clean(call(manager, "list", {workspace_id = workspace}))
    end)
    test.it("keeps a credential that already has this source, refuses another, and replaces it when told to", function()
        local name = fresh("login")
        local request: {[string]: unknown} = {workspace_id = workspace, name = name, provider = "claude", source = {kind = "env_variable", ref = SOURCE}, keep = true}
        test.eq(value(call(manager, "define", request)).revision, 1)
        test.eq(value(call(manager, "define", request)).revision, 1)
        request.source = {kind = "env_variable", ref = MISSING_SOURCE}
        test.eq(code(call(manager, "define", request)), "CONFLICT")
        request.keep = nil
        test.eq(code(call(manager, "define", request)), "CONFLICT", "a replacement names the revision it replaces")
        request.expected_revision = 2
        test.eq(code(call(manager, "define", request)), "CONFLICT")
        request.expected_revision = 1
        local replaced = value(call(manager, "define", request))
        test.eq(replaced.revision, 2)
        test.eq(replaced.source_ref, MISSING_SOURCE)
        request.keep = "true"
        test.eq(code(call(manager, "define", request)), "INVALID")
    end)
    test.it("delivers an optional credential without a value", function()
        local name = fresh("optional-env")
        test.eq(value(call(manager, "define", {workspace_id = workspace, name = name, provider = "claude", source = {kind = "env_variable", ref = MISSING_SOURCE}, optional = true})).optional, true)
        local attempt = fresh("attempt")
        local secret = issue(user, workspace, name, attempt)
        test.eq(secret.form, "environment")
        test.eq(secret.destination, "CLAUDE_CODE_OAUTH_TOKEN")
        test.eq(secret.optional, true)
        test.is_nil(value(call(runner, "materialize", {attempt_id = attempt, name = name})).value)
        test.eq(code(call(manager, "define", {workspace_id = workspace, name = fresh("optional-type"), provider = "claude", source = {kind = "env_variable", ref = SOURCE}, optional = "true"})), "INVALID")
    end)
    test.it("selects and delivers credentials only in the workspace the principal is bound to", function()
        local attempt = fresh("attempt")
        local request = {workspace_id = workspace, name = "anthropic"}
        local elsewhere = fresh("elsewhere")
        for _, bound_to in ipairs({elsewhere, false}) do
            local reply, err = bound(user, bound_to or nil):call("bee.credentials.binding:select", request)
            if err then error(tostring(err)) end
            test.eq(code(principals.reply(reply)), "DENIED")
        end
        issue(user, workspace, "anthropic", attempt)
        local app_runner = caller("bee.test.cred.app_runner", {"bee.credentials.security:credential_materialize_workspace_policy"})
        local use = {attempt_id = attempt}
        local foreign, foreign_error = bound(app_runner, elsewhere):call("bee.credentials.binding:check", use)
        if foreign_error then error(tostring(foreign_error)) end
        test.eq(code(principals.reply(foreign)), "DENIED")
        local own, own_error = bound(app_runner, workspace):call("bee.credentials.binding:check", use)
        if own_error then error(tostring(own_error)) end
        value(principals.reply(own))
    end)
    test.it("delivers a credential only to the attempt that was given it, only while it starts, for the placement that runs it", function()
        local attempt = fresh("attempt")
        test.eq(code(call(outsider, "select", {workspace_id = workspace, name = "anthropic"})), "DENIED")
        test.eq(code(call(user, "select", {workspace_id = workspace, name = "unknown"})), "NOT_FOUND")
        local secret = issue(user, workspace, "anthropic", attempt)
        test.eq(secret.destination, "CLAUDE_CODE_OAUTH_TOKEN")
        clean(call(user, "select", {workspace_id = workspace, name = "anthropic"}))
        local use = {attempt_id = attempt, name = "anthropic"}
        test.eq(code(call(user, "check", {attempt_id = attempt})), "DENIED")
        test.eq(code(call(user, "materialize", use)), "DENIED")
        clean(call(runner, "check", {attempt_id = attempt}))
        value(call(runner, "check", {attempt_id = attempt}))
        test.eq(code(call(runner, "materialize", {attempt_id = attempt, name = "openai"})), "DENIED")
        test.eq(code(call(runner, "materialize", {attempt_id = "attempt-else", name = "anthropic"})), "NOT_FOUND")
        test.eq(value(call(runner, "materialize", use)).value, SENTINEL)
        clean(call(manager, "list", {workspace_id = workspace}))
        support.state(attempt, "running")
        test.eq(code(call(runner, "materialize", use)), "CONFLICT")
    end)
    test.it("projects entered Agy Grok and Muse keys without recording their values", function()
        local before = assert(registry.get("bee.credentials.env:credential_sources"))
        local selected = assert(registry.snapshot()):changes()
        selected:update(shipped_sources)
        assert(selected:apply())
        local ok, failure = pcall(function()
        for _, row in ipairs({{provider = "agy", destination = "GEMINI_API_KEY"},
            {provider = "grok", destination = "XAI_API_KEY"}, {provider = "muse", destination = "META_API_KEY"}}) do
            local ws, attempt = fresh(row.provider), fresh("entered-key-attempt")
            local ref = "bee.drivers." .. row.provider .. ".env:api_key"
            local secret = "fixture-entered-" .. row.provider .. "-832a"
            local defined = value(call(manager, "define", {workspace_id = ws, name = "api_key", provider = row.provider,
                source = {kind = "env_variable", ref = ref}}))
            test.eq(defined.destination, row.destination)
            local stored = call(manager, "set_value", {workspace_id = ws, name = "api_key", value = secret})
            test.is_true(stored.ok)
            local projected = issue(user, ws, "api_key", attempt)
            local materialized = value(call(runner, "materialize", {attempt_id = attempt, name = projected.name}))
            test.eq(projected.destination, row.destination)
            test.eq(materialized.value, secret)
            for _, safe in ipairs({stored, call(manager, "list", {workspace_id = ws}), assert(registry.get(ref))}) do
                test.is_nil((assert(json.encode(safe)):find(secret, 1, true)))
            end
        end
        end)
        local restore = assert(registry.snapshot()):changes()
        restore:update(before)
        assert(restore:apply())
        if not ok then error(tostring(failure)) end
    end)
    test.it("holds a person-entered custom provider key outside credential and registry records", function()
        local ws, attempt = fresh("custom-provider"), fresh("custom-provider-attempt")
        local secret = "custom-provider-fixture-value-832a"
        local defined = value(call(manager, "define", {workspace_id = ws, name = "custom", provider = "local_endpoint",
            source = {kind = "env_variable", ref = "bee.tests.credentials:custom_key"}}))
        test.eq(defined.destination, "LOCAL_ENDPOINT_API_KEY")
        local stored = call(manager, "set_value", {workspace_id = ws, name = "custom", value = secret})
        test.is_true(stored.ok)
        test.is_true(not assert(json.encode(stored)):find(secret, 1, true))
        test.eq(code(call(outsider, "set_value", {workspace_id = ws, name = "custom", value = secret})), "DENIED")
        local projected = issue(user, ws, "custom", attempt)
        local materialized = value(call(runner, "materialize", {attempt_id = attempt, name = projected.name}))
        test.eq(projected.destination, "LOCAL_ENDPOINT_API_KEY")
        test.eq(materialized.value, secret)
        local listed = call(manager, "list", {workspace_id = ws})
        local checked = call(runner, "check", {attempt_id = attempt})
        for _, object in ipairs({listed, checked, assert(registry.get("bee.tests.credentials:custom_key"))}) do
            test.is_true(not assert(json.encode(object)):find(secret, 1, true))
        end
        local db = assert(store.open())
        local definitions = assert(db:query("SELECT * FROM bee_secret_sources WHERE workspace_id = ?", {ws}))
        local given = assert(db:query("SELECT * FROM bee_attempts a JOIN bee_attempt_texts t ON t.attempt_id = a.attempt_id WHERE a.attempt_id = ?", {attempt}))
        db:release()
        test.is_true(not assert(json.encode({definitions, given})):find(secret, 1, true))
    end)
    test.it("keeps a person-entered key encrypted at rest and readable from a reopened store", function()
        local ws, attempt = fresh("entered-at-rest"), fresh("entered-at-rest-attempt")
        local secret = "entered-at-rest-fixture-value-5c1e"
        local ref = "bee.tests.credentials:custom_key"
        value(call(manager, "define", {workspace_id = ws, name = "custom", provider = "local_endpoint", source = {kind = "env_variable", ref = ref}}))
        test.is_true(call(manager, "set_value", {workspace_id = ws, name = "custom", value = secret}).ok)
        local db = assert(store.open())
        local rows = assert(db:query("SELECT * FROM bee_secret_values WHERE workspace_id = ? AND source_ref = ?", {ws, ref}))
        db:release()
        test.eq(#rows, 1)
        test.is_true(not assert(json.encode(rows)):find(secret, 1, true))
        local reopened = assert(store.open())
        local entered, read_error = store.entered_value(reopened, ws, ref)
        reopened:release()
        test.is_nil(read_error)
        test.eq(entered, secret)
        local projected = issue(user, ws, "custom", attempt)
        local materialized = value(call(runner, "materialize", {attempt_id = attempt, name = projected.name}))
        test.eq(materialized.value, secret)
    end)
    test.it("reports whether a person-entered key is set and clears it with an empty value", function()
        local ws, attempt = fresh("entered-clear"), fresh("entered-clear-attempt")
        local secret = "entered-clear-fixture-value-77ab"
        local ref = "bee.tests.credentials:custom_key"
        local function present(): unknown
            for _, definition in ipairs(assert(bounds.array(value(call(manager, "list", {workspace_id = ws})).definitions))) do
                local object = assert(bounds.object(definition))
                if object.name == "custom" then return object.value_present end
            end
            return nil
        end
        value(call(manager, "define", {workspace_id = ws, name = "custom", provider = "local_endpoint", optional = true, source = {kind = "env_variable", ref = ref}}))
        test.is_true(call(manager, "set_value", {workspace_id = ws, name = "custom", value = ""}).ok)
        test.eq(present(), false)
        test.is_true(call(manager, "set_value", {workspace_id = ws, name = "custom", value = secret}).ok)
        test.eq(present(), true)
        local listed = assert(json.encode(call(manager, "list", {workspace_id = ws})))
        test.is_true(not listed:find(secret, 1, true))
        test.eq(value(call(manager, "set_value", {workspace_id = ws, name = "custom", value = ""})).present, false)
        test.eq(present(), false)
        local required = call(user, "select", {workspace_id = ws, name = "custom", require_value = true})
        test.eq(code(required), "UNAVAILABLE")
        test.is_true(tostring(required.error and required.error.message):find("API key custom is not set", 1, true) ~= nil)
        local projected = issue(user, ws, "custom", attempt)
        local materialized = value(call(runner, "materialize", {attempt_id = attempt, name = projected.name}))
        test.is_nil(materialized.value)
    end)
    test.it("ends the agents that hold a value the person changed or cleared, and no other", function()
        local ws, holder, other_holder = fresh("changed-value"), fresh("changed-value-attempt"), fresh("changed-value-other")
        value(call(manager, "define", {workspace_id = ws, name = "custom", provider = "local_endpoint", optional = true, source = {kind = "env_variable", ref = "bee.tests.credentials:custom_key"}}))
        local function set(entered: string) test.is_true(call(manager, "set_value", {workspace_id = ws, name = "custom", value = entered}).ok) end
        set("")
        issue(user, ws, "custom", holder)
        issue(user, workspace, "anthropic", other_holder)
        set("first-value")
        set("first-value")
        test.eq(support.state(holder), "starting")
        set("second-value")
        test.eq(support.state(holder), "stopping")
        test.eq(support.state(other_holder), "starting")
        local next_holder = fresh("changed-value-attempt")
        issue(user, ws, "custom", next_holder)
        set("")
        test.eq(support.state(next_holder), "stopping")
    end)
    test.it("keeps a value to the workspace it was entered in, whoever else names the same source", function()
        local mine, theirs, holder = fresh("value-mine"), fresh("value-theirs"), fresh("value-holder")
        local function set(ws: string, entered: string) test.is_true(call(manager, "set_value", {workspace_id = ws, name = "custom", value = entered}).ok) end
        for _, ws in ipairs({mine, theirs}) do
            value(call(manager, "define", {workspace_id = ws, name = "custom", provider = "local_endpoint", optional = true, source = {kind = "env_variable", ref = "bee.tests.credentials:custom_key"}}))
        end
        set(mine, "my-value")
        issue(user, mine, "custom", holder)
        set(theirs, "their-value")
        set(theirs, "")
        test.eq(support.state(holder), "starting", "another workspace ends no agent of this one")
        test.eq(value(call(runner, "materialize", {attempt_id = holder, name = "custom"})).value, "my-value")
    end)
    test.it("refuses values an environment cannot carry without echoing them", function()
        local attempt = fresh("attempt")
        value(call(manager, "define", {workspace_id = workspace, name = "broken", provider = "codex", source = {kind = "env_variable", ref = BROKEN_SOURCE}}))
        local projection = issue(user, workspace, "broken", attempt)
        local refused = call(runner, "materialize", {attempt_id = attempt, name = projection.name})
        test.eq(code(refused), "INVALID")
        if tostring(json.encode(refused)):find("secret-9d8e7f", 1, true) then error("broken value leaked into the refusal") end
    end)
    test.it("ends the agents given a replaced credential in the same step, and reads the source at each delivery", function()
        local attempt, untouched = fresh("attempt"), fresh("attempt")
        issue(user, workspace, "anthropic", attempt)
        issue(user, workspace, "openai", untouched)
        local redefined = value(call(manager, "define", {workspace_id = workspace, name = "anthropic", provider = "claude", expected_revision = 1, source = {kind = "env_variable", ref = SOURCE}}))
        test.eq(redefined.revision, 2)
        test.eq(support.state(attempt), "stopping")
        test.eq(support.state(untouched), "starting")
        local refused = call(runner, "check", {attempt_id = attempt})
        test.eq(code(refused), "CONFLICT")
        test.contains(tostring(refused.error and refused.error.message), "start the agent again")
        test.eq(code(call(other, "select", {workspace_id = workspace, name = "anthropic"})), "FORBIDDEN")
        attempt = fresh("attempt")
        local live = issue(user, workspace, "anthropic", attempt)
        value(call(runner, "check", {attempt_id = attempt}))
        local entry = registry.get("bee.credentials.env:credential_sources")
        if not entry then error("sources entry") end
        local data = assert(bounds.object(entry.data))
        data.sources = {{ref = OTHER_SOURCE, workspace_id = workspace, audience = "*", provider = "codex", projection_kinds = {"environment"}}}
        local changes = registry.snapshot():changes()
        changes:update(entry)
        local applied, apply_error = changes:apply()
        if not applied then error("remove source: " .. tostring(apply_error)) end
        test.eq(code(call(runner, "materialize", {attempt_id = attempt, name = live.name})), "FORBIDDEN")
        admit_sources(workspace)
        local reported = value(call(outsider, "capabilities", {}))
        test.eq(reported.max_file_bytes, 65536)
        local fdest = reported.file_destinations
        test.eq(fdest.claude, ".credentials.json")
        test.eq(fdest.codex, "auth.json")
    end)
end
return M

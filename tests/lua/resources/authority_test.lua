-- MIT. The resource authority: associations under the host ceiling,
-- grants bound to the authenticated subject and their exact selection,
-- and resolve refusing invalid authority.
local shared_authority = require("shared_authority")
local test = require("test")
local bounds = require("bounds")
local principals = require("principals")
local funcs = require("funcs")
local registry = require("registry")
local time = require("time")
local authority = require("authority")
local persist = require("persist")
local PROJECT = "bee.tests.resources:project_fixture"
local SHARED = "bee.tests.resources:shared_fixture"
local UNRELATED_ENV_ROOT = "bee.tests.resources:unrelated_env_root"
local MANAGER, USER, OTHER, PLACEMENT = "bee.test.manager", "bee.test.user", "bee.test.other", "bee.test.placement"
local counter = 0
type Advance = (integer) -> ()
local function with_clock(body: (Advance) -> ())
    local instant = assert(registry.get("bee.tests.resources:fixture_instant"))
    local original = instant.data
    local milliseconds = math.floor(time.now():unix_nano() / 1000000)
    local function advance(duration: integer)
        milliseconds = milliseconds + duration
        instant.data = {milliseconds = milliseconds}
        local changes = registry.snapshot():changes(); changes:update(instant); assert(changes:apply())
    end
    advance(0)
    local ok, problem = pcall(body, advance)
    instant.data = original
    local changes = registry.snapshot():changes(); changes:update(instant); assert(changes:apply())
    if not ok then error(tostring(problem)) end
end
local function fresh(prefix: string): string
    counter = counter + 1
    return prefix .. "-" .. tostring(math.floor(time.now():unix_nano() / 1000)) .. "-" .. tostring(counter)
end
local scope = shared_authority.scope

type Principal = {id: string, names: {string}}
local function caller(id: string, grants: {string}): Principal
    local names: {string} = {"bee.tests.resources:client_test_policy"}
    for _, grant in ipairs(grants) do names[#names + 1] = grant end
    return {id = id, names = names}
end
-- A principal acts bound to one workspace; by default the one its request names.
local function bound(client: Principal, workspace_id: unknown): funcs.Executor
    return funcs.new():with_actor(principals.actor(client.id, workspace_id)):with_scope(scope(client.names))
end
local function executor(client: Principal, value: unknown): funcs.Executor
    return bound(client, principals.workspace(value))
end
local manager = caller(MANAGER, {"bee.resources.security:resource_manage_policy"})
local user = caller(USER, {"bee.resources.security:resource_grant_policy"})
local other = caller(OTHER, {"bee.resources.security:resource_grant_policy"})
local consumer = caller("bee.test.consumer", {"bee.resources.security:resource_grant_thread_policy"})
local THREAD_ACTOR = "bee.test.thread-actor"
local placement = caller(PLACEMENT, {"bee.resources.security:resource_resolve_policy"})
local outsider = caller("bee.test.outsider", {})
local function call(client: Principal, method: string, value: unknown): authority.Reply
    local reply, err = executor(client, value):call("bee.resources.binding:" .. method, value)
    if err then error(method .. ": " .. tostring(err)) end
    return principals.reply(reply)
end
local function value(reply: authority.Reply): {[string]: unknown}
    if not reply.ok then error(tostring(reply.error and reply.error.code) .. ": " .. tostring(reply.error and reply.error.message)) end
    return assert(bounds.object(reply.value))
end
local function code(reply: authority.Reply): string
    if reply.ok then error("expected a failure, got success") end
    return reply.error and reply.error.code or ""
end
local function await(future: funcs.Future): authority.Reply
    local response = future:response()
    local payload, open = response:receive()
    local value, err = future:result()
    if err or not value then error("async associate: " .. tostring(err)) end
    if not open or not payload then error("async associate closed without a reply") end
    local data: unknown = value:data()
    if type(data) ~= "table" then error("async associate returned " .. type(data)) end
    return principals.reply(data)
end
local function admit_roots()
    local entry = registry.get("bee.resources.env:resource_roots")
    if not entry then error("admitted roots entry") end
    local data = assert(bounds.object(entry.data))
    local roots = principals.objects(data.roots)
    data.roots = roots
    local present: {[string]: boolean} = {}
    for _, root in ipairs(roots) do present[tostring(root.root_ref)] = true end
    if present[PROJECT] and present[SHARED] and present[UNRELATED_ENV_ROOT] then return end
    if not present[PROJECT] then roots[#roots + 1] = {root_ref = PROJECT, access = "write"} end
    if not present[SHARED] then roots[#roots + 1] = {root_ref = SHARED, access = "read"} end
    if not present[UNRELATED_ENV_ROOT] then roots[#roots + 1] = {root_ref = UNRELATED_ENV_ROOT, access = "write"} end
    local changes = registry.snapshot():changes()
    changes:update(entry)
    local applied, err = changes:apply()
    if not applied then error("admit roots: " .. tostring(err)) end
end
local function define_tests()
    test.describe("Resource authority", function()
        admit_roots()
        test.it("associates under the host ceiling for managers only and replaces at the next revision", function()
            local workspace = fresh("ws")
            test.eq(code(call(outsider, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "", allowed_access = "write"})), "DENIED")
            test.eq(code(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = "bee.tests.resources:unadmitted_fixture", allowed_access = "read"})), "FORBIDDEN")
            test.eq(code(call(manager, "associate", {workspace_id = workspace, name = "shared", root_ref = SHARED, allowed_access = "write"})), "FORBIDDEN")
            test.eq(code(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "../up"})), "INVALID")
            local first = value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "src", allowed_access = "write"}))
            test.eq(first.revision, 1)
            test.eq(#(first.root_digest), 64)
            local shared = value(call(manager, "associate", {workspace_id = workspace, name = "shared", root_ref = SHARED, allowed_access = "read"}))
            test.eq(shared.allowed_access, "read")
            local replaced = value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "app", allowed_access = "write"}))
            test.eq(replaced.revision, 2)
            test.neq(replaced.association_id, first.association_id)
            local replayed = value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "app", allowed_access = "write", expected_revision = 2}))
            test.eq(replayed.revision, replaced.revision)
            test.eq(replayed.association_id, replaced.association_id)
            local listed = value(call(manager, "list", {workspace_id = workspace}))
            test.eq(#(principals.items(listed.associations)), 2)
            test.eq(code(call(user, "list", {workspace_id = workspace})), "DENIED")
        end)
        test.it("creates an association once under concurrent zero CAS and preserves it on stale CAS", function()
            local workspace = fresh("cas")
            local first, first_error = bound(manager, workspace):async("bee.resources.binding:associate", {workspace_id = workspace, name = "project", root_ref = PROJECT,
                subpath = "first", allowed_access = "write", expected_revision = 0})
            local second, second_error = bound(manager, workspace):async("bee.resources.binding:associate", {workspace_id = workspace, name = "project", root_ref = PROJECT,
                subpath = "second", allowed_access = "write", expected_revision = 0})
            if first_error or not first or second_error or not second then error("start association race: " .. tostring(first_error or second_error)) end
            local replies = {await(first), await(second)}
            local created: authority.Reply? = nil
            local conflicts = 0
            for _, reply in ipairs(replies) do
                if reply.ok then created = reply else
                    test.eq(reply.error and reply.error.code, "CONFLICT")
                    conflicts = conflicts + 1
                end
            end
            test.eq(conflicts, 1)
            if not created then error("association race created nothing") end
            local association = assert(bounds.object(created.value))
            test.eq(association.revision, 1)
            local listed = value(call(manager, "list", {workspace_id = workspace}))
            test.eq(#(principals.items(listed.associations)), 1)
            local current = (principals.objects(listed.associations))[1]
            test.eq(current.revision, 1)
            test.eq(current.subpath, association.subpath)

            local granted = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "write", purpose = "project",
                audience = USER, attempt_id = "cas-attempt"}))
            local stale = call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "stale",
                allowed_access = "write", expected_revision = 0})
            test.eq(code(stale), "CONFLICT")
            local after_stale = value(call(manager, "list", {workspace_id = workspace}))
            local unchanged = (principals.objects(after_stale.associations))[1]
            test.eq(unchanged.revision, 1)
            test.eq(unchanged.association_id, association.association_id)
            value(call(placement, "resolve", {grant_id = granted.grant_id, subject = USER, audience = USER, attempt_id = "cas-attempt"}))

            local updated = value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "updated",
                allowed_access = "write", expected_revision = 1}))
            test.eq(updated.revision, 2)
            test.neq(updated.association_id, association.association_id)
            test.eq(code(call(placement, "resolve", {grant_id = granted.grant_id, subject = USER, audience = USER, attempt_id = "cas-attempt"})), "CONFLICT")
        end)
        test.it("does not let resource authority read an unrelated environment variable", function()
            local workspace = fresh("env-denied")
            test.eq(code(call(manager, "associate", {workspace_id = workspace, name = "secret", root_ref = UNRELATED_ENV_ROOT,
                subpath = "", allowed_access = "write", expected_revision = 0})), "INVALID")
            local listed = value(call(manager, "list", {workspace_id = workspace}))
            test.eq(#(principals.items(listed.associations)), 0)
        end)
        test.it("lets a principal take grants only in the workspace it is bound to", function()
            local home, foreign = fresh("home"), fresh("foreign")
            for _, workspace in ipairs({home, foreign}) do
                value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "src", allowed_access = "write"}))
            end
            local request = {workspace_id = foreign, name = "project", access = "read", purpose = "project", audience = USER}
            local denied, denied_error = bound(user, home):call("bee.resources.binding:grant", request)
            if denied_error then error(tostring(denied_error)) end
            test.eq(code(principals.reply(denied)), "DENIED")
            local unbound, unbound_error = bound(user, nil):call("bee.resources.binding:grant", request)
            if unbound_error then error(tostring(unbound_error)) end
            test.eq(code(principals.reply(unbound)), "DENIED")
            local own, own_error = bound(user, home):call("bee.resources.binding:grant",
                {workspace_id = home, name = "project", access = "read", purpose = "project", audience = USER})
            if own_error then error(tostring(own_error)) end
            test.eq((value(principals.reply(own))).subject, USER)
        end)
        test.it("grants bind the authenticated subject and resolve only for the admitted placement, subject and audience", function()
            local workspace = fresh("ws")
            value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "src", allowed_access = "write"}))
            test.eq(code(call(user, "grant", {workspace_id = workspace, name = "missing", access = "read", purpose = "project", audience = USER})), "NOT_FOUND")
            test.eq(code(call(outsider, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER})), "DENIED")
            local granted = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "write", purpose = "project", audience = USER, attempt_id = "attempt-1"}))
            test.eq(granted.subject, USER)
            test.eq(granted.audience, USER)
            test.eq(granted.association_revision, 1)
            test.eq(granted.authorization_epoch, 0)
            local grant_id = granted.grant_id
            test.eq(code(call(user, "resolve", {grant_id = grant_id, subject = USER, audience = USER, attempt_id = "attempt-1"})), "DENIED")
            local resolved = value(call(placement, "resolve", {grant_id = grant_id, subject = USER, audience = USER, attempt_id = "attempt-1"}))
            test.eq(resolved.root_ref, PROJECT)
            test.eq(resolved.subpath, "src")
            test.eq(resolved.access, "write")
            test.is_true(tostring(resolved.directory):find("resources%-project") ~= nil)
            test.eq(code(call(placement, "resolve", {grant_id = grant_id, subject = OTHER, audience = USER, attempt_id = "attempt-1"})), "DENIED")
            test.eq(code(call(placement, "resolve", {grant_id = grant_id, subject = USER, audience = OTHER, attempt_id = "attempt-1"})), "DENIED")
            test.eq(code(call(placement, "resolve", {grant_id = grant_id, subject = USER, audience = USER, attempt_id = "attempt-2"})), "DENIED")
            test.eq(code(call(placement, "resolve", {grant_id = "nope", subject = USER, audience = USER})), "NOT_FOUND")
            local keyed = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "cache", audience = USER, idempotency_key = "same-request"}))
            local replayed = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "cache", audience = USER, idempotency_key = "same-request"}))
            test.eq(replayed.grant_id, keyed.grant_id)
            test.eq(code(call(user, "grant", {workspace_id = workspace, name = "project", access = "write", purpose = "cache", audience = USER, idempotency_key = "same-request"})), "CONFLICT")
            local reader = value(call(manager, "associate", {workspace_id = workspace, name = "shared", root_ref = SHARED, allowed_access = "read"}))
            test.eq(reader.allowed_access, "read")
            test.eq(code(call(user, "grant", {workspace_id = workspace, name = "shared", access = "write", purpose = "cache", audience = USER})), "FORBIDDEN")
        end)
        test.it("forgets the grants issued to a removed session for the caller that removes it", function()
            local workspace = fresh("forget-session")
            local session = "bs:node:" .. workspace .. ":" .. fresh("session")
            value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "src", allowed_access = "write"}))
            local granted = value(call(consumer, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "session",
                audience = session, attempt_id = "attempt-1", subject = session, thread_id = "thread-forget", ttl_ms = 60000}))
            local request = {session = session, thread_id = "thread-forget", owner_id = MANAGER, history = true}
            test.eq(code(call(outsider, "forget_session", request)), "DENIED")
            local remover = caller("bee.test.remover", {"bee.tests.resources:forget_session_test_policy"})
            test.eq(value(call(remover, "forget_session", request)).grants, 1)
            test.eq(code(call(placement, "resolve", {grant_id = granted.grant_id, subject = session, audience = session, attempt_id = "attempt-1"})), "NOT_FOUND")
            test.eq(value(call(remover, "forget_session", request)).grants, 0)
        end)
        test.it("writes thread-bound grants only for the admitted consumer", function()
            local workspace = fresh("thread-grant")
            value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "src", allowed_access = "write"}))
            local elevated = {workspace_id = workspace, name = "project", access = "read", purpose = "session",
                audience = THREAD_ACTOR, attempt_id = "attempt-1", subject = THREAD_ACTOR, thread_id = "thread-1",
                ttl_ms = 60000, idempotency_key = "elevation-1"}
            test.eq(code(call(user, "grant", elevated)), "DENIED")
            local granted = value(call(consumer, "grant", elevated))
            test.eq(granted.subject, THREAD_ACTOR)
            test.eq(granted.thread_id, "thread-1")
            test.eq(granted.audience, THREAD_ACTOR)
            test.eq(granted.attempt_id, "attempt-1")
            local grant_id = granted.grant_id
            value(call(placement, "resolve", {grant_id = grant_id, subject = THREAD_ACTOR, audience = THREAD_ACTOR, attempt_id = "attempt-1"}))
            test.eq(code(call(placement, "resolve", {grant_id = grant_id, subject = THREAD_ACTOR, audience = THREAD_ACTOR, attempt_id = "attempt-2"})), "DENIED")
            test.eq(code(call(placement, "resolve", {grant_id = grant_id, subject = USER, audience = THREAD_ACTOR, attempt_id = "attempt-1"})), "DENIED")
            local replayed = value(call(consumer, "grant", elevated))
            test.eq(replayed.grant_id, grant_id)
            local changed = {workspace_id = workspace, name = "project", access = "write", purpose = "session",
                audience = THREAD_ACTOR, attempt_id = "attempt-1", subject = THREAD_ACTOR, thread_id = "thread-1",
                ttl_ms = 60000, idempotency_key = "elevation-1"}
            test.eq(code(call(consumer, "grant", changed)), "CONFLICT")
            local foreign = {workspace_id = fresh("elsewhere"), name = "project", access = "read", purpose = "session",
                audience = THREAD_ACTOR, attempt_id = "attempt-1", subject = THREAD_ACTOR, thread_id = "thread-1"}
            local denied, denied_error = bound(consumer, workspace):call("bee.resources.binding:grant", foreign)
            if denied_error then error(tostring(denied_error)) end
            test.eq(code(principals.reply(denied)), "DENIED")
        end)
        test.it("stops resolving on expiry, revocation, epoch advance, replaced associations, changed roots and foreign nodes", function()
            with_clock(function(advance)
                local workspace = fresh("ws")
                value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "", allowed_access = "write"}))
                local short = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER, ttl_ms = 1}))
                advance(20)
                test.eq(code(call(placement, "resolve", {grant_id = short.grant_id, subject = USER, audience = USER})), "EXPIRED")
                local revocable = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER}))
                test.eq(code(call(other, "revoke", {grant_id = revocable.grant_id})), "DENIED")
                value(call(user, "revoke", {grant_id = revocable.grant_id}))
                test.eq(code(call(placement, "resolve", {grant_id = revocable.grant_id, subject = USER, audience = USER})), "REVOKED")
                local epochal = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER}))
                value(call(placement, "resolve", {grant_id = epochal.grant_id, subject = USER, audience = USER}))
                test.eq(code(call(user, "revoke_all", {workspace_id = workspace})), "DENIED")
                local advanced = value(call(manager, "revoke_all", {workspace_id = workspace}))
                test.eq(advanced.authorization_epoch, 1)
                test.eq(code(call(placement, "resolve", {grant_id = epochal.grant_id, subject = USER, audience = USER})), "REVOKED")
                local renewed = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER}))
                test.eq(renewed.authorization_epoch, 1)
                value(call(placement, "resolve", {grant_id = renewed.grant_id, subject = USER, audience = USER}))
                value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "other", allowed_access = "write"}))
                test.eq(code(call(placement, "resolve", {grant_id = renewed.grant_id, subject = USER, audience = USER})), "CONFLICT")
                local fresh_grant = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER}))
                value(call(placement, "resolve", {grant_id = fresh_grant.grant_id, subject = USER, audience = USER}))
                local root_entry = registry.get(PROJECT)
                if not root_entry then error("root entry") end
                local root_meta = assert(bounds.object(root_entry.meta))
                root_meta.comment = "re-defined " .. fresh("at")
                local changes = registry.snapshot():changes()
                changes:update(root_entry)
                local applied, apply_error = changes:apply()
                if not applied then error("change root: " .. tostring(apply_error)) end
                test.eq(code(call(placement, "resolve", {grant_id = fresh_grant.grant_id, subject = USER, audience = USER})), "CONFLICT")
                value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "", allowed_access = "write"}))
                local relocated = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project", audience = USER}))
                value(call(placement, "resolve", {grant_id = relocated.grant_id, subject = USER, audience = USER}))
                local db = persist.open()
                if not db then error("store") end
                local _, move_error = db:execute("UPDATE bee_resource_associations SET owner_node = 'node-elsewhere' WHERE workspace_id = ? AND name = 'project'", {workspace})
                db:release()
                if move_error then error("move association: " .. tostring(move_error)) end
                test.eq(code(call(placement, "resolve", {grant_id = relocated.grant_id, subject = USER, audience = USER})), "RESOURCE_NOT_LOCAL")
                local reported = value(call(outsider, "capabilities", {}))
                test.eq(reported.resource_authority, "granted")
                test.eq(reported.transfer, false)
            end)
        end)
        test.it("renews the leases of a live attempt for its placement past their first term, and never an ended one", function()
            with_clock(function(advance)
                local workspace = fresh("lease")
                value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "", allowed_access = "write"}))
                local function grant(attempt: string, ttl: integer): {[string]: unknown}
                    return value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project",
                        audience = USER, attempt_id = attempt, ttl_ms = ttl}))
                end
                local function resolve(granted: {[string]: unknown}, attempt: string): authority.Reply
                    return call(placement, "resolve", {grant_id = granted.grant_id, subject = USER, audience = USER, attempt_id = attempt})
                end
                local function renew(attempt: string): {[string]: unknown}
                    return value(call(placement, "renew_attempt", {attempt_id = attempt, subject = USER, audience = USER}))
                end
                local live = grant("lease-live", 2000)
                local idle = grant("lease-idle", 2000)
                local revoked = grant("lease-live", 2000)
                local lapsed = grant("lease-lapsed", 1)
                test.eq(code(call(user, "renew_attempt", {attempt_id = "lease-live", subject = USER, audience = USER})), "DENIED")
                local first = renew("lease-live")
                test.eq(first.renewed, 0)
                test.eq(type(first.next_renewal_ms), "number")
                test.eq(value(resolve(live, "lease-live")).expires_at, live.expires_at)
                value(call(user, "revoke", {grant_id = revoked.grant_id}))
                advance(1100)
                test.eq(renew("lease-live").renewed, 1)
                test.eq(renew("lease-live").next_renewal_ms > first.next_renewal_ms, true)
                test.eq(renew("lease-lapsed").renewed, 0)
                advance(1100)
                value(resolve(live, "lease-live"))
                test.eq(code(resolve(idle, "lease-idle")), "EXPIRED")
                test.eq(code(resolve(revoked, "lease-live")), "REVOKED")
                test.eq(code(resolve(lapsed, "lease-lapsed")), "EXPIRED")
                value(call(manager, "revoke_all", {workspace_id = workspace}))
                test.eq(renew("lease-live").renewed, 0)
                test.eq(code(resolve(live, "lease-live")), "REVOKED")
            end)
        end)
        test.it("reports the fenced attempts when the epoch advances", function()
            local workspace = fresh("fence")
            value(call(manager, "associate", {workspace_id = workspace, name = "project", root_ref = PROJECT, subpath = "", allowed_access = "write"}))
            local first = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "project",
                audience = USER, attempt_id = "attempt-1"}))
            local second = value(call(user, "grant", {workspace_id = workspace, name = "project", access = "read", purpose = "session",
                audience = USER, attempt_id = "attempt-2"}))
            value(call(placement, "resolve", {grant_id = first.grant_id, subject = USER, audience = USER, attempt_id = "attempt-1"}))
            local advanced = value(call(manager, "revoke_all", {workspace_id = workspace}))
            local fenced = principals.items(advanced.fenced_attempts)
            test.eq(#fenced, 2)
            local seen: {[string]: boolean} = {}
            for _, attempt in ipairs(fenced) do seen[tostring(attempt)] = true end
            test.is_true(seen["attempt-1"])
            test.is_true(seen["attempt-2"])
            test.eq(code(call(placement, "resolve", {grant_id = first.grant_id, subject = USER, audience = USER, attempt_id = "attempt-1"})), "REVOKED")
            test.eq(code(call(placement, "resolve", {grant_id = second.grant_id, subject = USER, audience = USER, attempt_id = "attempt-2"})), "REVOKED")
        end)
    end)
end
return test.run_cases(define_tests)

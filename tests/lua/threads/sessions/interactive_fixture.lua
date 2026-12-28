-- MIT. Shared fixtures for interactive session and terminal delivery tests.
local harness = require("harness")
local funcs = require("funcs")
local security = require("security")
local bounds = require("bounds")
local registry = require("registry")
local process = require("process")
local channel = require("channel")
local hash = require("hash")

local M = {}
M.WORKSPACE = string.rep("a", 32)

-- owner_text is the text Sessions types into the agent for a queued message:
-- the sender line naming its turn, then the message.
function M.owner_text(turn: unknown, input: string, sender: string): string
    return "[Bee message #" .. assert(hash.sha256(tostring(turn))):sub(1, 12) .. " from " .. sender .. "]\n" .. input
end

-- reserved_turn is the turn the session's terminal is typed or started with.
function M.reserved_turn(journal: harness.Client, session: unknown): unknown
    local described = harness.value(journal:call("session_describe", {session = session}))
    return (assert(bounds.object(described.active_turn))).turn
end

local function with_swapped_facades(swaps: {[string]: string}, body: () -> ())
    local originals: {registry.Entry} = {}
    local changes = assert(registry.snapshot()):changes()
    for facade, probe in pairs(swaps) do
        local id = "bee.harness.binding:" .. facade
        originals[#originals + 1] = assert(registry.get(id))
        local entry = assert(registry.get("bee.tests.threads.sessions:" .. probe))
        entry.id = id
        changes:update(entry)
    end
    assert(changes:apply())
    local ok, failure = pcall(body)
    local restore = assert(registry.snapshot()):changes()
    for _, original in ipairs(originals) do restore:update(original) end
    assert(restore:apply())
    if not ok then error(tostring(failure)) end
end

-- with_window_probes runs body with the window resume, type and activity
-- facades replaced by probes that report to this test, then restores them.
function M.with_window_probes(body: (resumed: process.Listener, typed: process.Listener, activity: process.Listener) -> ())
    with_swapped_facades({present_restore = "resume_probe", present_type = "type_probe", present_activity = "activity_probe"}, function()
        local resumed = assert(process.listen("bee.test.resumed", {message = true}))
        local typed = assert(process.listen("bee.test.typed", {message = true}))
        local activity = assert(process.listen("bee.test.activity", {message = true}))
        assert(process.registry.register("bee.test.resume_probe"))
        local ok, failure = pcall(body, resumed, typed, activity)
        process.registry.unregister("bee.test.resume_probe", process.registry.LOCAL)
        process.unlisten(resumed)
        process.unlisten(typed)
        process.unlisten(activity)
        if not ok then error(tostring(failure)) end
    end)
end

-- with_resume_probe runs body with present_restore replaced by the named test
-- probe, then restores it.
function M.with_resume_probe(probe_name: string, body: (resumed: process.Listener) -> ())
    with_swapped_facades({present_restore = probe_name}, function()
        local resumed = assert(process.listen("bee.test.resumed", {message = true}))
        assert(process.registry.register("bee.test.resume_probe"))
        local ok, failure = pcall(body, resumed)
        process.registry.unregister("bee.test.resume_probe", process.registry.LOCAL)
        process.unlisten(resumed)
        if not ok then error(tostring(failure)) end
    end)
end

-- with_type_probe runs body with present_type replaced by the named test probe,
-- then restores it.
function M.with_type_probe(probe_name: string, body: (typed: process.Listener) -> ())
    with_swapped_facades({present_type = probe_name}, function()
        local typed = assert(process.listen("bee.test.typed", {message = true}))
        assert(process.registry.register("bee.test.resume_probe"))
        local ok, failure = pcall(body, typed)
        process.registry.unregister("bee.test.resume_probe", process.registry.LOCAL)
        process.unlisten(typed)
        if not ok then error(tostring(failure)) end
    end)
end

-- received waits for one probe report.
function M.received(listener: process.Listener): {[string]: unknown}?
    local event = channel.select({listener:case_receive()})
    if not event.ok then return nil end
    return assert(bounds.object(event.value:payload():data()))
end

function M.owner_caller(actor_id: string?): funcs.Executor
    local actor = assert(security.new_actor(actor_id or "sessions-owner", {workspace_id = M.WORKSPACE}))
    return funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.threads.security:sessions_owner")),
        assert(security.policy("bee.tests.threads.sessions:interactive_lifecycle_policy"))}))
end

function M.owner_call(method: string, input: {[string]: unknown}, actor_id: string?): {[string]: unknown}
    local raw, err = M.owner_caller(actor_id):call("bee.threads.sessions.binding:" .. method, input)
    if err then error(tostring(err)) end
    local reply = assert(bounds.object(raw))
    if reply.ok ~= true then error(method .. ": " .. tostring((assert(bounds.object(reply.error))).message)) end
    return assert(bounds.object(reply.value))
end

function M.hook_boundary(session: unknown, attempt: string): (event: string, input: string?, answer: string?, payload: {[string]: unknown}?) -> ()
    local session_ref = assert(bounds.id(session))
    local actor = assert(security.new_actor(session_ref, {workspace_id = M.WORKSPACE}))
    local boundary = funcs.new():with_actor(actor):with_scope(security.new_scope({assert(security.policy("bee.gateway.security:session_boundary_policy"))}))
    return function(event: string, input: string?, answer: string?, payload: {[string]: unknown}?)
        local raw, err = boundary:call("bee.threads.sessions.binding:hook_boundary", {session = session, event = event,
            operation_key = harness.key(), attempt_id = attempt, input = input, answer = answer, hook_payload = payload})
        if err then error(tostring(err)) end
        local reply = assert(bounds.object(raw))
        if reply.ok ~= true then error(event .. ": " .. tostring((assert(bounds.object(reply.error))).message)) end
    end
end

return M

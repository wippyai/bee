-- MIT. A sessions owner listing three sessions: Doomed until its test marks it
-- removed, Kept, and Shared, whose thread other sessions take part in. remove
-- and rename report to the waiting test and return once the test has
-- recorded them, so the list the Agents app reloads shows the outcome. While
-- a test holds the list, each list waits for the test to release it; once a
-- test marks the list reordered, Kept is the most recently active session.
local process = require("process")
local M = {}
M.WAITER = "bee.tests.harness.app.remover"
M.MARKER = "bee.tests.harness.app.removed"
M.LISTENER = "bee.tests.harness.app.lister"
M.READER = "bee.tests.harness.app.reader"
M.RENAMED = "bee.tests.harness.app.renamed"
M.HOLDER = "bee.tests.harness.app.holder"
M.REORDERED = "bee.tests.harness.app.reordered"
M.NAME = "Release Checks"
M.KEPT, M.DOOMED = "bs:n:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:kept", "bs:n:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:doomed"
M.SHARED = "bs:n:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:shared"
local STAMP = "2026-09-29T10:00:00.000Z"
local function snapshot(session: string, title: string, at: string, shared: boolean?): {[string]: unknown}
    return {session = session, revision = 1, incarnation = 1, title = title, lifecycle = "active", activity = "idle",
        execution = {state = "quiescent", evidence_at = at, stale = false}, queue_count = 0, thread_shared = shared == true,
        effective_limits = {}, continuity = {mode = "fresh"}, actions = {}}
end
-- report hands request to the waiting test and returns once it is recorded.
local function report(topic: string, request: {[string]: unknown})
    local recorded = assert(process.listen("bee.tests.harness.app.recorded", {message = true}))
    local waiter = assert(process.registry.lookup(M.WAITER), "the owner has no waiting test")
    assert(process.send(tostring(waiter), topic, request))
    recorded:receive()
    process.unlisten(recorded)
end
function M.list(_request: unknown): {[string]: unknown}
    local listener = process.registry.lookup(M.LISTENER)
    if listener then process.send(tostring(listener), "bee.tests.harness.app.listed", {}) end
    local holder = process.registry.lookup(M.HOLDER)
    if holder then
        local released = assert(process.listen("bee.tests.harness.app.release", {message = true}))
        assert(process.send(tostring(holder), "bee.tests.harness.app.held", {}))
        released:receive()
        process.unlisten(released)
    end
    local items = {snapshot(M.DOOMED, "Doomed agent", STAMP)}
    if process.registry.lookup(M.RENAMED) then items[1].title, items[1].name = M.NAME, M.NAME end
    if process.registry.lookup(M.MARKER) then items = {} end
    local kept_at = process.registry.lookup(M.REORDERED) and "2026-09-29T11:00:00.000Z" or "2026-09-29T09:00:00.000Z"
    items[#items + 1] = snapshot(M.KEPT, "Kept agent", kept_at)
    items[#items + 1] = snapshot(M.SHARED, "Shared agent", "2026-09-29T08:00:00.000Z", true)
    return {ok = true, value = {items = items}}
end
-- get answers the session read of an open conversation and reports the
-- session it read.
function M.get(request: unknown): {[string]: unknown}
    local input = type(request) == "table" and request or {}
    local ref = type(input.session) == "string" and input.session or M.KEPT
    local reader = process.registry.lookup(M.READER)
    if reader then process.send(tostring(reader), "bee.tests.harness.app.read", {session = ref}) end
    return {ok = true, value = {kind = "session", value = snapshot(ref, "Kept agent", "2026-09-29T09:00:00.000Z")}}
end
function M.history(_request: unknown): {[string]: unknown}
    return {ok = true, value = {items = {}}}
end
function M.remove(request: unknown): {[string]: unknown}
    local input = type(request) == "table" and request or {}
    report("bee.tests.harness.app.remove", {session = input.session, history = input.history, operation_key = input.operation_key})
    return {ok = true, value = {operation = "bo:n:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:removal", session = input.session, state = "removing"}}
end
function M.rename(request: unknown): {[string]: unknown}
    local input = type(request) == "table" and request or {}
    report("bee.tests.harness.app.rename", {session = input.session, name = input.name, operation_key = input.operation_key})
    local name = type(input.name) == "string" and input.name ~= "" and input.name or nil
    return {ok = true, value = {operation = "bo:n:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa:rename", session = input.session, title = name or "Doomed agent", name = name}}
end
return M

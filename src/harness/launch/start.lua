-- MIT. The one entry that starts an agent. It decodes the request once and
-- looks for its key before it reads anything that can change, so a retry
-- answers with the attempt it made whatever changed since. A new start is
-- resolved under today's policy, obtains its grants and is recorded as one
-- row with everything it runs. The caller receives ids; every later step is
-- given the attempt id and reads the row.
local registry = require("registry")
local funcs = require("funcs")
local process = require("process")
local security = require("security")
local time = require("time")
local uuid = require("uuid")
local bounds = require("bounds")
local canonical = require("canonical")
local identity = require("identity")
local admission = require("admission")
local setup = require("setup")
local part_request = require("part_request")
local resolution = require("resolution")
local planning = require("planning")
local harness_types = require("harness_types")
local store = require("store")
local native = require("native")
local docker = require("docker")
local M = {}
type Request = part_request.Request
type Reply = resolution.Reply
-- Started names one start. mode is how the carrier of a batch or session
-- agent begins: open, resume, or settled when it already ended; a window is
-- opened by the process that owns its terminal.
type Started = {thread_id: string, action_id: string, attempt_id: string, session_ref: string?, mode: string?, carrier: string?, started_at: string?}
M.CARRIER = "bee.harness.service:carrier"
M.CARRIER_HOST_REF = "bee.harness.env:carrier_host_ref"
local fail = resolution.fail
local call = admission.call
local function io(): harness_types.IO
    return {
        call = function(target: string, input: unknown): (unknown, string?)
            local reply, err = funcs.call(target, input)
            if err then return nil, tostring(err) end
            return reply, nil
        end,
        send = function(target: string, topic: string, input: unknown) process.send(target, topic, input) end,
        self_pid = function(): string return tostring(process.pid()) end,
        now_ms = function(): integer return math.floor(time.now():unix_nano() / 1000000) end,
        key = function(): string return tostring(assert(uuid.v7())) end,
    }
end
-- record freezes what admission obtained into the attempt's row, which two
-- starts under one key share.
function M.record(caller: harness_types.IO, request: harness_types.Request, digest: string, prompt: string?, progress: string?): Reply?
    local spec, plan_error = planning.plan(caller, request, prompt)
    if not spec then return fail("UNAVAILABLE", plan_error or "the launch could not be planned") end
    local recorded: native.Reply
    if spec.placement_binding.placement_kind == "docker" then recorded = docker.record(spec, digest, progress)
    else recorded = native.record(spec, digest, nil) end
    if not recorded.ok then
        local fault = recorded.error
        return fail(fault and fault.code or "UNAVAILABLE", fault and fault.message or "the attempt was not recorded")
    end
    return nil
end
-- waiting is the message a window's agent starts with, when one waits.
local function waiting(session: string?): (string?, Reply?)
    if not session then return nil, nil end
    local value, refused = call("bee.threads.sessions.binding:launch_prompt", {session = session})
    if not value then return nil, refused end
    return bounds.text(value.prompt, 65536), nil
end
local function create(request: Request, digest: string): (Started?, Reply?)
    local plan, plan_refused = admission.resolve(request)
    if not plan then return nil, plan_refused end
    local workdir, setup_refused = setup.run(plan, request.workspace_id, request.workdir)
    if setup_refused then return nil, setup_refused end
    local admitted, refused = admission.admit(request, plan, workdir, request.session_key)
    if not admitted then return nil, refused or fail("UNAVAILABLE", "launch admission did not return a result") end
    local prompt: string? = nil
    if plan.mode == "window" then
        prompt, refused = waiting(admitted.session_ref)
        if refused then return nil, refused end
    end
    refused = M.record(io(), admitted.request, digest, prompt, request.progress_recipient)
    if refused then return nil, refused end
    return {thread_id = admitted.thread_id, action_id = admitted.action_id, attempt_id = admitted.attempt_id, session_ref = admitted.session_ref, mode = plan.mode}, nil
end
-- recorded reads what a key already started for this requester.
local function recorded(requester: string, request: Request, digest: string): (Started?, Reply?)
    local db, open_error = store.open()
    if not db then return nil, fail("STORAGE", open_error or "open placement store") end
    local row, row_error = store.by_key(db, requester, request.request_id)
    db:release()
    if row_error then return nil, fail("STORAGE", row_error) end
    if not row then return nil, nil end
    if row.request_digest ~= digest then return nil, fail("CONFLICT", "request " .. request.request_id .. " was already used to start something else") end
    local stored, stored_error = store.spec(row)
    if not stored then return nil, fail("STORAGE", stored_error or "attempt spec unreadable") end
    return {thread_id = stored.thread_id, action_id = stored.action_id, attempt_id = stored.attempt_id, session_ref = stored.session_ref, mode = stored.mode}, nil
end
local function carrier_host(): (string?, Reply?)
    local linked = registry.get(M.CARRIER_HOST_REF)
    local data = linked and bounds.object(linked.data) or nil
    local host = data and bounds.id(data.host_ref) or nil
    if not host then return nil, fail("UNAVAILABLE", "carrier process host is not linked") end
    local target = registry.get(host)
    if not target or target.kind ~= "process.host" then return nil, fail("UNAVAILABLE", "carrier process host is unavailable") end
    return host, nil
end
-- carry starts the carrier of an agent that has no window. It outlives this
-- call; whoever routes the launch monitors it.
local function carry(started: Started): Reply
    local stored = call(admission.THREADS .. ":checkpoint", {thread_id = started.thread_id, attempt_id = started.attempt_id})
    started.mode = "open"
    if stored and stored.attempt_state == "ended" then started.mode = "settled"
    elseif stored and stored.checkpoint ~= nil then started.mode = "resume" end
    if started.mode ~= "settled" then
        local host, host_refused = carrier_host()
        if not host then return host_refused or fail("UNAVAILABLE", "carrier process host is unavailable") end
        local pid, spawn_error = process.with_context({}):spawn(M.CARRIER, host, started.attempt_id, started.mode, process.pid())
        if not pid then return fail("UNAVAILABLE", "spawn carrier: " .. tostring(spawn_error)) end
        started.carrier = tostring(pid)
        started.started_at = time.now():utc():format("2006-01-02T15:04:05.000Z07:00")
    end
    return {ok = true, error = nil, value = started}
end
-- digest measures what was asked. Where progress is shown is no part of it.
function M.digest(request: Request): (string?, string?)
    local asked: {[string]: unknown} = {}
    for name, field in pairs(request) do if name ~= "progress_recipient" then asked[name] = field end end
    return canonical.digest(asked)
end
function M.start(value: unknown): Reply
    local request, decode_error = part_request.decode_request(value)
    if not request then return fail("INVALID", decode_error or "invalid request") end
    local requester = identity.actor()
    if not requester then return fail("UNAUTHENTICATED", "no actor") end
    local digest, digest_error = M.digest(request)
    if not digest then return fail("INVALID", digest_error or "request is not measurable") end
    local started, refused = recorded(requester, request, digest)
    if refused then return refused end
    if not started then
        if not security.can("bee.harness.launch", request.definition_ref) then return fail("FORBIDDEN", "starting " .. request.definition_ref .. " requires a host grant") end
        local host, host_refused = carrier_host()
        if not host then return host_refused or fail("UNAVAILABLE", "carrier process host is unavailable") end
        started, refused = create(request, digest)
        if not started then return refused or fail("UNAVAILABLE", "the start did not answer") end
    end
    if started.mode == "window" then
        started.mode = nil
        return {ok = true, error = nil, value = started}
    end
    return carry(started)
end
return M

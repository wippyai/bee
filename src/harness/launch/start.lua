-- MIT. The one agent start entry: decodes the request and looks up its key first,
-- so a retry answers its attempt. A new start resolves under today's policy,
-- obtains grants and records one row; later steps read it by attempt id.
local registry = require("registry")
local process = require("process")
local security = require("security")
local time = require("time")
local bounds = require("bounds")
local canonical = require("canonical")
local checkpoint = require("checkpoint")
local identity = require("identity")
local admission = require("admission")
local setup = require("setup")
local part_request = require("part_request")
local resolution = require("resolution")
local planning = require("planning")
local transport = require("transport")
local harness_types = require("harness_types")
local native = require("native")
local docker = require("docker")
local M = {}
type Request = part_request.Request
type Reply = resolution.Reply
-- mode: how a batch or session carrier begins (open, resume, settled); windows are
-- opened by their terminal's process.
type Started = {thread_id: string, action_id: string, attempt_id: string, session_ref: string?, mode: string?, carrier: string?, started_at: string?}
M.CARRIER = "bee.harness.service:carrier"
M.CARRIER_HOST_REF = "bee.harness.env:carrier_host_ref"
local fail = resolution.fail
local call = admission.call
-- Two starts under one key share the row.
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
    refused = M.record(transport.io(), admitted.request, digest, prompt, request.progress_recipient)
    if refused then return nil, refused end
    return {thread_id = admitted.thread_id, action_id = admitted.action_id, attempt_id = admitted.attempt_id, session_ref = admitted.session_ref, mode = plan.mode}, nil
end
local function recorded(request: Request, digest: string): (Started?, Reply?)
    local spec, refused = native.recorded(request.request_id, digest)
    if not spec then return nil, refused end
    return {thread_id = spec.thread_id, action_id = spec.action_id, attempt_id = spec.attempt_id, session_ref = spec.session_ref, mode = spec.mode}, nil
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
-- The carrier outlives this call.
local function carry(started: Started): Reply
    local value, refused = call(admission.THREADS .. ":checkpoint", {thread_id = started.thread_id, attempt_id = started.attempt_id})
    if not value then return refused or fail("UNAVAILABLE", "the thread did not answer for the attempt") end
    local stored, damaged = checkpoint.stored(value, started.attempt_id)
    if not stored then return fail("CONFLICT", damaged or "the thread's record of the attempt is malformed") end
    started.mode = "open"
    if stored.attempt_state == "ended" then started.mode = "settled"
    elseif stored.checkpoint then started.mode = "resume" end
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
-- Progress destination is excluded.
function M.digest(request: Request): (string?, string?)
    local asked: {[string]: unknown} = {}
    for name, field in pairs(request) do if name ~= "progress_recipient" then asked[name] = field end end
    return canonical.digest(asked)
end
function M.start(value: unknown): Reply
    local request, decode_error = part_request.decode_request(value)
    if not request then return fail("INVALID", decode_error or "invalid request") end
    if not identity.actor() then return fail("UNAUTHENTICATED", "no actor") end
    local digest, digest_error = M.digest(request)
    if not digest then return fail("INVALID", digest_error or "request is not measurable") end
    local started, refused = recorded(request, digest)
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

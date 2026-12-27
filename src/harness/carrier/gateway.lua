-- MIT. The carrier's gateway bridge: admits, readies and revokes the
-- attempt's gateway binding, drains the hooks the gateway queued under the
-- carrier's epoch, and answers the permission and extension hooks that
-- reach the carrier over HTTP.
local json = require("json")
local spec_codec = require("spec")
local bounds = require("bounds")
local gateway_protocol = require("gateway_protocol")
local records = require("records")
local hook_exchange = require("hook_exchange")
local permission_exchange = require("permission_exchange")
local gateway_hooks_catalog = require("gateway_hooks_catalog")
local part_output = require("part_output")
local part_planning = require("part_planning")
type Object = part_output.Object
type IO = part_output.IO
type Spec = part_output.Spec
type Session = part_output.Session
local must = part_output.must
local step = part_output.step
local permission_context = part_output.permission_context
local reply_of = part_planning.reply_of
local M = {}
M.GATEWAY = "bee.gateway.binding"
-- Who the binding of an attempt speaks for: its session, or its owner.
local function subject(spec: Spec): string
    return spec.session_ref and spec.session_ref:match("^bs:") and spec.session_ref or spec.owner_id
end
-- The gateway binding of an attempt under a carrier epoch: admitted after
-- the durable action and attempt preparation, superseding whatever an
-- earlier or retried carrier admitted, and identified in the checkpoint.
function M.admit(io: IO, spec: Spec, epoch: integer): (string?, string?)
    local gateway = spec.gateway
    if not gateway then return nil, nil end
    -- The admitted attempt's workspace is host-selected and travels as the
    -- binding's workspace: every call the bound subject makes carries it.
    local surface_value = spec.gateway_surface
    local preferences = spec.selection.preferences
    if preferences then
        local composed: Object = {}
        for key, value in pairs(surface_value or {tools = {}, traits = {}, base_tools = gateway.tools, active_traits = {}, fixed_context = {}, dynamic_keys = {}}) do composed[key] = value end
        composed.profile = preferences.bee
        composed.authority_grant_id = preferences.authority_grant_id
        local grants: {Object} = {}
        for _, held in ipairs(spec_codec.held(spec)) do
            local file = held.file
            if file then
                grants[#grants + 1] = {workspace_id = file.workspace_id, name = file.name, subpath = file.subpath, access = file.access, grant_ref = held.grant_id, subject = spec.owner_id}
            end
        end
        if #grants ~= #(preferences.bee and preferences.bee.files or {}) then return nil, "gateway profile file has no admitted resource grant" end
        composed.resource_grants = grants
        surface_value = composed
    end
    local admitted, admit_error = must(io, M.GATEWAY .. ":admit", {subject = subject(spec), action_id = spec.action_id, attempt_id = spec.attempt_id, thread_id = spec.thread_id,
        owner_incarnation = spec.owner_incarnation, carrier_epoch = epoch, tools = gateway.tools, hooks = gateway.hooks, surface = surface_value,
        policy_ref = spec.rules.policy_ref, workspace_id = spec.workspace_id, origin_view = spec.origin_view})
    if admit_error then return nil, "gateway admit: " .. admit_error end
    local binding, binding_error = gateway_protocol.admitted_binding(admitted)
    if not binding then return nil, "gateway admit returned an invalid binding: " .. tostring(binding_error) end
    local binding_id = binding.binding_id
    step(io, "gateway_admitted")
    return binding_id, nil
end
-- Readiness under the current listener generation with a valid binding,
-- taken immediately before placement starts the child.
function M.ready(io: IO, binding_id: string): string?
    local ready, ready_error = must(io, M.GATEWAY .. ":ready", {binding_id = binding_id})
    if ready_error then return "gateway readiness: " .. ready_error end
    local report, report_error = gateway_protocol.readiness(ready, binding_id)
    if not report then return "gateway readiness returned malformed data: " .. tostring(report_error) end
    if not report.listening then return "gateway readiness: the listener is not ready" end
    if report.binding_valid ~= true then return "gateway readiness: " .. tostring(report.binding_reason) end
    step(io, "gateway_ready")
    return nil
end
function M.revoke(io: IO, binding_id: string?)
    if not binding_id then return end
    io.call(M.GATEWAY .. ":revoke", {binding_id = binding_id})
end
M.DRAIN_BATCH = 16
function M.takes_hooks(session: Session): boolean
    local gateway = session.spec.gateway
    return session.checkpoint.gateway_binding ~= nil and gateway ~= nil and #gateway.hooks > 0
end
-- What a hook step's failure means: an owner that refuses will refuse again;
-- anything else may pass.
local LASTING = {"CONFLICT", "DENIED", "INVALID", "INVALID_ARGUMENT", "INVALID_STATE", "UNAUTHENTICATED", "NOT_FOUND"}
local function passing(code: string?): boolean return not code or not bounds.member(code, LASTING) end
M.RETRY_MS = 1000
-- drain_hooks: claim what the gateway queued for this binding under this
-- carrier's epoch, commit it through the carrier's own commit path, then
-- acknowledge, until the queue is empty; a crash between the commit and the
-- acknowledgment is recovered by the next claim, whose commit replays.
-- Nothing here settles anything or extends an attempt. The first value says
-- whether the queue is empty, the third whether asking again may help.
function M.drain_hooks(io: IO, session: Session, deadline: integer?): (boolean, string?, boolean)
    local binding_id = session.checkpoint.gateway_binding
    if not binding_id or not M.takes_hooks(session) then return true, nil, false end
    while not deadline or io.now_ms() < deadline do
        local value, claim_refused, claim_code = must(io, M.GATEWAY .. ":hook_claim", {binding_id = binding_id, carrier_epoch = session.epoch, limit = M.DRAIN_BATCH})
        -- An invalid binding may have rejected only unclaimed rows; a conflict
        -- leaves takeover to this carrier's successor.
        if claim_code == "DENIED" or claim_code == "CONFLICT" then return false, nil, false end
        if claim_refused then return false, claim_refused, passing(claim_code) end
        local claim, claim_error = gateway_protocol.hook_claim(value, binding_id, session.epoch)
        if not claim then return false, "hook claim returned malformed data: " .. tostring(claim_error), true end
        local batch, batch_error = records.batch(binding_id, session.turn_open and session.turn_id or nil, claim.hooks)
        if not batch then return false, "hook batch: " .. tostring(batch_error), true end
        if #batch.event_ids == 0 then return true, nil, false end
        step(io, "hooks_claimed")
        local committed, commit_error, commit_code = part_output.commit(io, session, batch.records)
        if not committed then return false, commit_error, passing(commit_code) end
        step(io, "hooks_committed")
        local _, ack_error, ack_code = must(io, M.GATEWAY .. ":hook_ack", {binding_id = binding_id, carrier_epoch = session.epoch, event_ids = batch.event_ids})
        if ack_error then return false, ack_error, passing(ack_code) end
        step(io, "hooks_acknowledged")
        session.activity = batch.activity or session.activity
    end
    return false, "the hook drain budget ran out", false
end
-- last_hooks ends the intake: no hook is taken any more, and what was taken
-- is committed within the host's drain budget, or within limit_ms where its
-- caller has less time, asking again where that may help. It answers when it
-- is done with the session, never before. false: some may be missing.
function M.last_hooks(io: IO, session: Session, limit_ms: integer?): (boolean, string?)
    if not M.takes_hooks(session) then return true, nil end
    local budget_ms = session.spec.timeouts.hook_drain_ms
    local deadline = io.now_ms() + math.min(limit_ms or budget_ms, budget_ms)
    local sealed = false
    while true do
        local complete, problem, again = false, nil, false
        if not sealed then
            local _, seal_error, seal_code = must(io, M.GATEWAY .. ":seal", {binding_id = session.checkpoint.gateway_binding})
            sealed, problem, again = not seal_error, seal_error, seal_error ~= nil and passing(seal_code)
        end
        if sealed and session.settled then return true, nil end
        if sealed then complete, problem, again = M.drain_hooks(io, session, deadline) end
        if complete then return true, nil end
        local pause = io.pause
        if not again or not pause or io.now_ms() + M.RETRY_MS >= deadline then return false, problem end
        pause(M.RETRY_MS)
    end
end
-- hook_of finds the queued evidence of a hook that names this carrier's
-- attachment, whose binding still holds.
type Hook = {event_id: string, payload: Object, evidence: Object}
local function hook_of(io: IO, session: Session, raw: unknown): (Hook?, string?)
    local input = bounds.object(raw)
    local event_id, payload = input and bounds.id(input.event_id), input and bounds.object(input.payload)
    if not input or not event_id or not payload or input.binding_id ~= session.checkpoint.gateway_binding or input.attempt_id ~= session.spec.attempt_id
        or input.subject ~= subject(session.spec) or input.epoch ~= session.epoch then return nil, "hook differs from this carrier attachment" end
    local checked, check_error = must(io, M.GATEWAY .. ":check", {binding_id = input.binding_id})
    local binding = bounds.object(checked)
    if not binding or binding.valid ~= true or binding.carrier_epoch ~= session.epoch then return nil, check_error or "hook binding changed" end
    local queue, queue_error = must(io, M.GATEWAY .. ":hook_queue", {binding_id = input.binding_id, event_id = event_id})
    local queued = bounds.object(queue)
    local rows = queued and bounds.array(queued.hooks, 1)
    if not rows then return nil, queue_error or "hook evidence unavailable" end
    local evidence = bounds.object(rows[1])
    if not evidence or evidence.event_id ~= event_id then return nil, "hook occurrence is not admitted" end
    return {event_id = event_id, payload = payload, evidence = evidence}, nil
end
function M.permission_hook(io: IO, session: Session, raw: unknown): (Object?, string?)
    local hook, refused = hook_of(io, session, raw)
    if not hook then return nil, refused end
    local selected = session.spec.exchange
    if not selected then return {}, nil end
    if selected.transport ~= "hook_http" then return nil, "carrier does not answer HTTP permission hooks" end
    local ctx = permission_context(io, session)
    local prepared, prepare_error = hook_exchange.request(ctx, hook.event_id, hook.payload, hook.evidence)
    if not prepared then return nil, prepare_error end
    local advanced, advance_error = permission_exchange.advance(ctx, true)
    if not advanced then return nil, advance_error end
    local line, response_error = hook_exchange.response(ctx, hook.event_id)
    if response_error then return nil, response_error end
    return {pending = line == nil, permission_response = line}, nil
end
-- permission_hook_response: the response a held permission hook is waiting
-- for, once the exchange has written it; nil while the decision is pending.
function M.permission_hook_response(io: IO, session: Session, event_id: string): (string?, string?)
    return hook_exchange.response(permission_context(io, session), event_id)
end
local POINTS: {[string]: string} = {SessionStart = "session.start", UserPromptSubmit = "prompt.submit", PreToolUse = "tool.before", PostToolUse = "tool.after"}
function M.extension_hook(io: IO, session: Session, raw: unknown): (Object?, string?)
    local hook, refused = hook_of(io, session, raw)
    if not hook then return nil, refused end
    local spec, payload, evidence = session.spec, hook.payload, hook.evidence
    local event = tostring(payload.hook_event_name or payload.event)
    local normalized, normalize_error = gateway_hooks_catalog.normalize(event, payload)
    if not normalized then return nil, normalize_error end
    if evidence.event ~= event or evidence.digest ~= normalized.digest or (evidence.status ~= "queued" and evidence.status ~= "committed") then return nil, "hook occurrence is not admitted" end
    local point = POINTS[event]
    if not point then return nil, "unknown extension hook point" end
    local tool_input: unknown = payload.tool_input
    if type(tool_input) == "string" then tool_input = json.decode(tool_input) end
    local response, err = must(io, "bee.threads.hooks:dispatch", {session_ref = subject(spec) == spec.session_ref and spec.session_ref or nil,
        action_id = spec.action_id, thread_id = spec.thread_id, workspace_id = spec.workspace_id,
        point = point, occurrence_id = hook.event_id, turn_ref = session.turn_id, tool_name = payload.tool_name, tool_call_id = payload.tool_use_id,
        input = tool_input, output = payload.tool_response, text = payload.prompt})
    if not response then return nil, err end
    return {extension_response = response, hook_driver = spec.driver_id}, nil
end
return M

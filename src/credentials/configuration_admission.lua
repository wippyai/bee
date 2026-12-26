local hash = require("hash")
local canonical = require("canonical")
local bounds = require("bounds")
local ended = require("ended")
local M = {}
type Object = {[string]: unknown}
type Base = {path: string, content: string, digest: string}
type Status = {needs_setup: boolean, path: string}
-- Changes: the approval owner's announcements of changed requests, heard
-- from before a request is filed. next blocks until the named request
-- changes and returns why it cannot when the announcements end.
type Changes = {next: (string) -> string?, close: () -> ()}
-- IO.check returns why the launch refuses the measured file; setup reports
-- it instead of asking the person to approve a file that cannot launch.
type IO = {measure: () -> (Base?, string?), admitted: (Base) -> (boolean?, string?), check: (Base) -> string?,
    call: (string, Object) -> (unknown, string?),
    changes: () -> (Changes?, string?)}
local function call(io: IO, target: string, request: Object): (Object?, string?)
    local raw, err = io.call(target, request)
    local reply = bounds.object(raw)
    if err or not reply or reply.ok ~= true then
        local fault = reply and bounds.object(reply.error)
        return nil, tostring(err or (fault and fault.message) or "Configuration setup could not reach Needs you. Open Agents and choose Setup to try again.")
    end
    return bounds.object(reply.value), nil
end
local function measure(io: IO): (Base?, string?)
    local base, err = io.measure()
    if not base then return nil, err end
    local refused = io.check(base)
    if refused then return nil, "Bee cannot use " .. base.path .. ": " .. refused end
    return base, nil
end
function M.status(io: IO): (Status?, string?)
    local base, err = measure(io)
    if not base then return nil, err end
    local admitted, admission_error = io.admitted(base)
    if admitted == nil then return nil, admission_error end
    return {needs_setup = not admitted, path = base.path}, nil
end
-- await_decision files the setup request and follows the approval owner's
-- announced changes of it until it ends.
local function await_decision(io: IO, changes: Changes, workspace: string, provider: string, attempt: string?, base_path: string, base: Base): (Object?, string?)
    local proposal: Object = {kind = "operation", ref = "bee.credentials.binding:configuration_setup", revision = "1",
        input_digest = base.digest, payload = {workspace_id = workspace, provider = provider, path = base.path, digest = base.digest, base_path = base_path}}
    local identity = canonical.encode(proposal)
    local key = identity and hash.sha256(identity .. "|" .. (attempt or ""))
    if not key then return nil, "The configuration setup request could not be measured." end
    local requested, request_error = call(io, "bee.approvals.binding:request", {workspace_id = workspace,
        idempotency_key = "configuration:" .. key, request_kind = "permission", policy = "configuration-setup",
        contract_version = 2, presentation = "inbox",
        origin = {attempt_id = attempt},
        proposal = proposal, prompt = {text = "Copy " .. base.path .. " into the " .. provider .. " agent's session as " .. base_path
            .. "? The agent then starts with your own " .. provider .. " settings. Bee adds the selected profile's tools and hooks to the session copy;"
            .. " your file stays unchanged. Bee asks again in this workspace only when the file changes. Approving continues the launch."}})
    if not requested then return nil, request_error end
    local approval_id = bounds.id(requested.approval_id)
    if not approval_id then return nil, "Needs you did not return a configuration setup request." end
    local view = requested
    while view.state == "pending" do
        local closed = changes.next(approval_id)
        if closed then return nil, closed end
        local observed, read_error = call(io, "bee.approvals.binding:read", {approval_id = approval_id})
        if not observed then return nil, read_error end
        if observed.approval_id ~= approval_id then return nil, "Needs you returned a different configuration setup request." end
        view = observed
    end
    return view, nil
end
function M.ensure(io: IO, workspace: string, provider: string, attempt: string?, base_path: string): (Base?, string?)
    local base, err = measure(io)
    if not base then return nil, err end
    local admitted, admission_error = io.admitted(base)
    if admitted == nil then return nil, admission_error end
    if admitted then return base, nil end
    local changes, changes_error = io.changes()
    if not changes then return nil, changes_error end
    local view, wait_error = await_decision(io, changes, workspace, provider, attempt, base_path, base)
    changes.close()
    if not view then return nil, wait_error end
    if view.decision ~= "approved" then
        return nil, "Configuration setup " .. (view.decision == "denied" and "was denied" or tostring(view.state))
            .. ". Launch ended. Choose Setup in Agents to allow this file: " .. base.path .. "."
    end
    local current, measure_error = io.measure()
    if not current then return nil, measure_error end
    local current_admitted, current_error = io.admitted(current)
    if not current_admitted then return nil, current_error or "The configuration file changed while awaiting approval. Choose Setup in Agents to approve the current file." end
    return current, nil
end
-- decided records the file the person approved: the exact path and digest the
-- request showed. A launch measures the file again before it uses it.
type ConsentRows = {admit: (workspace: string, provider: string, base_path: string, path: string, digest: string, approval: string) -> string?}
function M.decided(rows: ConsentRows, request: ended.Ended): string?
    if request.outcome ~= "approved" then return nil end
    local payload = request.payload
    local provider, base_path = bounds.id(payload.provider), bounds.text(payload.base_path, 4096)
    local path, digest = bounds.text(payload.path, 4096), bounds.digest_hex(payload.digest)
    if payload.workspace_id ~= request.workspace_id or not provider or not base_path or not path or not digest then
        return "INVALID_STATE: the configuration setup request is malformed"
    end
    return rows.admit(request.workspace_id, provider, base_path, path, digest, request.approval_id)
end
return M

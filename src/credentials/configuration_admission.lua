local hash = require("hash")
local canonical = require("canonical")
local bounds = require("bounds")
local ended = require("ended")
local ask = require("ask")
local M = {}
type Object = {[string]: unknown}
type Changes = ask.Changes
type Base = {path: string, content: string, digest: string}
type Status = {needs_setup: boolean, path: string}
-- IO.check returns why the launch refuses the measured file; setup reports
-- it instead of asking the person to approve a file that cannot launch.
type IO = {measure: () -> (Base?, string?), admitted: (Base) -> (boolean?, string?), check: (Base) -> string?,
    call: (string, Object) -> (unknown, unknown), changes: () -> (Changes?, string?)}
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
-- decision asks the person about the measured file and waits for the answer.
local function decision(io: IO, workspace: string, provider: string, attempt: string?, base_path: string, base: Base): (Object?, string?)
    local proposal: Object = {kind = "operation", ref = "bee.credentials.binding:configuration_setup", revision = "1",
        input_digest = base.digest, payload = {workspace_id = workspace, provider = provider, path = base.path, digest = base.digest, base_path = base_path}}
    local identity = canonical.encode(proposal)
    local key = identity and hash.sha256(identity .. "|" .. (attempt or ""))
    if not key then return nil, "The configuration setup request could not be measured." end
    return ask.person(io.call, io.changes, {workspace_id = workspace,
        idempotency_key = "configuration:" .. key, request_kind = "permission", policy = "configuration-setup",
        contract_version = 2, presentation = "inbox",
        origin = {attempt_id = attempt},
        proposal = proposal, prompt = {text = "Copy " .. base.path .. " into the " .. provider .. " agent's session as " .. base_path
            .. "? The agent then starts with your own " .. provider .. " settings. Bee adds the selected profile's tools and hooks to the session copy;"
            .. " your file stays unchanged. Bee asks again in this workspace only when the file changes. Approving continues the launch."}})
end
function M.ensure(io: IO, workspace: string, provider: string, attempt: string?, base_path: string): (Base?, string?)
    local base, err = measure(io)
    if not base then return nil, err end
    local admitted, admission_error = io.admitted(base)
    if admitted == nil then return nil, admission_error end
    if admitted then return base, nil end
    local view, wait_error = decision(io, workspace, provider, attempt, base_path, base)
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

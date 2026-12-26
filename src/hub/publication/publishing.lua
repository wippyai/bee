-- MIT. A person-approved Hub publication request: the agent names a package,
-- the worker seals its source tree into one .wapp file, and one approval
-- carries the module, version, pack digest and visibility the person decides
-- on. The approved pack digest is the only authority to upload that file.
-- Pure: nothing here calls the Hub, the approval owner, the credential
-- broker or the registry.
local bounds = require("bounds")
local canonical = require("canonical")
local semver = require("semver")
local approved = require("approved")
local M = {}
M.REF = "bee.hub:publish"
M.SOURCE = "hub-publish"
type Object = {[string]: unknown}
type Decoded = {component: string, version: string, visibility: string, source: string}
type Context = approved.Context
type Request = {action: string, component: string, version: string, visibility: string,
    digest: string, organization: string, source: string}
type Measured = {component: string, version: string, digest: string, visibility: string,
    organization: string, source: string}
type Verified = {request: Request, digest: string}
type Status = approved.Status

local component_name = approved.component

local function source_path(value: unknown): string?
    local path = bounds.text(value, 8192)
    if not path or path:sub(1, 1) ~= "/" or path:find("%z", 1, true) then return nil end
    return path
end

-- decode: the agent's wire shape. A publication names the exact component,
-- version and visibility plus the locked source tree the host admits. The
-- tree holds the lock the pack selects the component from.
function M.decode(raw: unknown): (Decoded?, string?)
    local value = bounds.object(raw)
    if not value then return nil, "publication request must be an object" end
    local extra = bounds.fields(value, {"component", "version", "visibility", "source"})
    if extra then return nil, extra end
    local component = component_name(value.component)
    if not component then return nil, "component must name a Hub package as owner/name" end
    local version = bounds.line(value.version, 128)
    if not version or not semver.parse(version) then return nil, "version must be an exact package version" end
    local visibility = bounds.member(value.visibility, {"public", "private"})
    if not visibility then return nil, "visibility must be public or private" end
    local source = source_path(value.source)
    if not source then return nil, "source must name an absolute locked source tree" end
    return {component = component, version = version, visibility = visibility, source = source}, nil
end

local function measured_value(value: unknown): (Measured?, string?)
    local object = bounds.object(value)
    if not object then return nil, "measured publication must be an object" end
    local extra = bounds.fields(object, {"component", "version", "digest", "visibility", "organization", "source"})
    if extra then return nil, extra end
    local component = component_name(object.component)
    local version = bounds.line(object.version, 128)
    if not component or not version or not semver.parse(version) then
        return nil, "measured publication names a malformed component or version"
    end
    local digest = bounds.digest_hex(object.digest)
    local visibility = bounds.member(object.visibility, {"public", "private"})
    local organization = bounds.line(object.organization, 128)
    local source = source_path(object.source)
    if not digest or not visibility or not organization then
        return nil, "measured publication names a malformed digest, visibility or organization"
    end
    if not source then return nil, "measured publication names a malformed source" end
    local owner = component:match("^([a-z0-9][a-z0-9._-]*)/")
    if owner ~= organization then return nil, "measured publication organization differs from its component" end
    return {component = component, version = version, digest = digest,
        visibility = visibility, organization = organization, source = source}, nil
end

-- plan_digest: the measurement binding module, version, sealed pack digest,
-- visibility, organization and source. The approval carries it; the worker
-- uploads only the staged file that hashes to it.
function M.plan_digest(raw: unknown): string?
    local measured, _ = measured_value(raw)
    return measured and (canonical.digest(measured)) or nil
end

-- proposal: the exact approval body for measured bytes. The person sees the
-- module, version, pack digest, visibility, organization and source.
function M.proposal(raw: unknown, context: Context): (Object?, string?, string?)
    local measured, measured_error = measured_value(raw)
    if not measured then return nil, nil, measured_error end
    local digest = M.plan_digest(measured)
    if not digest then return nil, nil, "publication measurement cannot be encoded" end
    local proposal: Object = {kind = "operation", ref = M.REF, revision = digest, input_digest = digest,
        payload = {action = "publish", component = measured.component, version = measured.version,
            digest = measured.digest, visibility = measured.visibility, organization = measured.organization,
            source = measured.source, plan_digest = digest, binding_id = context.binding_id,
            thread_id = context.thread_id, action_id = context.action_id, attempt_id = context.attempt_id}}
    local prompt = "Publish " .. measured.component .. " " .. measured.version .. " (" .. measured.visibility .. ")?"
    return proposal, prompt, nil
end

function M.idempotency_key(context: Context, digest: string): string? return approved.idempotency_key("hub-publish", context, digest) end

-- verify: the approval the agent names must be its own request for this
-- thread and attempt under the host policy. The publication fields and
-- digest come from the recorded proposal, never from the agent.
function M.verify(view_raw: unknown, subject: string, workspace_id: string, policy: string,
    context: Context): (Verified?, string?)
    local payload, digest, refused = approved.payload(view_raw, M.REF, "publication", subject, workspace_id, policy, context)
    if not payload or not digest then return nil, refused end
    local measured, measured_error = measured_value({component = payload.component, version = payload.version,
        digest = payload.digest, visibility = payload.visibility, organization = payload.organization, source = payload.source})
    if not measured then return nil, measured_error end
    if M.plan_digest(measured) ~= digest then return nil, "recorded proposal digest does not measure its publication" end
    return {request = {action = "publish", component = measured.component, version = measured.version,
        visibility = measured.visibility, digest = measured.digest, organization = measured.organization,
        source = measured.source}, digest = digest}, nil
end

local DONE: {[string]: boolean} = {published = true, complete = true}
function M.decision(view_raw: unknown): Status return approved.decision(view_raw, "publication") end
function M.status(reply_raw: unknown): Status return approved.status(reply_raw, DONE, "the Hub publication did not complete") end
function M.effect_result(reply_raw: unknown): Object return approved.effect_result(reply_raw, DONE) end

return M
